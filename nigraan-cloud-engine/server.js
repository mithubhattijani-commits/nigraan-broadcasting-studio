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
  getGraphicsArgs,
  setReporterPhoto,
  clearReporterPhoto,
  probeImage,
  PHOTO_PATH
} = require('./graphics_engine');
const { applyYouTubePrivacy } = require('./youtube_privacy');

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
// Privacy tokens (§4.5). All optional; the YouTube three enable
// privacy control, the Facebook two are stored, not used, in v1.0.1.
const YOUTUBE_OAUTH_CLIENT_ID = process.env.YOUTUBE_OAUTH_CLIENT_ID;
const YOUTUBE_OAUTH_CLIENT_SECRET = process.env.YOUTUBE_OAUTH_CLIENT_SECRET;
const YOUTUBE_OAUTH_REFRESH_TOKEN = process.env.YOUTUBE_OAUTH_REFRESH_TOKEN;
const FACEBOOK_PAGE_ID = process.env.FACEBOOK_PAGE_ID;
const FACEBOOK_PAGE_ACCESS_TOKEN = process.env.FACEBOOK_PAGE_ACCESS_TOKEN;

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
const FFMPEG_BREAKING_LIST = path.join(DATA_DIR, 'ffmpeg-breaking.txt');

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
  // The five privacy tokens (§4.5) are secrets too — a refresh token
  // or Page token in an FFmpeg log or error response is a leak.
  for (const value of [
    YOUTUBE_OAUTH_CLIENT_ID,
    YOUTUBE_OAUTH_CLIENT_SECRET,
    YOUTUBE_OAUTH_REFRESH_TOKEN,
    FACEBOOK_PAGE_ID,
    FACEBOOK_PAGE_ACCESS_TOKEN
  ]) {
    if (value && value.length >= 8) {
      out = out.split(value).join('[REDACTED]');
    }
  }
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

// Breaking-news state (§3). While breaking is active the breaking
// FFmpeg child is the current child (broadcastProcess); when it
// finishes normally (exit 0) the playlist loop resumes from the top
// — the exact resume position inside the playlist is NOT preserved.
// `status` values: 'idle' | 'playing' only.
let breaking = {
  active: false,
  mediaIds: [],
  introMediaId: null,
  repeat: 1,
  currentRepeat: 0,
  startedAt: null
};
// Which kind of child broadcastProcess currently is:
// 'playlist' | 'breaking' | null. The close handler uses this to
// decide whether an exit means "resume the playlist" (breaking exit
// 0) or "broadcast failed" (playlist exit, breaking error exit).
let currentChildKind = null;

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
// Breaking-news helpers (§3) and the shared FFmpeg child machinery.
// The playlist child and the breaking child share one lifecycle:
// spawn → 'starting' → 'sending' → 'live' (frame gate) → close.
// The close handler is kind-aware: a breaking child exiting 0 means
// "breaking finished, resume the playlist"; any other exit is a
// failure and the playlist is NOT silently resumed.
// ---------------------------------------------------------------------------
function resetBreaking() {
  breaking = {
    active: false,
    mediaIds: [],
    introMediaId: null,
    repeat: 1,
    currentRepeat: 0,
    startedAt: null
  };
}

function publicBreaking() {
  return {
    status: breaking.active ? 'playing' : 'idle',
    mediaIds: [...breaking.mediaIds],
    introMediaId: breaking.introMediaId,
    repeat: breaking.repeat,
    currentRepeat: breaking.currentRepeat,
    startedAt: breaking.startedAt
  };
}

// First video file of a media list, for the ffprobe frame-size probe
// in getGraphicsArgs(). Null when the list is empty / file missing.
function firstVideoPath(items) {
  const first = items && items[0];
  if (!first || !SAFE_FILE_NAME.test(first.fileName || '')) return null;
  const fullPath = path.resolve(VIDEO_DIR, first.fileName);
  return fs.existsSync(fullPath) ? fullPath : null;
}

// Build the full FFmpeg argument list for one child: playlist loop
// (loop=true, -stream_loop -1) or a finite breaking run (loop=false).
// Throws on an empty playlist / unconfigured destinations / missing
// font / missing configured reporter photo — the caller turns that
// into a 400 before any child is spawned or killed.
function buildFfmpegArgs({ listFile, loop, firstVideo }) {
  const targets = getStreamTargets();
  const teeOutput = buildTeeOutput(targets);

  // Graphics are mandatory for the broadcast: a missing font fails
  // the start instead of silently streaming without graphics.
  const graphics = getGraphicsArgs(firstVideo);

  const args = [
    '-hide_banner',
    '-loglevel', 'info',
    '-re'
  ];

  if (loop) {
    args.push('-stream_loop', '-1');
  }

  args.push(
    '-f', 'concat',
    '-safe', '0',
    '-i', listFile,

    // Optional Nigraan TV logo / reporter photo inputs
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
  );

  return { args, targets };
}

// Spawn one broadcast child (playlist or breaking) and wire the
// honest-live machinery to it: frame-gate, stall detector, 60s
// connect watchdog. startedAt is NOT touched here — it is set once
// by the broadcast start and survives breaking interrupts.
function spawnBroadcastChild(kind, args) {
  lastError = null;
  errorLog = '';
  lastFrameNumber = 0;
  lastFrameAdvanceAt = null;
  failedDestinations.clear();

  const child = spawn(FFMPEG_PATH, args, {
    stdio: ['ignore', 'ignore', 'pipe']
  });

  broadcastProcess = child;
  currentChildKind = kind;
  setBroadcastStatus('starting');

  // Parse FFmpeg stderr line by line. Progress lines ("frame= ...")
  // prove frames are flowing into the tee muxer — that is the ONLY
  // signal that moves status to 'live'. They are not errors and are
  // not stored. A spawned process alone is 'sending', never 'live'.
  // Per-destination delivery is NOT proven by a frame line (the tee
  // feeds both outputs from one encode). All other lines are scrubbed
  // of secrets first.
  let stderrBuffer = '';

  child.stderr.on('data', chunk => {
    // Ignore stderr from a child that has already been swapped out
    // (e.g. the playlist child dying while the breaking child runs)
    // so its lines cannot pollute the new child's error log or
    // frame counting.
    if (broadcastProcess !== child) return;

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
    if (broadcastProcess !== child) return;
    clearConnectTimer();
    clearStallTimer();
    lastError = scrubSecrets(error.message);
    setBroadcastStatus('error');
    broadcastProcess = null;
    currentChildKind = null;
  });

  child.on('close', (code, signal) => {
    // A child that was already swapped out (playlist child killed
    // for a breaking interrupt, or vice versa) must not touch the
    // new child's timers or status.
    if (broadcastProcess !== child) return;
    clearConnectTimer();
    clearStallTimer();

    broadcastProcess = null;
    currentChildKind = null;

    if (broadcastStatus === 'stopping') {
      resetBreaking();
      setBroadcastStatus('offline');
      return;
    }

    if (kind === 'breaking') {
      if (code === 0) {
        // Breaking finished normally (all repeats played) — resume
        // the playlist loop automatically, from the top.
        resetBreaking();
        try {
          resumePlaylistLoop();
        } catch (error) {
          lastError = scrubSecrets(error.message);
          setBroadcastStatus('error');
        }
        return;
      }

      // The breaking child stalled or exited with an error: report
      // `error` with `lastError` and do NOT silently resume the
      // playlist — the operator restarts via the API (same
      // "no auto-restart" rule as the main loop).
      resetBreaking();
      if (!lastError) {
        if (code !== null && code !== 0) {
          const errorLines = errorLog
            .split('\n')
            .filter(line =>
              /error|refused|timed out|failed|invalid|cannot|unable|denied|closed/i
                .test(line)
            );
          lastError = errorLines.length
            ? errorLines[errorLines.length - 1].trim()
            : `Breaking news FFmpeg exited with code ${code}, signal ${signal}`;
        } else {
          lastError =
            'Breaking news FFmpeg exited unexpectedly';
        }
      }
      setBroadcastStatus('error');
      return;
    }

    // Playlist child: any FFmpeg exit while a broadcast was requested
    // is a failure — FFmpeg is NOT auto-restarted (a tight restart
    // loop would hammer a bad destination). The operator restarts via
    // the API; systemd restarts the backend itself if it crashes
    // (see DEPLOY.md).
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

  return child;
}

// Restart the playlist loop from the top (used after a breaking run
// finishes normally and after a manual breaking stop). startedAt is
// the ORIGINAL broadcast start time and is NOT reset here.
function resumePlaylistLoop() {
  createFFmpegPlaylist();
  const { args } = buildFfmpegArgs({
    listFile: FFMPEG_LIST,
    loop: true,
    firstVideo: firstVideoPath(playlist)
  });
  spawnBroadcastChild('playlist', args);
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
  if (broadcastProcess || breaking.active) {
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
// Reporter photo upload (§1). The server NEVER mattes — it stores the
// app's cutout byte-for-byte at one fixed path (re-upload replaces,
// no orphans) and overlays it with format=rgba (§1.6). PNG/JPEG only,
// 10 MB max, magic-byte checked: a non-image renamed to .png/.jpg is
// rejected. Stored atomically (write .tmp, rename over).
// ---------------------------------------------------------------------------
const PHOTO_EXTENSIONS = ['.png', '.jpg', '.jpeg'];
const PHOTO_MAX_BYTES = 10 * 1024 * 1024;

const photoUpload = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: PHOTO_MAX_BYTES },
  fileFilter: (req, file, callback) => {
    const ext = path.extname(file.originalname).toLowerCase();
    if (!PHOTO_EXTENSIONS.includes(ext)) {
      return callback(new Error('Unsupported photo extension'));
    }
    callback(null, true);
  }
});

app.post(
  '/api/graphics/reporter/photo',
  uploadLimiter,
  photoUpload.single('photo'),
  (req, res, next) => {
    try {
      if (!req.file) {
        return res.status(400).json({
          success: false,
          message: 'Photo file is required'
        });
      }

      // Magic-byte + header check (extension alone is not trusted).
      const dims = probeImage(req.file.buffer);
      if (!dims) {
        return res.status(400).json({
          success: false,
          message: 'Uploaded file is not a valid image'
        });
      }

      // Optional `name` field — validated BEFORE the file is written,
      // so a bad name writes nothing.
      let name;
      if (req.body && req.body.name !== undefined) {
        if (typeof req.body.name !== 'string') {
          return res.status(400).json({
            success: false,
            message: 'name must be a string'
          });
        }
        name = req.body.name;
      }

      fs.mkdirSync(path.dirname(PHOTO_PATH), { recursive: true });
      const tempPhoto = `${PHOTO_PATH}.tmp`;
      fs.writeFileSync(tempPhoto, req.file.buffer);
      fs.renameSync(tempPhoto, PHOTO_PATH);

      const photo = {
        fileName: 'reporter_photo.png',
        width: dims.width,
        height: dims.height,
        size: req.file.buffer.length,
        hasAlpha: dims.hasAlpha,
        uploadedAt: new Date().toISOString()
      };

      // Reporter metadata is updated in the same request; the name,
      // when supplied, is stored as reporter.name (and synced to
      // reporter.txt by setReporterPhoto).
      setReporterPhoto(photo, name);

      res.status(201).json({
        success: true,
        message: 'Reporter photo uploaded successfully',
        photo
      });
    } catch (error) {
      next(error);
    }
  }
);

// Remove the reporter photo (idempotent — 200 even when no photo
// exists). Clears reporter.photo in reporter.json; the file is gone.
app.delete('/api/graphics/reporter/photo', (req, res) => {
  try {
    fs.unlinkSync(PHOTO_PATH);
  } catch {}
  try {
    fs.unlinkSync(`${PHOTO_PATH}.tmp`);
  } catch {}

  clearReporterPhoto();

  res.json({
    success: true,
    message: 'Reporter photo removed.'
  });
});

// ---------------------------------------------------------------------------
// Build FFmpeg concat playlist. Path traversal defense: media is addressed
// only by server-generated UUID file names. Any fileName that is not a
// UUID + allowed extension, or that escapes VIDEO_DIR, is rejected.
// ---------------------------------------------------------------------------
const SAFE_FILE_NAME = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.(mp4|mov|mkv|webm)$/i;

function writeConcatList(items, filePath) {
  const videoDir = path.resolve(VIDEO_DIR);

  const entries = items.map(item => {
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
    filePath,
    entries.join('\n') + '\n',
    'utf8'
  );
}

function createFFmpegPlaylist() {
  if (!playlist.length) {
    throw new Error('Playlist is empty');
  }

  writeConcatList(playlist, FFMPEG_LIST);
}

// Breaking run list: the intro (when present) plays ONCE, then the
// breaking clips play `repeat` times in sequence. No -stream_loop:
// the breaking FFmpeg is a finite run and its exit code 0 is the
// "breaking finished" signal that triggers the playlist resume.
// Returns the ordered media items (for the frame-size probe).
function createBreakingPlaylist(mediaIds, introMediaId, repeat) {
  const items = [];

  if (introMediaId) {
    items.push(mediaLibrary.find(item => item.id === introMediaId));
  }

  for (let round = 0; round < repeat; round++) {
    for (const id of mediaIds) {
      items.push(mediaLibrary.find(item => item.id === id));
    }
  }

  if (items.some(item => !item)) {
    throw new Error('One or more media IDs do not exist');
  }

  writeConcatList(items, FFMPEG_BREAKING_LIST);
  return items;
}

// Privacy outcome messages (§4.4 — exact strings, the app displays
// them verbatim). privacyApplied is true ONLY when the requested
// privacy was confirmed applied on YouTube by the platform API.
function privacyOutcome(privacy, youtube) {
  if (youtube.applied) {
    return {
      applied: true,
      message: `Privacy set to ${privacy} on YouTube. Facebook streams use the Page's default audience.`
    };
  }
  switch (youtube.reason) {
    case 'tokens_not_configured':
      return {
        applied: false,
        message: "YouTube privacy not configured — the stream is live with YouTube's default visibility. Set the YouTube OAuth tokens in the server .env to enable privacy control."
      };
    case 'broadcast_not_found':
      return {
        applied: false,
        message: "YouTube privacy could not be set — no matching live stream found. The stream is live with YouTube's default visibility."
      };
    default:
      return {
        applied: false,
        message: "YouTube privacy could not be set — the stream is live with YouTube's default visibility. Check the server logs."
      };
  }
}

// Start continuous cloud playout to Facebook + YouTube simultaneously
// (FFmpeg tee muxer) with the news graphics burned in.
app.post('/api/broadcast/start', async (req, res) => {
  if (broadcastProcess) {
    return res.status(409).json({
      success: false,
      message: 'Broadcast is already running'
    });
  }

  const body = req.body && typeof req.body === 'object' ? req.body : {};
  const privacy = body.privacy === undefined ? 'public' : body.privacy;

  if (
    typeof privacy !== 'string' ||
    !['public', 'unlisted', 'private'].includes(privacy)
  ) {
    return res.status(400).json({
      success: false,
      message: 'privacy must be one of: public, unlisted, private'
    });
  }

  let ffmpegArgs;
  let targets;

  try {
    createFFmpegPlaylist();
    ({ args: ffmpegArgs, targets } = buildFfmpegArgs({
      listFile: FFMPEG_LIST,
      loop: true,
      firstVideo: firstVideoPath(playlist)
    }));
  } catch (error) {
    return res.status(400).json({
      success: false,
      message: scrubSecrets(error.message)
    });
  }

  // YouTube privacy is applied via the Live Streaming API BEFORE
  // FFmpeg spawns, so the broadcast exists with the right privacy
  // when the RTMP push arrives. A privacy failure NEVER blocks going
  // live — the RTMP stream still starts. Facebook privacy is NOT
  // applied in v1.0.1 (RTMP cannot set it — §4.3).
  let youtube = { applied: false, reason: 'tokens_not_configured' };
  try {
    youtube = await applyYouTubePrivacy({
      privacy,
      youtubeRtmpsUrl: YOUTUBE_RTMPS_URL
    });
  } catch {
    youtube = { applied: false, reason: 'api_error' };
  }

  const outcome = privacyOutcome(privacy, youtube);
  const privacyDetails = {
    youtube: { applied: youtube.applied, reason: youtube.reason },
    facebook: { applied: false, reason: 'not_supported_via_rtmp' }
  };

  try {
    spawnBroadcastChild('playlist', ffmpegArgs);
    startedAt = new Date().toISOString();

    res.json({
      success: true,
      message: 'Broadcast process started.',
      status: broadcastStatus,
      privacyApplied: outcome.applied,
      privacyMessage: outcome.message,
      privacyDetails,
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
    currentChildKind = null;
    lastError = scrubSecrets(error.message);
    setBroadcastStatus('error');

    res.status(500).json({
      success: false,
      message: 'Unable to start FFmpeg',
      error: scrubSecrets(error.message)
    });
  }
});

// ---------------------------------------------------------------------------
// Breaking news (§3). Interrupts the running playlist loop: the current
// playlist child is stopped, the breaking clips play, then the playlist
// loop RESUMES automatically from the top (position NOT preserved).
// Breaking works ONLY while a broadcast is running.
// ---------------------------------------------------------------------------
app.post('/api/breaking/start', (req, res) => {
  if (!broadcastProcess || broadcastStatus === 'stopping') {
    return res.status(409).json({
      success: false,
      message: 'No active broadcast — start the broadcast first'
    });
  }

  if (breaking.active) {
    return res.status(409).json({
      success: false,
      message: 'Breaking news is already playing'
    });
  }

  const body = req.body && typeof req.body === 'object' ? req.body : {};
  const ids = body.mediaIds;

  if (
    !Array.isArray(ids) ||
    ids.some(id => typeof id !== 'string')
  ) {
    return res.status(400).json({
      success: false,
      message: 'mediaIds must be an array of strings'
    });
  }

  // Duplicates removed, order kept (same rule as PUT /api/playlist).
  const uniqueIds = [...new Set(ids)];

  if (uniqueIds.length < 1 || uniqueIds.length > 10) {
    return res.status(400).json({
      success: false,
      message: 'mediaIds must contain 1–10 media IDs'
    });
  }

  if (uniqueIds.some(id => !mediaLibrary.find(item => item.id === id))) {
    return res.status(400).json({
      success: false,
      message: 'One or more media IDs do not exist'
    });
  }

  let introMediaId = null;
  if (body.introMediaId !== undefined && body.introMediaId !== null) {
    if (typeof body.introMediaId !== 'string') {
      return res.status(400).json({
        success: false,
        message: 'introMediaId must be a string or null'
      });
    }
    if (!mediaLibrary.find(item => item.id === body.introMediaId)) {
      return res.status(400).json({
        success: false,
        message: 'introMediaId does not exist'
      });
    }
    introMediaId = body.introMediaId;
  }

  let repeat = 1;
  if (body.repeat !== undefined) {
    if (
      typeof body.repeat !== 'number' ||
      !Number.isInteger(body.repeat) ||
      body.repeat < 1 ||
      body.repeat > 10
    ) {
      return res.status(400).json({
        success: false,
        message: 'repeat must be an integer 1–10'
      });
    }
    repeat = body.repeat;
  }

  let items;
  let ffmpegArgs;

  try {
    items = createBreakingPlaylist(uniqueIds, introMediaId, repeat);
    ({ args: ffmpegArgs } = buildFfmpegArgs({
      listFile: FFMPEG_BREAKING_LIST,
      loop: false,
      firstVideo: firstVideoPath(items)
    }));
  } catch (error) {
    return res.status(400).json({
      success: false,
      message: scrubSecrets(error.message)
    });
  }

  // Stop the playlist child, then spawn the breaking child. The old
  // child's close handler is neutralised by clearing broadcastProcess
  // first (its handlers check identity), so its exit cannot touch
  // the new child's timers or status.
  const oldChild = broadcastProcess;
  broadcastProcess = null;
  currentChildKind = null;
  clearConnectTimer();
  clearStallTimer();
  killBroadcastChild(oldChild);

  breaking = {
    active: true,
    mediaIds: uniqueIds,
    introMediaId,
    repeat,
    currentRepeat: 1,
    startedAt: new Date().toISOString()
  };

  try {
    spawnBroadcastChild('breaking', ffmpegArgs);
  } catch (error) {
    // The playlist child is already gone — try to bring it back so
    // the broadcast is not left dead by a failed breaking start.
    resetBreaking();
    try {
      resumePlaylistLoop();
    } catch {
      lastError = scrubSecrets(error.message);
      setBroadcastStatus('error');
    }
    return res.status(500).json({
      success: false,
      message: 'Unable to start breaking news',
      error: scrubSecrets(error.message)
    });
  }

  res.json({
    success: true,
    message: 'Breaking news started.',
    breaking: publicBreaking()
  });
});

// Stop the breaking clips (if any) and resume the playlist loop.
// Idempotent: 200 with idle status when nothing is breaking, and
// also when no broadcast is running at all.
app.post('/api/breaking/stop', (req, res) => {
  if (!breaking.active) {
    return res.json({
      success: true,
      message: 'No active breaking news',
      breaking: { status: 'idle' }
    });
  }

  const child = broadcastProcess;
  resetBreaking();
  broadcastProcess = null;
  currentChildKind = null;
  clearConnectTimer();
  clearStallTimer();
  if (child) killBroadcastChild(child);

  try {
    resumePlaylistLoop();
  } catch (error) {
    lastError = scrubSecrets(error.message);
    setBroadcastStatus('error');
    return res.status(500).json({
      success: false,
      message: 'Unable to resume playlist',
      error: scrubSecrets(error.message)
    });
  }

  res.json({
    success: true,
    message: 'Breaking news stopped, playlist resumed.',
    breaking: { status: 'idle' }
  });
});

app.get('/api/breaking/status', (req, res) => {
  res.json({
    success: true,
    breaking: {
      active: breaking.active,
      ...publicBreaking()
    }
  });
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
    breakingActive: breaking.active,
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

// Exported for the test suite (scrubSecrets is asserted directly by
// test/privacy.test.js). Harmless when run as `node server.js`.
module.exports = { app, scrubSecrets };
