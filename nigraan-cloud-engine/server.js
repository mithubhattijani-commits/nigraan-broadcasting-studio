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

// Honest-live tracking. A `frame=` progress line only proves the
// encoder is running — with the tee FIFO, FFmpeg keeps encoding (and
// keeps printing frame= lines) while every destination is unreachable,
// because the frames pile up in the FIFOs. So 'live' requires the
// frame NUMBER to keep ADVANCING, and a stall is detected:
//   LIVE_MIN_FRAMES — 'live' only after this many frames have been
//     encoded. Measured: with both destinations unreachable, the
//     encoder stalls at 25 frames (~1s of video) when the tee FIFOs
//     fill — so 100 frames (4s of video, 4x margin) can only be
//     reached by a stream that is actually flowing. A TIME-based
//     gate does NOT work: encoding speed varies with CPU load, so
//     "5s of advance" can pass while only ~25 frames were encoded.
//   STALL_MS — if no new frame is encoded for this long while a
//     broadcast is running, the stream has stalled (FIFOs full,
//     destinations unreachable) and the status becomes 'error'.
//     30s, not 15s: when ONE destination dies, the tee's blocked
//     FIFO throttles the encoder to ~1 frame per 13s (measured) —
//     a 15s threshold would false-positive on a stream that is
//     still delivering to the other destination.
const LIVE_MIN_FRAMES = 100;
const STALL_MS = 30000;
let lastFrameNumber = 0;
let lastFrameAdvanceAt = null;
let stallTimer = null;
// Destinations whose tee FIFO reported an open failure, with the
// (scrubbed) reason — used to explain a stall in lastError.
const failedDestinations = new Map();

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

function clearStallTimer() {
  if (stallTimer) {
    clearInterval(stallTimer);
    stallTimer = null;
  }
}

// Kill a broadcast FFmpeg child: SIGTERM, then SIGKILL after 5s if it
// survives. FFmpeg can block writing to full tee FIFOs and ignore
// SIGTERM for a long time (proven: a 25s observation needed SIGKILL),
// so a plain SIGTERM is not enough to stop a stalled stream.
function killBroadcastChild(child) {
  try { child.kill('SIGTERM'); } catch {}
  setTimeout(() => { try { child.kill('SIGKILL'); } catch {} }, 5000);
}

// Periodic stall check (runs every 5s while a broadcast is live).
// If no new frame has been encoded for STALL_MS, the encoder is
// blocked on full tee FIFOs — every destination is unreachable or
// rejecting the connection — so the stream is NOT live, whatever the
// last progress line said.
function checkFrameStall() {
  if (!broadcastProcess) return;
  if (!(broadcastStatus === 'live' ||
        broadcastStatus === 'sending' ||
        broadcastStatus === 'starting')) return;
  if (lastFrameNumber <= 0 || lastFrameAdvanceAt == null) return;
  if (Date.now() - lastFrameAdvanceAt <= STALL_MS) return;

  let reason = `Stream stalled — no new frames for ${STALL_MS / 1000}s`;
  if (failedDestinations.size) {
    const parts = [...failedDestinations.entries()]
      .map(([name, r]) => `${name} (${r})`);
    reason += `; destinations failed: ${parts.join(', ')}`;
  }
  reason += ' (destinations unreachable or stream keys rejected)';
  lastError = scrubSecrets(reason);
  const child = broadcastProcess;
  setBroadcastStatus('error');
  killBroadcastChild(child);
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
  lastFrameNumber = 0;
  lastFrameAdvanceAt = null;
  failedDestinations.clear();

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
      // FFmpeg progress lines are \r-separated, not \n. Without
      // this, a stream that produces no \n-terminated output after
      // startup (e.g. hanging destinations, which connect then go
      // silent) would never have its frame= lines parsed — neither
      // the live gate nor the stall detector would ever see a frame.
      stderrBuffer += chunk.toString().replace(/\r/g, '\n');
      const lines = stderrBuffer.split('\n');
      stderrBuffer = lines.pop();

      for (const line of lines) {
        // A `frame=` line only proves the encoder is running. With the
        // tee FIFO, FFmpeg keeps printing the SAME frame number while
        // every destination is unreachable (frames pile up in the
        // FIFOs), so 'live' requires the frame NUMBER to keep
        // ADVANCING — and to pass LIVE_MIN_FRAMES, which a stalled
        // encoder never reaches (it blocks at ~25 frames when the
        // FIFOs fill). FFmpeg prints a final "frame= 0" line even
        // when the conversion fails — that must never count as 'live'.
        const frameMatch = line.match(/^\s*frame=\s*(\d+)/);
        if (frameMatch) {
          const n = Number(frameMatch[1]);
          if (n > lastFrameNumber) {
            lastFrameNumber = n;
            lastFrameAdvanceAt = Date.now();
            if (broadcastProcess === child &&
                (broadcastStatus === 'starting' ||
                 broadcastStatus === 'sending') &&
                lastFrameNumber >= LIVE_MIN_FRAMES) {
              setBroadcastStatus('live');
              clearConnectTimer();
            }
          }
          continue;
        }
        // Tee slave failure: "[fifo @ 0x...] Error opening <url>: <reason>".
        // The URL holds the stream key, so only the destination name
        // and the reason (after the URL) are remembered — never the URL.
        const fifoMatch = line.match(/\[fifo @ [^\]]+\] Error opening (.*)/);
        if (fifoMatch) {
          const rest = fifoMatch[1];
          for (const [name, url] of [
            ['facebook', FACEBOOK_RTMPS_URL],
            ['youtube', YOUTUBE_RTMPS_URL],
          ]) {
            if (url && rest.startsWith(url)) {
              failedDestinations.set(
                name,
                scrubSecrets(rest.slice(url.length).replace(/^:\s*/, '')),
              );
              break;
            }
          }
        }
        errorLog = (errorLog + scrubSecrets(line) + '\n').slice(-4000);
      }
    });

    // If FFmpeg never proves frames are flowing, fail honestly instead
    // of reporting 'sending' forever. 60s (not 30s): a slow encoder
    // legitimately needs up to ~30s to reach LIVE_MIN_FRAMES, and
    // the stall detector already fails a blocked stream 30s after
    // its last frame — this timer is only the backstop for a stream
    // that trickles frames but never reaches 'live' (e.g. hanging
    // destinations, where a frame still slips through every ~20s).
    // The status is set to 'error' HERE, not when FFmpeg exits —
    // the child can take seconds to die after SIGTERM, and the
    // status must already say the broadcast failed.
    connectTimer = setTimeout(() => {
      if (broadcastProcess === child &&
          (broadcastStatus === 'starting' ||
           broadcastStatus === 'sending')) {
        lastError =
          'Stream connection timed out after 60s ' +
          '(destinations unreachable or stream keys rejected)';
        setBroadcastStatus('error');
        killBroadcastChild(child);
      }
    }, 60000);
    // Stall watchdog: frames must keep ADVANCING, not just be printed.
    clearStallTimer();
    stallTimer = setInterval(checkFrameStall, 5000);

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
      clearStallTimer();
      lastError = scrubSecrets(error.message);
      setBroadcastStatus('error');

      if (broadcastProcess === child) {
        broadcastProcess = null;
      }
    });

    child.on('close', (code, signal) => {
      clearConnectTimer();
      clearStallTimer();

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
    clearStallTimer();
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
  // FFmpeg can block writing to full tee FIFOs and ignore SIGTERM
  // (proven: a stalled stream needed SIGKILL) — force it after 5s
  // so a stop never hangs in 'stopping'.
  setTimeout(() => {
    if (broadcastProcess === child) {
      try { child.kill('SIGKILL'); } catch {}
    }
  }, 5000);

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
// Crash recovery: if a previous server process was killed (SIGKILL /
// power loss), its FFmpeg child survives as an orphan and keeps
// streaming while a restarted server reports 'offline'. If the
// operator then starts a new broadcast, two FFmpeg processes would
// stream to the same destinations. On startup, kill any FFmpeg whose
// command line references THIS engine's playlist file, so a restart
// can never produce duplicate streams. Only the ffmpeg binary itself
// is matched — never node or a shell.
(function killStaleBroadcastFfmpeg() {
  try {
    const { execFileSync } = require('child_process');
    const out = execFileSync('pgrep', ['-af', FFMPEG_LIST], { encoding: 'utf8' });
    for (const line of out.split('\n')) {
      const m = line.match(/^\s*(\d+)\s+(.*)$/);
      if (!m) continue;
      const pid = Number(m[1]);
      const cmdline = m[2] || '';
      if (!/(^|\/)ffmpeg(\s|$)/.test(cmdline)) continue;
      if (!pid || pid === process.pid) continue;
      console.log(`Removing stale broadcast FFmpeg (pid ${pid}) from a previous server process.`);
      try { process.kill(pid, 'SIGTERM'); } catch {}
      // An orphan blocked on full tee FIFOs may ignore SIGTERM.
      setTimeout(() => { try { process.kill(pid, 'SIGKILL'); } catch {} }, 3000);
    }
  } catch (e) {
    // pgrep exits 1 when nothing matches — that is the normal case.
    // ENOENT means pgrep is not installed on this system.
    if (e && e.code !== 1 && e.code !== 'ENOENT') {
      console.log(`Stale-broadcast sweep skipped: ${e.message}`);
    }
  }
})();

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
