const express = require('express');
const helmet = require('helmet');
const multer = require('multer');
const dotenv = require('dotenv');
const rateLimit = require('express-rate-limit');

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn, execFile } = require('child_process');
const { getStreamTargets, buildTeeOutput } = require('./stream_targets');
const {
  ensureGraphicsFiles,
  updateGraphics,
  getGraphicsStatus,
  getGraphicsArgs
} = require('./graphics_engine');

dotenv.config();

const app = express();

// Behind nginx (see DEPLOY.md) — trust the first proxy only, so req.ip is
// the real client IP for rate limiting. Never raise this above 1.
app.set('trust proxy', 1);

app.use(helmet());
app.use(express.json({ limit: '1mb' }));

const PORT = Number(process.env.PORT || 3000);
const API_TOKEN = process.env.API_TOKEN;
const FACEBOOK_RTMPS_URL = process.env.FACEBOOK_RTMPS_URL;
const YOUTUBE_RTMPS_URL = process.env.YOUTUBE_RTMPS_URL;
const FFMPEG_PATH = process.env.FFMPEG_PATH || 'ffmpeg';
const FFPROBE_PATH = process.env.FFPROBE_PATH || 'ffprobe';

// Rate limits (overridable via env for testing).
const GENERAL_LIMIT_WINDOW_MS = Number(
  process.env.RATE_LIMIT_GENERAL_WINDOW_MS || 15 * 60 * 1000
);
const GENERAL_LIMIT_MAX = Number(
  process.env.RATE_LIMIT_GENERAL_MAX || 600
);
const UPLOAD_LIMIT_WINDOW_MS = Number(
  process.env.RATE_LIMIT_UPLOAD_WINDOW_MS || 60 * 60 * 1000
);
const UPLOAD_LIMIT_MAX = Number(
  process.env.RATE_LIMIT_UPLOAD_MAX || 10
);

const DATA_DIR = path.join(__dirname, 'data');
const VIDEO_DIR = path.join(DATA_DIR, 'videos');
const MEDIA_FILE = path.join(DATA_DIR, 'media.json');
const PLAYLIST_FILE = path.join(DATA_DIR, 'playlist.json');
const FFMPEG_LIST = path.join(DATA_DIR, 'ffmpeg-playlist.txt');

fs.mkdirSync(VIDEO_DIR, { recursive: true });

// Graphics text files (ticker / breaking / reporter / location) with
// defaults — created at startup so the API and FFmpeg always have them.
ensureGraphicsFiles();

if (!API_TOKEN || API_TOKEN.length < 32) {
  throw new Error('Set a strong API_TOKEN in .env');
}

// ---------------------------------------------------------------------------
// Secret scrubbing — API_TOKEN and both publishing URLs must never appear
// in any API response, log line, or error message. FFmpeg stderr can echo
// a publishing URL on connection failures, so every line is scrubbed
// before storage. The full URL, its hostname, and the stream key (last
// path segment) are all redacted, so no partial form can leak.
// ---------------------------------------------------------------------------
function scrubUrlSecrets(out, url) {
  if (!url) return out;
  out = out.split(url).join('[REDACTED]');
  try {
    const parsed = new URL(url);
    if (parsed.hostname) {
      out = out.split(parsed.hostname).join('[REDACTED]');
    }
  } catch {}
  // The stream key is the last path segment of the URL — scrub it even
  // when FFmpeg prints only part of the URL. Only long segments are
  // scrubbed so generic words like "live" are not mangled.
  const key = url.split('/').filter(Boolean).pop();
  if (key && key.length >= 8) out = out.split(key).join('[REDACTED]');
  return out;
}

function scrubSecrets(text) {
  let out = String(text == null ? '' : text);
  if (API_TOKEN) out = out.split(API_TOKEN).join('[REDACTED]');
  out = scrubUrlSecrets(out, FACEBOOK_RTMPS_URL);
  out = scrubUrlSecrets(out, YOUTUBE_RTMPS_URL);
  return out;
}

function readJson(file, fallback) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return fallback;
  }
}

function writeJson(file, data) {
  const tempFile = `${file}.tmp`;

  fs.writeFileSync(
    tempFile,
    JSON.stringify(data, null, 2),
    'utf8'
  );

  fs.renameSync(tempFile, file);
}

let mediaLibrary = readJson(MEDIA_FILE, []);
let playlist = readJson(PLAYLIST_FILE, []);

// Broadcast state.
// status values: 'offline' | 'starting' | 'sending' | 'live' | 'error' | 'stopping'
// 'starting' = FFmpeg process created, spawn not yet confirmed.
// 'sending' = FFmpeg spawned, frames not yet proven flowing.
// 'live' is set ONLY after FFmpeg writes its first progress line, which
// proves frames are flowing into the tee muxer. A spawned process alone
// is reported as 'sending', never 'live'. Per-destination delivery is
// NOT proven by a frame line — confirm it in YouTube Live Control Room
// and Facebook Live Producer.
let broadcastProcess = null;
let broadcastStatus = 'offline';
let startedAt = null;
let lastError = null;
let errorLog = '';
let connectTimer = null;
let shuttingDown = false;

function setBroadcastStatus(status) {
  broadcastStatus = status;
  // BUG FIX: startedAt must not survive a broadcast that is no longer
  // running — clear it whenever the state is offline or error.
  if (status === 'offline' || status === 'error') {
    startedAt = null;
  }
}

function clearConnectTimer() {
  if (connectTimer) {
    clearTimeout(connectTimer);
    connectTimer = null;
  }
}

// ---------------------------------------------------------------------------
// Rate limits. The general limiter runs before auth so token brute-forcing
// is throttled too. /health stays un-limited (monitoring).
// ---------------------------------------------------------------------------
const generalLimiter = rateLimit({
  windowMs: GENERAL_LIMIT_WINDOW_MS,
  limit: GENERAL_LIMIT_MAX,
  standardHeaders: 'draft-7',
  legacyHeaders: false,
  message: {
    success: false,
    message: 'Too many requests, please try again later'
  }
});

const uploadLimiter = rateLimit({
  windowMs: UPLOAD_LIMIT_WINDOW_MS,
  limit: UPLOAD_LIMIT_MAX,
  standardHeaders: 'draft-7',
  legacyHeaders: false,
  message: {
    success: false,
    message: 'Too many uploads, please try again later'
  }
});

function authenticate(req, res, next) {
  const header = req.headers.authorization || '';
  const supplied = header.startsWith('Bearer ')
    ? header.slice(7)
    : '';

  const expected = Buffer.from(API_TOKEN);
  const received = Buffer.from(supplied);

  if (
    expected.length !== received.length ||
    !crypto.timingSafeEqual(expected, received)
  ) {
    return res.status(401).json({
      success: false,
      message: 'Unauthorized'
    });
  }

  next();
}

// Public health check. Does not expose secrets.
app.get('/health', (req, res) => {
  res.json({
    success: true,
    service: 'Nigraan Cloud Engine',
    status: 'available'
  });
});

app.use('/api', generalLimiter);
app.use('/api', authenticate);

// List uploaded videos.
app.get('/api/media', (req, res) => {
  res.json({
    success: true,
    media: mediaLibrary
  });
});

// ---------------------------------------------------------------------------
// Upload validation — the file's ACTUAL video content is checked with
// ffprobe, not just its extension. A text file renamed to .mp4 is rejected
// and deleted. If ffprobe is unavailable, magic-byte sniffing is the
// fallback (EBML header for mkv/webm, 'ftyp' box for mp4/mov).
// ---------------------------------------------------------------------------
const VIDEO_EXTENSIONS = ['.mp4', '.mov', '.mkv', '.webm'];

function sniffVideoMagic(filePath) {
  try {
    const fd = fs.openSync(filePath, 'r');
    const buf = Buffer.alloc(12);
    fs.readSync(fd, buf, 0, 12, 0);
    fs.closeSync(fd);
    // EBML (mkv/webm): 1A 45 DF A3
    if (
      buf[0] === 0x1a && buf[1] === 0x45 &&
      buf[2] === 0xdf && buf[3] === 0xa3
    ) {
      return true;
    }
    // MP4/MOV: 'ftyp' box at offset 4
    if (buf.toString('ascii', 4, 8) === 'ftyp') return true;
    return false;
  } catch {
    return false;
  }
}

function probeVideo(filePath) {
  return new Promise((resolve) => {
    execFile(
      FFPROBE_PATH,
      [
        '-v', 'error',
        '-select_streams', 'v:0',
        '-show_entries', 'stream=codec_type',
        '-of', 'csv=p=0',
        filePath
      ],
      { timeout: 30000 },
      (error, stdout) => {
        if (error) {
          // ffprobe binary missing — fall back to magic bytes.
          if (error.code === 'ENOENT') {
            return resolve(sniffVideoMagic(filePath));
          }
          return resolve(false);
        }
        resolve(
          stdout
            .split('\n')
            .some((line) => line.trim() === 'video')
        );
      }
    );
  });
}

// Upload video.
const storage = multer.diskStorage({
  destination: (req, file, callback) => {
    callback(null, VIDEO_DIR);
  },

  filename: (req, file, callback) => {
    const ext = path.extname(file.originalname).toLowerCase();

    if (!VIDEO_EXTENSIONS.includes(ext)) {
      return callback(new Error('Unsupported video extension'));
    }

    // Server-generated name — the user's filename is never used on disk.
    callback(null, `${crypto.randomUUID()}${ext}`);
  }
});

const upload = multer({
  storage,
  limits: {
    fileSize: 2 * 1024 * 1024 * 1024
  }
});

app.post(
  '/api/media/upload',
  uploadLimiter,
  upload.single('video'),
  async (req, res, next) => {
    try {
      if (!req.file) {
        return res.status(400).json({
          success: false,
          message: 'Video file is required'
        });
      }

      const isVideo = await probeVideo(req.file.path);

      if (!isVideo) {
        try {
          fs.unlinkSync(req.file.path);
        } catch {}
        return res.status(400).json({
          success: false,
          message: 'Uploaded file is not a valid video'
        });
      }

      const item = {
        id: crypto.randomUUID(),
        title: path.basename(
          req.body.title || req.file.originalname,
          path.extname(req.file.originalname)
        ),
        fileName: req.file.filename,
        size: req.file.size,
        uploadedAt: new Date().toISOString()
      };

      mediaLibrary.push(item);

      writeJson(MEDIA_FILE, mediaLibrary);

      res.status(201).json({
        success: true,
        message: 'Video uploaded successfully',
        media: item
      });
    } catch (error) {
      next(error);
    }
  }
);

// Get playlist.
app.get('/api/playlist', (req, res) => {
  res.json({
    success: true,
    playlist
  });
});

// Replace playlist using uploaded media IDs.
app.put('/api/playlist', (req, res) => {
  if (broadcastProcess) {
    return res.status(409).json({
      success: false,
      message: 'Stop broadcast before replacing playlist'
    });
  }

  const ids = req.body.mediaIds;

  if (
    !Array.isArray(ids) ||
    ids.some(id => typeof id !== 'string')
  ) {
    return res.status(400).json({
      success: false,
      message: 'mediaIds must be an array of strings'
    });
  }

  const uniqueIds = [...new Set(ids)];

  const selected = uniqueIds.map(id =>
    mediaLibrary.find(item => item.id === id)
  );

  if (selected.some(item => !item)) {
    return res.status(400).json({
      success: false,
      message: 'One or more media IDs do not exist'
    });
  }

  playlist = selected;

  writeJson(PLAYLIST_FILE, playlist);

  res.json({
    success: true,
    message: 'Playlist saved',
    playlist
  });
});

// Graphics settings (ticker / breaking / reporter / location text).
// Behind auth (registered after app.use('/api', authenticate)) and
// after express.json(), so req.body is parsed.
app.get('/api/graphics', (req, res) => {
  try {
    res.json({
      success: true,
      graphics: getGraphicsStatus()
    });
  } catch (error) {
    res.status(500).json({
      success: false,
      error: 'Could not load graphics settings.'
    });
  }
});

app.put('/api/graphics', (req, res) => {
  try {
    const graphics = updateGraphics(req.body);

    res.json({
      success: true,
      message: 'Graphics settings saved.',
      graphics
    });
  } catch (error) {
    res.status(400).json({
      success: false,
      error: error.message
    });
  }
});

// ---------------------------------------------------------------------------
// Build FFmpeg concat playlist. Path traversal defense: media is addressed
// only by server-generated UUID file names. Any fileName that is not a
// UUID + allowed extension, or that escapes VIDEO_DIR, is rejected.
// ---------------------------------------------------------------------------
const SAFE_FILE_NAME = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(mp4|mov|mkv|webm)$/i;

function createFFmpegPlaylist() {
  if (!playlist.length) {
    throw new Error('Playlist is empty');
  }

  const videoDir = path.resolve(VIDEO_DIR);

  const entries = playlist.map(item => {
    if (!SAFE_FILE_NAME.test(item.fileName || '')) {
      throw new Error(`Invalid media file name: ${item.title}`);
    }

    const fullPath = path.resolve(videoDir, item.fileName);

    if (!fullPath.startsWith(videoDir + path.sep)) {
      throw new Error(`Invalid media file name: ${item.title}`);
    }

    if (!fs.existsSync(fullPath)) {
      throw new Error(`Missing video file: ${item.title}`);
    }

    // Filenames are generated UUIDs, so they contain no quotes.
    return `file '${fullPath}'`;
  });

  fs.writeFileSync(
    FFMPEG_LIST,
    entries.join('\n') + '\n',
    'utf8'
  );
}

// Start continuous cloud playout to Facebook + YouTube simultaneously
// (FFmpeg tee muxer) with the news graphics burned in.
app.post('/api/broadcast/start', (req, res) => {
  if (broadcastProcess) {
    return res.status(409).json({
      success: false,
      message: 'Broadcast is already running'
    });
  }

  let targets;
  let teeOutput;
  let graphics;

  try {
    createFFmpegPlaylist();

    targets = getStreamTargets();
    teeOutput = buildTeeOutput(targets);

    // Graphics are mandatory for the broadcast: a missing font fails
    // the start instead of silently streaming without graphics.
    graphics = getGraphicsArgs();
  } catch (error) {
    return res.status(400).json({
      success: false,
      message: scrubSecrets(error.message)
    });
  }

  const args = [
    '-hide_banner',
    '-loglevel', 'info',
    '-re',
    '-stream_loop', '-1',
    '-f', 'concat',
    '-safe', '0',
    '-i', FFMPEG_LIST,

    // Optional Nigraan TV logo input
    ...graphics.inputArgs,

    // Apply the graphics to the main video
    '-filter_complex', graphics.filterGraph,

    // Video and audio mapping (audio comes from the playlist input)
    '-map', graphics.videoMap,
    '-map', '0:a:0?',

    // Video encoding
    '-c:v', 'libx264',
    '-preset', 'veryfast',
    '-pix_fmt', 'yuv420p',
    '-r', '25',
    '-g', '50',
    '-b:v', '3500k',

    // Audio encoding
    '-c:a', 'aac',
    '-b:a', '128k',
    '-ar', '44100',

    // Send to both configured platforms
    '-f', 'tee',
    '-use_fifo', '1',
    '-fifo_options', 'attempt_recovery=1:recovery_wait_time=5',
    teeOutput
  ];

  lastError = null;
  errorLog = '';

  try {
    const child = spawn(FFMPEG_PATH, args, {
      stdio: ['ignore', 'ignore', 'pipe']
    });

    broadcastProcess = child;
    setBroadcastStatus('starting');
    startedAt = new Date().toISOString();

    // Parse FFmpeg stderr line by line. Progress lines ("frame= ...")
    // prove frames are flowing into the tee muxer — that is the ONLY
    // signal that moves status to 'live'. They are not errors and are
    // not stored. A spawned process alone is 'sending', never 'live'.
    // Per-destination delivery is NOT proven by a frame line (the tee
    // feeds both outputs from one encode). All other lines are scrubbed
    // of secrets first.
    let stderrBuffer = '';

    child.stderr.on('data', chunk => {
      stderrBuffer += chunk.toString();
      const lines = stderrBuffer.split('\n');
      stderrBuffer = lines.pop();

      for (const line of lines) {
        // Only a NON-ZERO frame count proves frames are flowing.
        // FFmpeg prints a final "frame= 0" line even when the
        // conversion fails — that must never count as 'live'.
        if (/^\s*frame=\s*[1-9]\d*/.test(line)) {
          if (broadcastProcess === child &&
              (broadcastStatus === 'starting' ||
               broadcastStatus === 'sending')) {
            setBroadcastStatus('live');
            clearConnectTimer();
          }
          continue;
        }
        errorLog = (errorLog + scrubSecrets(line) + '\n').slice(-4000);
      }
    });

    // If FFmpeg never proves frames are flowing, fail honestly instead
    // of reporting 'sending' forever.
    connectTimer = setTimeout(() => {
      if (broadcastProcess === child &&
          (broadcastStatus === 'starting' ||
           broadcastStatus === 'sending')) {
        lastError =
          'Stream connection timed out after 30s ' +
          '(destinations unreachable or stream keys rejected)';
        try {
          child.kill('SIGTERM');
        } catch {}
        // FFmpeg can block in network retries after SIGTERM — force
        // it after 10s so the status reports 'error' promptly.
        setTimeout(() => {
          if (broadcastProcess === child) {
            try { child.kill('SIGKILL'); } catch {}
          }
        }, 10000);
      }
    }, 30000);

    child.on('spawn', () => {
      // Spawn alone proves nothing about the destinations — the status
      // moves to 'sending' (process up, frames not yet proven).
      if (broadcastProcess === child &&
          broadcastStatus === 'starting') {
        setBroadcastStatus('sending');
      }
    });

    child.on('error', error => {
      clearConnectTimer();
      lastError = scrubSecrets(error.message);
      setBroadcastStatus('error');

      if (broadcastProcess === child) {
        broadcastProcess = null;
      }
    });

    child.on('close', (code, signal) => {
      clearConnectTimer();

      if (broadcastProcess !== child) return;
      broadcastProcess = null;

      if (broadcastStatus === 'stopping') {
        setBroadcastStatus('offline');
        return;
      }

      // Any FFmpeg exit while a broadcast was requested is a failure —
      // FFmpeg is NOT auto-restarted (a tight restart loop would hammer
      // a bad destination). The operator restarts via the API; systemd
      // restarts the backend itself if it crashes (see DEPLOY.md).
      if (!lastError) {
        if (code !== 0) {
          // Prefer the most informative error line FFmpeg printed.
          const errorLines = errorLog
            .split('\n')
            .filter(line =>
              /error|refused|timed out|failed|invalid|cannot|unable|denied|closed/i
                .test(line)
            );
          lastError = errorLines.length
            ? errorLines[errorLines.length - 1].trim()
            : `FFmpeg exited with code ${code}, signal ${signal}`;
        } else {
          lastError =
            'FFmpeg exited unexpectedly while broadcast was requested';
        }
      }

      setBroadcastStatus('error');
    });

    res.json({
      success: true,
      message: 'Broadcast process started.',
      status: broadcastStatus,
      destinations: targets.map(target => ({
        name: target.name,
        configured: true,
        status: 'connection_unverified'
      }))
    });
  } catch (error) {
    clearConnectTimer();
    broadcastProcess = null;
    lastError = scrubSecrets(error.message);
    setBroadcastStatus('error');

    res.status(500).json({
      success: false,
      message: 'Unable to start FFmpeg',
      error: scrubSecrets(error.message)
    });
  }
});

// Stop broadcast.
app.post('/api/broadcast/stop', (req, res) => {
  if (!broadcastProcess) {
    setBroadcastStatus('offline');

    return res.json({
      success: true,
      message: 'No active broadcast',
      status: broadcastStatus
    });
  }

  const child = broadcastProcess;

  setBroadcastStatus('stopping');

  child.once('close', () => {
    if (broadcastProcess === child) {
      broadcastProcess = null;
      setBroadcastStatus('offline');
    }
  });

  child.kill('SIGTERM');

  res.json({
    success: true,
    message: 'Stop signal sent',
    status: broadcastStatus
  });
});

// Broadcast status.
app.get('/api/broadcast/status', (req, res) => {
  res.json({
    success: true,
    status: broadcastStatus,
    startedAt,
    lastError,
    playlistCount: playlist.length,
    destinations: [
      {
        name: 'facebook',
        configured: Boolean(process.env.FACEBOOK_RTMPS_URL)
      },
      {
        name: 'youtube',
        configured: Boolean(process.env.YOUTUBE_RTMPS_URL)
      }
    ]
  });
});

// Configured destinations (Facebook / YouTube) — names and whether
// each is configured only. Stream keys and URLs are never returned.
app.get('/api/broadcast/destinations', (req, res) => {
  const destinations = [
    {
      name: 'facebook',
      configured: Boolean(process.env.FACEBOOK_RTMPS_URL)
    },
    {
      name: 'youtube',
      configured: Boolean(process.env.YOUTUBE_RTMPS_URL)
    }
  ];

  res.json({
    success: true,
    destinations
  });
});

// Upload errors.
app.use((error, req, res, next) => {
  if (error instanceof multer.MulterError) {
    return res.status(400).json({
      success: false,
      message: scrubSecrets(error.message)
    });
  }

  if (error) {
    return res.status(400).json({
      success: false,
      message: scrubSecrets(error.message)
    });
  }

  next();
});

// ---------------------------------------------------------------------------
// Graceful shutdown — SIGTERM (systemd stop / VPS reboot) and SIGINT.
// FFmpeg is stopped cleanly first, then the HTTP server closes.
// ---------------------------------------------------------------------------
const server = app.listen(PORT, '0.0.0.0', () => {
  console.log(`Nigraan Cloud Engine listening on port ${PORT}`);
});

function waitForChildExit(child, timeoutMs) {
  return new Promise((resolve) => {
    let done = false;
    const finish = () => {
      if (!done) {
        done = true;
        resolve();
      }
    };
    child.once('close', finish);
    setTimeout(() => {
      try {
        child.kill('SIGKILL');
      } catch {}
      finish();
    }, timeoutMs);
  });
}

async function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(`Received ${signal}, shutting down...`);

  if (broadcastProcess) {
    const child = broadcastProcess;
    setBroadcastStatus('stopping');
    try {
      child.kill('SIGTERM');
    } catch {}
    await waitForChildExit(child, 5000);
    broadcastProcess = null;
    setBroadcastStatus('offline');
  }

  server.close(() => process.exit(0));
  setTimeout(() => process.exit(1), 10000);
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
