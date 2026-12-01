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
const { sendAlert, alertsConfigured } = require('./alerts');
const { checkClockSkew } = require('./clock');
const { createR2Sync, verifyFile: r2VerifyFile } = require('./r2_sync');
const { createHeartbeatClient } = require('./heartbeat');

dotenv.config();

const app = express();

// Behind nginx (see DEPLOY.md) — trust the first proxy ONLY when the
// operator explicitly says so (TRUST_PROXY=true). Otherwise a direct
// client could spoof X-Forwarded-For and rotate its apparent IP,
// defeating both rate limiters (audit 1.15).
app.set('trust proxy', process.env.TRUST_PROXY === 'true' ? 1 : false);

app.use(helmet());
app.use(express.json({ limit: '1mb' }));

const PORT = Number(process.env.PORT || 3000);
// Bind localhost by default (audit 1.15); override with HOST only
// when the operator deliberately exposes the API another way.
const HOST = process.env.HOST || '127.0.0.1';
// Two tokens, clean break (v1.0.2 contract §8): API_TOKEN_OPERATOR
// (full control) and API_TOKEN_READONLY (GET-only). The old single
// API_TOKEN is IGNORED — it grants nothing. The server refuses to
// start without both tokens set (fail fast).
const API_TOKEN_OPERATOR = process.env.API_TOKEN_OPERATOR;
const API_TOKEN_READONLY = process.env.API_TOKEN_READONLY;
const FACEBOOK_RTMPS_URL = process.env.FACEBOOK_RTMPS_URL;
const YOUTUBE_RTMPS_URL = process.env.YOUTUBE_RTMPS_URL;
const FFMPEG_PATH = process.env.FFMPEG_PATH || 'ffmpeg';
const FFPROBE_PATH = process.env.FFPROBE_PATH || 'ffprobe';
// ffmpeg used for the one-frame preview capture (defaults to the
// same binary as the broadcast; tests point it at the real ffmpeg
// while the broadcast runs against the stub).
const PREVIEW_FFMPEG_PATH = process.env.PREVIEW_FFMPEG_PATH || FFMPEG_PATH;
// Privacy tokens (§4.5). All optional; the YouTube three enable
// privacy control, the Facebook two are stored, not used, in v1.0.1.
const YOUTUBE_OAUTH_CLIENT_ID = process.env.YOUTUBE_OAUTH_CLIENT_ID;
const YOUTUBE_OAUTH_CLIENT_SECRET = process.env.YOUTUBE_OAUTH_CLIENT_SECRET;
const YOUTUBE_OAUTH_REFRESH_TOKEN = process.env.YOUTUBE_OAUTH_REFRESH_TOKEN;
const FACEBOOK_PAGE_ID = process.env.FACEBOOK_PAGE_ID;
const FACEBOOK_PAGE_ACCESS_TOKEN = process.env.FACEBOOK_PAGE_ACCESS_TOKEN;
// Media quota (§6): MEDIA_QUOTA_MB, default 150000 (≈150 GB, leaving
// headroom on the 200 GB disk). Single-upload cap, default 2 GB.
const MEDIA_QUOTA_MB = Number(process.env.MEDIA_QUOTA_MB || 150000);
const MEDIA_QUOTA_BYTES = Math.floor(MEDIA_QUOTA_MB * 1024 * 1024);
const MEDIA_MAX_UPLOAD_BYTES = Number(
  process.env.MEDIA_MAX_UPLOAD_BYTES || 2 * 1024 * 1024 * 1024
);
const DISK_FREE_MIN_BYTES = Number(process.env.DISK_FREE_MIN_MB || 5120) * 1024 * 1024;
// Per-destination health (§2): a destination is declared dead after
// this many failed FIFO recoveries (default 6 ≈ 30 s at the 5 s
// recovery wait), and a dead destination is retried this often.
const DEST_MAX_FAILURES = Number(process.env.DEST_MAX_FAILURES || 6);
const DEST_RECOVERY_QUIET_MS = Number(
  process.env.DEST_RECOVERY_QUIET_MS || 30000
);
const DEST_REATTACH_MS = Number(
  process.env.DEST_REATTACH_MS || 5 * 60 * 1000
);
// Auto-resume (§5): bounded retries with backoff after a crash.
const AUTO_RESUME_MAX_ATTEMPTS = Number(
  process.env.AUTO_RESUME_MAX_ATTEMPTS || 5
);
const AUTO_RESUME_BACKOFF_MS = Number(
  process.env.AUTO_RESUME_BACKOFF_MS || 5000
);
// v1.0.3: engine version (from package.json) for heartbeat/status.
const ENGINE_VERSION = require('./package.json').version;
// v1.0.3: R2 sync interval (default 5 min) + retention default.
const R2_SYNC_INTERVAL_MS = Number(
  process.env.R2_SYNC_INTERVAL_MS || 5 * 60 * 1000
);
const RETENTION_DAYS = process.env.RETENTION_DAYS
  ? Number(process.env.RETENTION_DAYS)
  : null;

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
const BROADCAST_STATE_FILE = path.join(DATA_DIR, 'broadcast-state.json');
const FFMPEG_LIST = path.join(DATA_DIR, 'ffmpeg-playlist.txt');
const FFMPEG_BREAKING_LIST = path.join(DATA_DIR, 'ffmpeg-breaking.txt');

fs.mkdirSync(VIDEO_DIR, { recursive: true });

// Graphics text files (ticker / breaking / reporter / location) with
// defaults — created at startup so the API and FFmpeg always have them.
ensureGraphicsFiles();

if (
  !API_TOKEN_OPERATOR || API_TOKEN_OPERATOR.length < 32 ||
  !API_TOKEN_READONLY || API_TOKEN_READONLY.length < 32
) {
  throw new Error(
    'Set API_TOKEN_OPERATOR and API_TOKEN_READONLY (each at least ' +
    '32 characters) in .env — the old single API_TOKEN is ignored'
  );
}

// ---------------------------------------------------------------------------
// Secret scrubbing — both API tokens and both publishing URLs must never appear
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
  for (const value of [API_TOKEN_OPERATOR, API_TOKEN_READONLY]) {
    if (value) out = out.split(value).join('[REDACTED]');
  }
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

// Read JSON, loudly. A corrupt media.json / playlist.json is NEVER
// silently reset to empty (audit 1.39): the failure is logged, the
// previous good copy is recovered from `<file>.bak` when it parses,
// and the corrupt bytes are kept as `<file>.bak` when no good backup
// exists — so a half-written file can never silently wipe the library.
function readJson(file, fallback) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (error) {
    if (error && error.code !== 'ENOENT') {
      console.error(
        `[startup] WARNING: could not read ${file}: ${error.message} — ` +
        'keeping a .bak copy; attempting recovery from the last good copy'
      );
      try {
        const recovered = JSON.parse(
          fs.readFileSync(`${file}.bak`, 'utf8')
        );
        console.error(`[startup] Recovered ${file} from ${file}.bak`);
        return recovered;
      } catch {}
      try {
        fs.copyFileSync(file, `${file}.bak`);
        console.error(`[startup] Corrupt ${file} preserved as ${file}.bak`);
      } catch {}
    }
    return fallback;
  }
}

function writeJson(file, data) {
  const tempFile = `${file}.tmp`;

  // Keep the previous good copy as .bak before replacing, so a
  // corrupt write can be recovered on the next start (see readJson).
  try {
    if (fs.existsSync(file)) fs.copyFileSync(file, `${file}.bak`);
  } catch {}

  fs.writeFileSync(
    tempFile,
    JSON.stringify(data, null, 2),
    'utf8'
  );

  fs.renameSync(tempFile, file);
}

let mediaLibrary = readJson(MEDIA_FILE, []);
let playlist = readJson(PLAYLIST_FILE, []);

// ---------------------------------------------------------------------------
// Persistent broadcast state (§5) + exact-position tracking (§7).
// data/broadcast-state.json: { wasLive, playlist, currentItemId,
// offsetSec, startedAt, privacy, updatedAt }. `wasLive` is set true
// on start and false ONLY by an explicit API stop — a crash, a
// SIGKILL or a reboot leaves it true, so the next process start
// auto-resumes the broadcast. The playlist is stored as media IDs.
// `privacy` is stored too (extra field, not in the contract shape)
// so an auto-resume keeps the privacy the operator chose.
// ---------------------------------------------------------------------------
let broadcastState = readJson(BROADCAST_STATE_FILE, {
  wasLive: false,
  playlist: [],
  currentItemId: null,
  offsetSec: 0,
  startedAt: null,
  privacy: 'public',
  updatedAt: null
});

// v1.0.3 — persisted breaking state (§2.1). Shape:
// { active, headline, mediaIds, introMediaId, repeat, startedAt,
//   resumePosition: { mediaId, offsetSec } }
function defaultBreakingState() {
  return {
    active: false,
    headline: null,
    mediaIds: [],
    introMediaId: null,
    repeat: 1,
    startedAt: null,
    resumePosition: { mediaId: null, offsetSec: 0 }
  };
}
if (!broadcastState.breaking || typeof broadcastState.breaking !== 'object') {
  broadcastState.breaking = defaultBreakingState();
}

// v1.0.3 — clock-skew guard (§2.2). Check runs once at startup
// (async); while 'pending' a broadcast start is refused with 503
// {error:'clock_check_pending'} so a broadcast can never start
// before the clock is proven good. 'blocked' = proven skew > 2 s.
let clockCheck = { status: 'pending', result: null };
const clockCheckPromise = checkClockSkew()
  .then((result) => {
    clockCheck = { status: 'done', result };
    if (result.blocked) {
      console.error(
        `[clock] REFUSING to broadcast: system clock skew ` +
        `${result.skewSec}s vs ${result.source} (limit 2s) — fix NTP/system time`
      );
    } else if (!result.ok) {
      console.error(`[clock] time source unreachable (${result.error}) — skew unknown, starting anyway`);
    } else {
      console.log(`[clock] skew ${result.skewSec}s vs ${result.source} — OK`);
    }
    return result;
  })
  .catch((error) => {
    clockCheck = { status: 'done', result: { ok: false, skewSec: null, blocked: false, error: error.message } };
    console.error(`[clock] check failed (${error.message}) — skew unknown, starting anyway`);
    return clockCheck.result;
  });
function clockSkewBlocked() {
  return clockCheck.status === 'done' && clockCheck.result && clockCheck.result.blocked;
}

// v1.0.3 — R2 sync client (optional; local-only when unconfigured).
const r2Sync = createR2Sync();
let lastR2Sync = { at: null, downloaded: [], skipped: [], failed: [], error: null };

// v1.0.3 — conductor heartbeat client (disabled when CONDUCTOR_URL
// or CONDUCTOR_REGISTER_SECRET is unset). Created here; started
// after listen. getStatus is a live closure over the broadcast state.
let heartbeatClient = null;

function saveBroadcastState(patch) {
  broadcastState = {
    ...broadcastState,
    ...patch,
    updatedAt: new Date().toISOString()
  };
  try {
    writeJson(BROADCAST_STATE_FILE, broadcastState);
  } catch (error) {
    console.error(
      `[broadcast-state] could not persist state: ${error.message}`
    );
  }
}

// Playlist position tracking (§7). The playlist loop is a virtual
// timeline: position = baseOffset + wall-clock time since the current
// playlist child spawned, modulo the playlist total duration.
// During breaking the timeline is FROZEN (epoch null) at the
// interruption point, so a stop/finish resumes at the exact item +
// offset. Durations come from the ffprobe fields stored at upload
// (§9); if any item lacks a duration the position is unknown and
// the resume falls back to the top.
let positionBaseSec = 0;
let positionEpochMs = null;
// Last interruption point, for GET /api/breaking/status
// `resumePosition: { mediaId, offsetSec } | null`.
let interruptedPosition = null;
let lastResumePosition = null;
// v1.0.3: restore the frozen interruption point from disk so the
// breaking status is honest even before any new breaking run.
if (broadcastState.breaking && broadcastState.breaking.resumePosition &&
    broadcastState.breaking.resumePosition.mediaId) {
  lastResumePosition = {
    mediaId: broadcastState.breaking.resumePosition.mediaId,
    offsetSec: broadcastState.breaking.resumePosition.offsetSec || 0
  };
  interruptedPosition = lastResumePosition;
}
// Stale breaking: active in the file but the broadcast was
// explicitly stopped (wasLive false) — it must NOT resume.
if (broadcastState.breaking && broadcastState.breaking.active && !broadcastState.wasLive) {
  broadcastState.breaking = defaultBreakingState();
  try { writeJson(BROADCAST_STATE_FILE, broadcastState); } catch {}
}

function playlistTotalSec() {
  if (!playlist.length) return null;
  let total = 0;
  for (const item of playlist) {
    if (typeof item.durationSec !== 'number' || item.durationSec <= 0) {
      return null;
    }
    total += item.durationSec;
  }
  return total;
}

function positionSeconds() {
  const total = playlistTotalSec();
  if (total == null || total <= 0) return null;
  const elapsed = positionBaseSec +
    (positionEpochMs ? (Date.now() - positionEpochMs) / 1000 : 0);
  return elapsed % total;
}

// { mediaId, offsetSec, positionSec } | null.
function currentPosition() {
  const total = playlistTotalSec();
  const seconds = positionSeconds();
  if (seconds == null) return null;
  let acc = 0;
  for (const item of playlist) {
    if (seconds < acc + item.durationSec) {
      return {
        mediaId: item.id,
        offsetSec: Math.max(0, seconds - acc),
        positionSec: seconds
      };
    }
    acc += item.durationSec;
  }
  return {
    mediaId: playlist[0].id,
    offsetSec: 0,
    positionSec: 0
  };
}

function persistBroadcastPosition() {
  if (!broadcastProcess) return;
  const pos = currentPosition();
  if (!pos) return;
  saveBroadcastState({
    wasLive: true,
    playlist: playlist.map((item) => item.id),
    currentItemId: pos.mediaId,
    offsetSec: Math.round(pos.offsetSec * 100) / 100,
    startedAt
  });
}

// ---------------------------------------------------------------------------
// Per-destination health (§2). Each tee slave is tracked separately:
// { id, state, bytesSent, lastFrameAt, lastError }.
// state: 'unknown' (not yet proven) | 'live' (bytes flowing) |
// 'recovering' (FIFO errors, FFmpeg is retrying) | 'dead' (gave up
// after DEST_MAX_FAILURES failed recoveries — detached, alerted).
// bytesSent is the encoder's total muxed bytes while this destination
// was live (the tee sends the same bytes to each slave; there is no
// per-socket counter in FFmpeg's progress output). It is cumulative
// across detach/respawn via sizeBase.
// ---------------------------------------------------------------------------
const DEST_IDS = ['facebook', 'youtube'];
let destinations = {};

function resetDestinations() {
  destinations = {};
  for (const id of DEST_IDS) {
    destinations[id] = {
      id,
      state: 'unknown',
      bytesSent: 0,
      sizeBase: 0,
      lastFrameAt: null,
      lastError: null,
      failures: 0,
      lastFifoErrorAt: null
    };
  }
}

resetDestinations();

function publicDestinations() {
  return DEST_IDS.map((id) => {
    const d = destinations[id];
    return {
      id: d.id,
      state: d.state,
      bytesSent: d.bytesSent,
      lastFrameAt: d.lastFrameAt,
      lastError: d.lastError,
      // Extra, for operators that still check configuration.
      configured: Boolean(
        id === 'facebook' ? FACEBOOK_RTMPS_URL : YOUTUBE_RTMPS_URL
      )
    };
  });
}

function allDestinationsLive() {
  return DEST_IDS.every((id) => destinations[id].state === 'live');
}

function anyDestinationReceiving() {
  return DEST_IDS.some((id) => destinations[id].state === 'live');
}

function recordDestinationFailure(id, reason) {
  const d = destinations[id];
  if (!d || d.state === 'dead') return;
  d.lastFifoErrorAt = Date.now();
  d.failures += 1;
  d.lastError = reason;
  if (d.state !== 'recovering') d.state = 'recovering';
  if (d.failures >= DEST_MAX_FAILURES) markDestinationDead(id);
}

function markDestinationDead(id) {
  const d = destinations[id];
  d.state = 'dead';
  d.lastError = d.lastError || 'Destination failed';
  console.error(
    `[destinations] ${id} marked dead after ${d.failures} failed ` +
    `recoveries: ${d.lastError}`
  );
  sendAlert(
    'destination_dead',
    `Broadcast destination dead: ${id}`,
    `The ${id} destination failed ${d.failures} times and was ` +
    `detached so the other destination keeps full frame rate. ` +
    `Last error: ${d.lastError}`,
    'critical'
  );
  // Detach: respawn the encode WITHOUT the dead slave, so its blocked
  // FIFO stops throttling the healthy destination (audit 1.16). Only
  // for the playlist child — a breaking run is finite and short.
  if (currentChildKind === 'playlist' && broadcastStatus !== 'stopping') {
    const othersLive = DEST_IDS.some(
      (x) =>
        x !== id &&
        (destinations[x].state === 'live' ||
         destinations[x].state === 'unknown')
    );
    if (othersLive) respawnPlaylistChild([id]);
  }
}

// Re-attach timer: a dead destination is retried on this interval by
// respawning the encode with ALL destinations again. It gets a fresh
// recovery budget; if it fails again it is detached again. Runs as
// one global interval and no-ops whenever no playlist child is live.
setInterval(() => {
  try {
    if (!broadcastProcess || currentChildKind !== 'playlist') return;
    if (broadcastStatus === 'stopping') return;
    const dead = DEST_IDS.filter(
      (id) => destinations[id].state === 'dead'
    );
    if (!dead.length) return;
    for (const id of dead) {
      destinations[id].state = 'recovering';
      destinations[id].failures = 0;
      destinations[id].lastError = null;
    }
    console.log(
      `[destinations] re-attaching dead destination(s): ${dead.join(', ')}`
    );
    respawnPlaylistChild([]);
  } catch (error) {
    console.error(`[destinations] re-attach failed: ${error.message}`);
  }
}, DEST_REATTACH_MS).unref();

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
// Double-start race guard (§10a): set BEFORE the privacy await in
// the start handler, cleared when the spawn succeeds or fails. While
// it is set, a second start gets 409 and a stop gets 409
// {error:'starting'} instead of "no active broadcast".
let broadcastStarting = false;
// Live preview cache (§3): one frame, cached 5 s.
let previewCache = null;

// Breaking-news state (§3). While breaking is active the breaking
// FFmpeg child is the current child (broadcastProcess); when it
// finishes normally (exit 0) the playlist loop resumes from the top
// — the exact resume position inside the playlist is NOT preserved.
// `status` values: 'idle' | 'playing' only.
let breaking = {
  active: false,
  headline: null,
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
let lastTotalSizeBytes = 0;
let stallTimer = null;

function setBroadcastStatus(status) {
  broadcastStatus = status;
  // BUG FIX: startedAt must not survive a broadcast that is no longer
  // running — clear it whenever the state is offline or error.
  if (status === 'offline' || status === 'error') {
    startedAt = null;
  }
  // A clean stop clears the per-destination picture (nothing is
  // receiving any more); an 'error' keeps it, so the operator can
  // still see which destination died.
  if (status === 'offline') {
    resetDestinations();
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
  const failed = DEST_IDS
    .filter((id) => destinations[id].lastError)
    .map((id) => `${id} (${destinations[id].lastError})`);
  if (failed.length) {
    reason += `; destinations failed: ${failed.join(', ')}`;
  }
  reason += ' (destinations unreachable or stream keys rejected)';
  lastError = scrubSecrets(reason);
  sendAlert(
    'stall',
    'Broadcast stalled',
    lastError,
    'critical'
  );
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
    headline: null,
    mediaIds: [],
    introMediaId: null,
    repeat: 1,
    currentRepeat: 0,
    startedAt: null
  };
  // v1.0.3: every breaking transition is persisted (§2.1).
  try {
    saveBroadcastState({ breaking: persistedBreakingState() });
  } catch {}
}

// Persisted shape of the current breaking run (in-memory breaking
// + the frozen interruption point). headline comes from the
// breaking graphics text at start time.
function persistedBreakingState() {
  const resume = lastResumePosition || interruptedPosition;
  return {
    active: breaking.active,
    headline: breaking.headline || null,
    mediaIds: [...breaking.mediaIds],
    introMediaId: breaking.introMediaId,
    repeat: breaking.repeat,
    startedAt: breaking.startedAt,
    resumePosition: resume
      ? { mediaId: resume.mediaId || null, offsetSec: resume.offsetSec || 0 }
      : { mediaId: null, offsetSec: 0 }
  };
}

function publicBreaking() {
  return {
    status: breaking.active ? 'playing' : 'idle',
    headline: breaking.headline || null,
    mediaIds: [...breaking.mediaIds],
    introMediaId: breaking.introMediaId,
    repeat: breaking.repeat,
    currentRepeat: breakingCurrentRepeat(),
    startedAt: breaking.startedAt,
    resumePosition: lastResumePosition
  };
}

// currentRepeat (audit 1.64): computed from the actual repeat
// position — walk intro + clips using the ffprobe durations stored
// at upload. Falls back to 1 while active when durations are
// unknown, and 0 when idle.
function breakingCurrentRepeat() {
  if (!breaking.active) return 0;
  const intro = breaking.introMediaId
    ? mediaLibrary.find((item) => item.id === breaking.introMediaId)
    : null;
  const clips = breaking.mediaIds
    .map((id) => mediaLibrary.find((item) => item.id === id))
    .filter(Boolean);
  if (
    clips.length !== breaking.mediaIds.length ||
    clips.some((c) => typeof c.durationSec !== 'number') ||
    (intro && typeof intro.durationSec !== 'number')
  ) {
    return 1;
  }
  const elapsed =
    (Date.now() - new Date(breaking.startedAt).getTime()) / 1000;
  const introSec = intro ? intro.durationSec : 0;
  const roundSec = clips.reduce((sum, c) => sum + c.durationSec, 0);
  if (roundSec <= 0) return 1;
  const intoRounds = Math.max(0, elapsed - introSec);
  return Math.min(breaking.repeat, Math.floor(intoRounds / roundSec) + 1);
}

// Where the breaking run itself is playing right now (for the live
// preview while breaking is active). Null when durations are unknown.
function breakingPlaybackPosition() {
  if (!breaking.active) return null;
  const intro = breaking.introMediaId
    ? mediaLibrary.find((item) => item.id === breaking.introMediaId)
    : null;
  const clips = breaking.mediaIds
    .map((id) => mediaLibrary.find((item) => item.id === id))
    .filter(Boolean);
  if (
    clips.length !== breaking.mediaIds.length ||
    clips.some((c) => typeof c.durationSec !== 'number') ||
    (intro && typeof intro.durationSec !== 'number')
  ) {
    return breaking.mediaIds.length
      ? { mediaId: breaking.mediaIds[0], offsetSec: 0 }
      : null;
  }
  const elapsed =
    (Date.now() - new Date(breaking.startedAt).getTime()) / 1000;
  const seq = [];
  if (intro) seq.push(intro);
  for (let round = 0; round < breaking.repeat; round++) {
    for (const clip of clips) seq.push(clip);
  }
  let acc = 0;
  for (const item of seq) {
    if (elapsed < acc + item.durationSec) {
      return { mediaId: item.id, offsetSec: Math.max(0, elapsed - acc) };
    }
    acc += item.durationSec;
  }
  const last = seq[seq.length - 1];
  return last ? { mediaId: last.id, offsetSec: 0 } : null;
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
// seekSec: input seek into the concat timeline (exact-position resume,
// §7). excludeTargets: destination ids to leave out of the tee
// (dead-slave detach, §2).
function buildFfmpegArgs({ listFile, loop, firstVideo, seekSec = 0, excludeTargets = [] }) {
  const allTargets = getStreamTargets();
  const targets = allTargets.filter(
    (target) => !excludeTargets.includes(target.name)
  );
  if (!targets.length) {
    throw new Error('No streaming destinations remain configured.');
  }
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

  // Input seek (before -i): seeks the concat timeline, so a resume
  // skips already-played items and lands inside the current clip.
  if (seekSec > 0) {
    args.push('-ss', String(Math.round(seekSec * 100) / 100));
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

    // Audio normalisation (§9): 48 kHz stereo AAC. -af is used
    // instead of an audio branch in the complex graph because the
    // graph fails when the first clip has no audio stream, while
    // -af coexists with -filter_complex and is a no-op without audio
    // (verified against real ffmpeg).
    '-af', 'aresample=48000,aformat=channel_layouts=stereo',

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
  lastTotalSizeBytes = 0;

  const child = spawn(FFMPEG_PATH, args, {
    stdio: ['ignore', 'ignore', 'pipe']
  });

  broadcastProcess = child;
  currentChildKind = kind;
  setBroadcastStatus('starting');
  // The playlist timeline runs while this child runs; a breaking
  // child freezes it (see the breaking start handler).
  if (kind === 'playlist') positionEpochMs = Date.now();

  // Parse FFmpeg stderr line by line. Progress lines ("frame= ...")
  // prove frames are flowing into the tee muxer — that is the ONLY
  // signal that moves status to 'live'. They are not errors and are
  // not stored. A spawned process alone is 'sending', never 'live'.
  // Per-destination delivery is tracked separately (§2) from the
  // tee FIFO lines; a frame line alone proves nothing about either
  // platform. All other lines are scrubbed of secrets first.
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
    // Cap the buffer (audit 1.72): one giant \n-less error line
    // must not grow memory without bound.
    if (stderrBuffer.length > 65536) {
      stderrBuffer = stderrBuffer.slice(-65536);
    }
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
          const sizeMatch = line.match(/size=\s*(\d+)kB/);
          if (sizeMatch) {
            lastTotalSizeBytes = Number(sizeMatch[1]) * 1024;
          }
          // Frames advancing with no FIFO error for a destination
          // means that destination is receiving: mark it live and
          // credit it the muxed bytes (see the §2 note on bytesSent).
          // A 'recovering' destination is only promoted after the
          // quiet period (see broadcastTick) — one frame line does
          // not prove its FIFO reopened.
          for (const id of DEST_IDS) {
            const d = destinations[id];
            if (d.state === 'unknown' || d.state === 'live') {
              d.state = 'live';
              d.bytesSent = d.sizeBase + lastTotalSizeBytes;
              d.lastFrameAt = new Date().toISOString();
            }
          }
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
            recordDestinationFailure(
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
      sendAlert(
        'broadcast_error',
        'Broadcast failed to connect',
        lastError,
        'critical'
      );
      killBroadcastChild(child);
    }
  }, 60000);
  // Stall watchdog + position persistence + destination quiet
  // recovery: frames must keep ADVANCING, not just be printed.
  clearStallTimer();
  stallTimer = setInterval(broadcastTick, 5000);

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
    sendAlert(
      'broadcast_error',
      'Broadcast process failed',
      lastError,
      'critical'
    );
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
        // the playlist loop automatically, at the exact interrupted
        // position (§7), not from the top.
        resetBreaking();
        try {
          resumePlaylistLoop();
        } catch (error) {
          lastError = scrubSecrets(error.message);
          setBroadcastStatus('error');
          sendAlert(
            'broadcast_error',
            'Playlist resume failed after breaking news',
            lastError,
            'critical'
          );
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
      sendAlert(
        'broadcast_error',
        'Breaking news failed',
        lastError,
        'critical'
      );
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
    sendAlert(
      'broadcast_error',
      'Broadcast failed',
      lastError,
      'critical'
    );
  });

  return child;
}

// 5 s tick while a broadcast child runs: stall check, exact-position
// persistence (§7), and quiet-recovery promotion for destinations.
function broadcastTick() {
  checkFrameStall();
  if (!broadcastProcess) return;
  // A 'recovering' destination with no FIFO error for a while, while
  // frames are still advancing, has recovered: its FIFO reopened
  // (FFmpeg's attempt_recovery retries silently — success is not
  // logged, so quiet + advancing frames is the recovery signal).
  if (
    lastFrameAdvanceAt &&
    Date.now() - lastFrameAdvanceAt < 10000
  ) {
    for (const id of DEST_IDS) {
      const d = destinations[id];
      if (
        d.state === 'recovering' &&
        d.lastFifoErrorAt &&
        Date.now() - d.lastFifoErrorAt > DEST_RECOVERY_QUIET_MS
      ) {
        d.state = 'live';
        d.failures = 0;
        d.lastError = null;
        d.bytesSent = d.sizeBase + lastTotalSizeBytes;
        d.lastFrameAt = new Date().toISOString();
      }
    }
  }
  // Persist the exact position (only while the playlist itself is
  // playing — during breaking the timeline is frozen).
  if (currentChildKind === 'playlist') persistBroadcastPosition();
}

// Restart the playlist loop at the exact interrupted position
// (used after a breaking run finishes normally and after a manual
// breaking stop). `resumePosition` is { mediaId, offsetSec } (or
// null = from the top). startedAt is the ORIGINAL broadcast start
// time and is NOT reset here.
function resumePlaylistLoop(resumePosition) {
  const pos = resumePosition || interruptedPosition || null;
  const seekSec = seekSecondsForPosition(pos);
  createFFmpegPlaylist();
  const { args } = buildFfmpegArgs({
    listFile: FFMPEG_LIST,
    loop: true,
    firstVideo: firstVideoPath(playlist),
    seekSec
  });
  // The timeline restarts at the seek point.
  positionBaseSec = seekSec;
  spawnBroadcastChild('playlist', args);
}

// Detach a dead destination (§2): kill the current playlist child
// and respawn the encode WITHOUT the excluded destination(s), at the
// exact current position, so the healthy destination keeps full
// frame rate. Live destinations keep their cumulative bytesSent.
function respawnPlaylistChild(excludeTargets) {
  if (!broadcastProcess || currentChildKind !== 'playlist') return;
  if (broadcastStatus === 'stopping') return;
  const pos = currentPosition();
  const seekSec = pos ? pos.positionSec : 0;
  const oldChild = broadcastProcess;
  broadcastProcess = null;
  currentChildKind = null;
  clearConnectTimer();
  clearStallTimer();
  killBroadcastChild(oldChild);
  for (const id of DEST_IDS) {
    const d = destinations[id];
    if (d.state === 'live') d.sizeBase = d.bytesSent;
  }
  try {
    createFFmpegPlaylist();
    const { args } = buildFfmpegArgs({
      listFile: FFMPEG_LIST,
      loop: true,
      firstVideo: firstVideoPath(playlist),
      seekSec,
      excludeTargets
    });
    positionBaseSec = seekSec;
    spawnBroadcastChild('playlist', args);
  } catch (error) {
    lastError = scrubSecrets(error.message);
    setBroadcastStatus('error');
    sendAlert(
      'broadcast_error',
      'Broadcast failed while detaching a dead destination',
      lastError,
      'critical'
    );
  }
}

// ---------------------------------------------------------------------------
// Rate limits. The general limiter runs before auth so token brute-forcing
// is throttled too. /health is public (monitoring) but rate-limited
// (audit 1.70) so it cannot be used as a free uptime oracle at any rate.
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

const healthLimiter = rateLimit({
  windowMs: Number(process.env.RATE_LIMIT_HEALTH_WINDOW_MS || 60 * 1000),
  limit: Number(process.env.RATE_LIMIT_HEALTH_MAX || 120),
  standardHeaders: 'draft-7',
  legacyHeaders: false,
  message: {
    success: false,
    message: 'Too many requests, please try again later'
  }
});

function tokenMatches(supplied, expected) {
  const a = Buffer.from(expected);
  const b = Buffer.from(supplied);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

// Two-token auth (§8): the operator token has full control, the
// read-only token is GET-only. The old single API_TOKEN is ignored.
function authenticate(req, res, next) {
  const header = req.headers.authorization || '';
  const supplied = header.startsWith('Bearer ')
    ? header.slice(7)
    : '';

  if (supplied && tokenMatches(supplied, API_TOKEN_OPERATOR)) {
    req.role = 'operator';
    return next();
  }
  if (supplied && tokenMatches(supplied, API_TOKEN_READONLY)) {
    req.role = 'readonly';
    return next();
  }

  return res.status(401).json({
    success: false,
    message: 'Unauthorized'
  });
}

// Mutating routes: operator token only. A read-only token gets 403,
// never a silent success.
function requireOperator(req, res, next) {
  if (req.role !== 'operator') {
    return res.status(403).json({
      success: false,
      message: 'Read-only token cannot perform this action'
    });
  }
  next();
}

// Public health check. Does not expose secrets. broadcastState is
// honest: 'error' / 'offline' here means the broadcast is NOT fine,
// even though the HTTP service itself is up.
app.get('/health', healthLimiter, (req, res) => {
  let broadcastStateValue = 'offline';
  if (broadcastStatus === 'live') broadcastStateValue = 'live';
  else if (
    broadcastStatus === 'starting' ||
    broadcastStatus === 'sending'
  ) {
    broadcastStateValue = 'sending';
  } else if (broadcastStatus === 'error') {
    broadcastStateValue = 'error';
  }
  const clockInfo = clockCheck.status === 'done' && clockCheck.result
    ? {
        status: clockCheck.result.blocked ? 'blocked' : (clockCheck.result.ok ? 'ok' : 'unknown'),
        skewSec: clockCheck.result.skewSec,
        source: clockCheck.result.source || null,
        error: clockCheck.result.error || null
      }
    : { status: 'pending', skewSec: null, source: null, error: null };
  res.json({
    success: true,
    service: 'Nigraan Cloud Engine',
    status: 'available',
    broadcastState: broadcastStateValue,
    version: ENGINE_VERSION,
    clockSkew: clockInfo,
    r2: {
      configured: r2Sync.configured,
      bucket: r2Sync.config.bucket,
      lastSyncAt: lastR2Sync.at
    },
    conductor: {
      configured: Boolean(heartbeatClient && heartbeatClient.enabled),
      registered: Boolean(heartbeatClient && heartbeatClient.registered),
      serverId: heartbeatClient ? heartbeatClient.serverId : null,
      leader: Boolean(
        heartbeatClient && heartbeatClient.lastResult &&
        heartbeatClient.lastResult.isLeader
      )
    }
  });
});

app.use('/api', generalLimiter);
app.use('/api', authenticate);

// ---------------------------------------------------------------------------
// Storage quota (§6). usedBytes is the sum of the stored library sizes;
// freeBytes is the remaining quota headroom (not disk free — the disk
// check is separate, at upload time).
// ---------------------------------------------------------------------------
function mediaUsedBytes() {
  return mediaLibrary.reduce(
    (sum, item) => sum + (Number(item.size) || 0),
    0
  );
}

function diskFreeBytes() {
  try {
    const stats = fs.statfsSync(VIDEO_DIR);
    return stats.bavail * stats.bsize;
  } catch {
    return null;
  }
}

function storageInfo() {
  const usedBytes = mediaUsedBytes();
  return {
    usedBytes,
    quotaBytes: MEDIA_QUOTA_BYTES,
    freeBytes: Math.max(0, MEDIA_QUOTA_BYTES - usedBytes)
  };
}

function quotaRefusal(res, error, message) {
  sendAlert(
    error === 'disk_full' ? 'disk_full' : 'quota_refusal',
    error === 'disk_full'
      ? 'Disk full — upload refused'
      : 'Media quota reached — upload refused',
    message,
    'critical'
  );
  return res.status(413).json({
    success: false,
    error,
    message
  });
}

// Pre-upload quota guard (runs BEFORE multer writes anything to disk):
// refuse when used >= 90% of quota, when the disk has < 5 GB free, or
// when the single upload (Content-Length) would exceed the quota.
function checkUploadQuota(req, res, next) {
  const usedBytes = mediaUsedBytes();
  if (usedBytes >= 0.9 * MEDIA_QUOTA_BYTES) {
    return quotaRefusal(
      res,
      'quota_exceeded',
      'Media storage is over 90% of quota — delete old videos before uploading.'
    );
  }
  const contentLength = Number(req.headers['content-length'] || 0);
  if (
    contentLength > 0 &&
    usedBytes + contentLength > MEDIA_QUOTA_BYTES
  ) {
    return quotaRefusal(
      res,
      'quota_exceeded',
      'This upload would exceed the media storage quota.'
    );
  }
  const free = diskFreeBytes();
  if (free !== null && free < DISK_FREE_MIN_BYTES) {
    return quotaRefusal(
      res,
      'disk_full',
      `Disk free space is below ${Math.round(DISK_FREE_MIN_BYTES / 1024 / 1024)} MB — delete old videos before uploading.`
    );
  }
  next();
}

// List uploaded videos.
app.get('/api/media', (req, res) => {
  res.json({
    success: true,
    media: mediaLibrary,
    storage: storageInfo()
  });
});

// Delete a video (operator only). Removes the file AND the library
// entry. If the media is in the active playlist, 409
// {error:"in_playlist"} — the app removes it from the playlist first,
// then deletes. No silent mutation.
app.delete('/api/media/:id', requireOperator, (req, res) => {
  const item = mediaLibrary.find((entry) => entry.id === req.params.id);
  if (!item) {
    return res.status(404).json({
      success: false,
      message: 'Media not found'
    });
  }
  if (playlist.some((entry) => entry.id === item.id)) {
    return res.status(409).json({
      success: false,
      error: 'in_playlist',
      message: 'Remove this video from the playlist before deleting it.'
    });
  }
  if (SAFE_FILE_NAME.test(item.fileName || '')) {
    try {
      fs.unlinkSync(path.resolve(VIDEO_DIR, item.fileName));
    } catch {}
  }
  mediaLibrary = mediaLibrary.filter((entry) => entry.id !== item.id);
  writeJson(MEDIA_FILE, mediaLibrary);
  res.json({
    success: true,
    message: 'Media deleted.',
    media: { id: item.id }
  });
});

// ---------------------------------------------------------------------------
// v1.0.3 — R2 status (any token), state export/import (operator-only)
// and retention (operator-only).
// ---------------------------------------------------------------------------
app.get('/api/r2/status', (req, res) => {
  res.json({
    success: true,
    r2: {
      configured: r2Sync.configured,
      bucket: r2Sync.config.bucket,
      endpoint: r2Sync.config.endpoint,
      synced: mediaLibrary.filter((m) => m.r2Synced).length,
      total: mediaLibrary.length,
      lastSync: lastR2Sync
    }
  });
});

// State export (§2.3): one versioned JSON document. Never includes
// secrets (no tokens, no RTMP URLs, no R2 keys).
app.get('/api/state/export', requireOperator, (req, res) => {
  let graphics = {};
  try {
    const g = getGraphicsStatus();
    graphics = {
      ticker: g.ticker,
      breaking: g.breaking,
      reporter: g.reporter,
      location: g.location,
      reporterSettings: g.reporterSettings || null
    };
  } catch {}
  res.json({
    success: true,
    version: 1,
    exportedAt: new Date().toISOString(),
    media: mediaLibrary,
    playlist: playlist,
    broadcastState,
    graphics
  });
});

// State import (§2.3): validates version + shape, restores media
// list + playlist + broadcast state + graphics (atomic-ish writes
// with .bak, same as the existing state writes). Refused with 409
// while a broadcast is live. Never touches secrets. NOTE: media
// FILES are not in the export — the records are restored and the
// files come back via the R2 sync job (or a re-upload); a record
// whose file is missing will fail at broadcast start, honestly.
app.post('/api/state/import', requireOperator, (req, res) => {
  if (broadcastProcess || broadcastStarting || breaking.active) {
    return res.status(409).json({
      success: false,
      message: 'Stop the broadcast before importing state'
    });
  }
  const body = req.body && typeof req.body === 'object' ? req.body : {};
  if (body.version !== 1) {
    return res.status(400).json({
      success: false,
      message: 'version must be 1'
    });
  }
  if (!Array.isArray(body.media) || !Array.isArray(body.playlist) ||
      !body.broadcastState || typeof body.broadcastState !== 'object' ||
      Array.isArray(body.broadcastState) ||
      !body.graphics || typeof body.graphics !== 'object') {
    return res.status(400).json({
      success: false,
      message: 'Invalid state document: media, playlist, broadcastState and graphics are required'
    });
  }
  for (const item of body.media) {
    if (!item || typeof item.id !== 'string' || typeof item.fileName !== 'string') {
      return res.status(400).json({
        success: false,
        message: 'Invalid media entry: each item needs id and fileName'
      });
    }
  }
  for (const item of body.playlist) {
    if (!item || typeof item.id !== 'string') {
      return res.status(400).json({
        success: false,
        message: 'Invalid playlist entry: each item needs id'
      });
    }
  }
  // Graphics first (validated as a whole by updateGraphics — nothing
  // is written on an invalid field), then the state files.
  try {
    const g = body.graphics;
    const patch = {};
    if (typeof g.ticker === 'string') patch.ticker = g.ticker;
    if (typeof g.breaking === 'string') patch.breaking = g.breaking;
    if (typeof g.reporter === 'string') patch.reporter = g.reporter;
    if (typeof g.location === 'string') patch.location = g.location;
    if (g.reporterSettings && typeof g.reporterSettings === 'object') {
      patch.reporter = g.reporterSettings;
    }
    if (Object.keys(patch).length) updateGraphics(patch);
  } catch (error) {
    return res.status(400).json({
      success: false,
      message: error.message
    });
  }
  mediaLibrary = body.media;
  playlist = body.playlist;
  broadcastState = {
    ...body.broadcastState,
    breaking: body.broadcastState.breaking &&
      typeof body.broadcastState.breaking === 'object'
      ? body.broadcastState.breaking
      : defaultBreakingState()
  };
  // The imported breaking run is NOT auto-started by the import
  // itself; the next process start auto-resumes it (same rule as a
  // crash mid-breaking, §2.1). Restore the frozen resume point for
  // status reporting.
  if (broadcastState.breaking.resumePosition &&
      broadcastState.breaking.resumePosition.mediaId) {
    lastResumePosition = {
      mediaId: broadcastState.breaking.resumePosition.mediaId,
      offsetSec: broadcastState.breaking.resumePosition.offsetSec || 0
    };
    interruptedPosition = lastResumePosition;
  }
  writeJson(MEDIA_FILE, mediaLibrary);
  writeJson(PLAYLIST_FILE, playlist);
  writeJson(BROADCAST_STATE_FILE, broadcastState);
  res.json({
    success: true,
    message: 'State imported.',
    media: mediaLibrary.length,
    playlist: playlist.length
  });
});

// Retention (§3.3): operator-triggered sweep deleting media older
// than N days from R2 + local cache. Days come from the body, else
// RETENTION_DAYS env. NEVER deletes a file in the current playlist
// or currently playing (same 409-style guard as DELETE, reported
// per-item in `skipped` instead of failing the whole sweep).
app.post('/api/media/retention', requireOperator, (req, res) => {
  const body = req.body && typeof req.body === 'object' ? req.body : {};
  const days = body.days !== undefined ? body.days : RETENTION_DAYS;
  if (typeof days !== 'number' || !Number.isFinite(days) || days <= 0) {
    return res.status(400).json({
      success: false,
      message: 'days must be a positive number (or set RETENTION_DAYS)'
    });
  }
  const cutoff = Date.now() - days * 24 * 60 * 60 * 1000;
  const playingIds = new Set();
  if (broadcastState.currentItemId) playingIds.add(broadcastState.currentItemId);
  if (breaking.active) {
    for (const id of breaking.mediaIds) playingIds.add(id);
    if (breaking.introMediaId) playingIds.add(breaking.introMediaId);
  }
  const playlistIds = new Set(playlist.map((item) => item.id));
  const deleted = [];
  const skipped = [];
  const failed = [];
  const keep = [];
  const jobs = [];
  for (const item of mediaLibrary) {
    const uploadedAt = item.uploadedAt ? Date.parse(item.uploadedAt) : NaN;
    if (!Number.isFinite(uploadedAt) || uploadedAt >= cutoff) { keep.push(item); continue; }
    if (playlistIds.has(item.id) || playingIds.has(item.id)) {
      skipped.push({ id: item.id, reason: 'in_playlist' });
      keep.push(item);
      continue;
    }
    deleted.push(item.id);
    if (SAFE_FILE_NAME.test(item.fileName || '')) {
      try { fs.unlinkSync(path.resolve(VIDEO_DIR, item.fileName)); } catch {}
    }
    if (r2Sync.configured && item.r2Key) {
      jobs.push(r2Sync.deleteObject(item.r2Key).then((r) => {
        if (!r.ok) failed.push({ id: item.id, error: r.error });
      }));
    }
  }
  mediaLibrary = keep;
  writeJson(MEDIA_FILE, mediaLibrary);
  Promise.allSettled(jobs).then(() => {
    if (failed.length) console.error(`[retention] R2 delete failures: ${JSON.stringify(failed)}`);
  });
  res.json({
    success: true,
    message: `Retention sweep: ${deleted.length} deleted, ${skipped.length} skipped (in playlist/playing).`,
    deleted,
    skipped,
    r2Failures: failed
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

function probeVideoMeta(filePath) {
  return new Promise((resolve) => {
    execFile(
      FFPROBE_PATH,
      [
        '-v', 'error',
        '-show_entries',
        'stream=codec_type,codec_name,width,height,r_frame_rate',
        '-show_entries', 'format=duration',
        '-of', 'json',
        filePath
      ],
      { timeout: 30000 },
      (error, stdout) => {
        if (error) {
          // ffprobe binary missing — fall back to magic bytes.
          if (error.code === 'ENOENT') {
            return resolve({ valid: sniffVideoMagic(filePath) });
          }
          return resolve({ valid: false });
        }
        try {
          const parsed = JSON.parse(stdout);
          const video = (parsed.streams || []).find(
            (stream) => stream.codec_type === 'video'
          );
          if (!video) return resolve({ valid: false });
          const audio = (parsed.streams || []).find(
            (stream) => stream.codec_type === 'audio'
          );
          let fps = null;
          if (video.r_frame_rate) {
            const [num, den] = video.r_frame_rate.split('/').map(Number);
            if (num && den) fps = Math.round((num / den) * 100) / 100;
          }
          const duration =
            parsed.format && parsed.format.duration
              ? Number(parsed.format.duration)
              : null;
          resolve({
            valid: true,
            durationSec:
              duration != null && Number.isFinite(duration)
                ? Math.round(duration * 1000) / 1000
                : null,
            width: video.width || null,
            height: video.height || null,
            fps,
            codec: video.codec_name || null,
            hasAudio: Boolean(audio)
          });
        } catch {
          return resolve({ valid: false });
        }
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
    fileSize: MEDIA_MAX_UPLOAD_BYTES
  }
});

app.post(
  '/api/media/upload',
  requireOperator,
  uploadLimiter,
  checkUploadQuota,
  upload.single('video'),
  async (req, res, next) => {
    try {
      if (!req.file) {
        return res.status(400).json({
          success: false,
          message: 'Video file is required'
        });
      }

      // Content-Length can be absent (chunked) — re-check with the
      // real size now that the file is on disk.
      if (mediaUsedBytes() + req.file.size > MEDIA_QUOTA_BYTES) {
        try {
          fs.unlinkSync(req.file.path);
        } catch {}
        return quotaRefusal(
          res,
          'quota_exceeded',
          'This upload would exceed the media storage quota.'
        );
      }

      const meta = await probeVideoMeta(req.file.path);

      if (!meta.valid) {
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

      // Normalisation fields (§9): ffprobe metadata stored at upload
      // and exposed by GET /api/media. Null when ffprobe was
      // unavailable (magic-byte fallback) or the field is unknown.
      if (meta.durationSec != null) item.durationSec = meta.durationSec;
      if (meta.width != null) item.width = meta.width;
      if (meta.height != null) item.height = meta.height;
      if (meta.fps != null) item.fps = meta.fps;
      if (meta.codec != null) item.codec = meta.codec;
      if (typeof meta.hasAudio === 'boolean') item.hasAudio = meta.hasAudio;

      // v1.0.3: hash the file at upload (checksum gate + R2 manifest)
      // and push it to R2 first when configured; a failed/unconfigured
      // R2 upload keeps the local file and records r2Synced: false
      // (the sync job retries it later). The record is committed only
      // after the R2 attempt, so r2Synced is never a lie.
      try {
        item.sha256 = r2Sync.computeSha256(req.file.path);
      } catch {}
      item.r2Key = r2Sync.r2KeyForMedia(item);
      item.r2Synced = false;
      if (r2Sync.configured) {
        const up = await r2Sync.uploadMedia(item, req.file.path);
        if (up.ok) {
          item.r2Synced = true;
        } else {
          console.error(`[r2] upload failed for ${item.id}: ${up.error} — kept local-only, sync job will retry`);
        }
      }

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
app.put('/api/playlist', requireOperator, (req, res) => {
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

  // An empty playlist is rejected at save time (audit 1.65) — the
  // next start would only fail with "Playlist is empty".
  if (ids.length === 0) {
    return res.status(400).json({
      success: false,
      message: 'mediaIds must not be empty'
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

app.put('/api/graphics', requireOperator, (req, res) => {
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
  requireOperator,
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
app.delete('/api/graphics/reporter/photo', requireOperator, (req, res) => {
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

    // v1.0.3 checksum gate (§3.2): a file with a recorded SHA-256 is
    // NEVER played until its checksum matches. A corrupt cache file
    // is re-fetched by the R2 sync job, never played. Records without
    // a hash (pre-1.0.3 uploads) are hashed lazily by the sync job.
    if (item.sha256 && !r2VerifyFile(fullPath, { sha256: item.sha256, size: item.size })) {
      throw new Error(`Media checksum mismatch (corrupt cache): ${item.title} — re-fetch from R2 before playing`);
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

// Timeline offset (seconds) for a resume position
// { mediaId, offsetSec } or { ..., positionSec }. 0 = from the top
// (also the fallback when durations are unknown).
function seekSecondsForPosition(pos) {
  if (!pos) return 0;
  if (typeof pos.positionSec === 'number') return pos.positionSec;
  if (pos.mediaId) {
    let acc = 0;
    for (const item of playlist) {
      if (typeof item.durationSec !== 'number') return 0;
      if (item.id === pos.mediaId) {
        return acc + (pos.offsetSec || 0);
      }
      acc += item.durationSec;
    }
  }
  return 0;
}

// Start continuous cloud playout to Facebook + YouTube simultaneously
// (FFmpeg tee muxer) with the news graphics burned in.
// Shared by POST /api/broadcast/start and the auto-resume path (§5).
// The caller must already hold the start guards (no process running,
// not already starting). broadcastStarting is set BEFORE the privacy
// await (§10a) and cleared on every exit path, so a concurrent start
// or a stop during the privacy call can never orphan a child.
async function doStartBroadcast({ privacy = 'public', resumePosition = null } = {}) {
  // v1.0.3 clock-skew guard (§2.2): never broadcast with a proven
  // wrong clock; also refuse while the check is still pending.
  if (clockCheck.status !== 'done') {
    return { ok: false, status: 503, message: 'Clock check still pending — try again in a few seconds', error: 'clock_check_pending' };
  }
  if (clockSkewBlocked()) {
    const skew = clockCheck.result.skewSec;
    return { ok: false, status: 503, message: `Refusing to broadcast: system clock skew ${skew}s exceeds 2s — fix NTP/system time`, error: 'clock_skew' };
  }
  broadcastStarting = true;
  try {
    const seekSec = seekSecondsForPosition(resumePosition);
    let ffmpegArgs;
    let targets;

    try {
      createFFmpegPlaylist();
      ({ args: ffmpegArgs, targets } = buildFfmpegArgs({
        listFile: FFMPEG_LIST,
        loop: true,
        firstVideo: firstVideoPath(playlist),
        seekSec
      }));
    } catch (error) {
      return {
        ok: false,
        status: 400,
        message: scrubSecrets(error.message)
      };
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
      resetDestinations();
      positionBaseSec = seekSec;
      lastResumePosition = null;
      interruptedPosition = null;
      spawnBroadcastChild('playlist', ffmpegArgs);
      startedAt = new Date().toISOString();
      const startPos = resumePosition && resumePosition.mediaId
        ? resumePosition
        : (playlist[0] ? { mediaId: playlist[0].id, offsetSec: 0 } : null);
      saveBroadcastState({
        wasLive: true,
        playlist: playlist.map((item) => item.id),
        currentItemId: startPos ? startPos.mediaId : null,
        offsetSec: startPos ? (startPos.offsetSec || 0) : 0,
        startedAt,
        privacy
      });

      return { ok: true, outcome, privacyDetails, targets };
    } catch (error) {
      clearConnectTimer();
      clearStallTimer();
      broadcastProcess = null;
      currentChildKind = null;
      lastError = scrubSecrets(error.message);
      setBroadcastStatus('error');
      sendAlert(
        'broadcast_error',
        'Broadcast failed to start',
        lastError,
        'critical'
      );

      return {
        ok: false,
        status: 500,
        message: 'Unable to start FFmpeg',
        error: scrubSecrets(error.message)
      };
    }
  } finally {
    broadcastStarting = false;
  }
}

app.post('/api/broadcast/start', requireOperator, async (req, res) => {
  if (broadcastProcess) {
    return res.status(409).json({
      success: false,
      message: 'Broadcast is already running'
    });
  }

  if (broadcastStarting) {
    return res.status(409).json({
      success: false,
      error: 'starting',
      message: 'Broadcast is already starting'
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

  const result = await doStartBroadcast({ privacy });

  if (!result.ok) {
    const bodyOut = { success: false, message: result.message };
    if (result.error) bodyOut.error = result.error;
    return res.status(result.status).json(bodyOut);
  }

  res.json({
    success: true,
    message: 'Broadcast process started.',
    status: broadcastStatus,
    privacyApplied: result.outcome.applied,
    privacyMessage: result.outcome.message,
    privacyDetails: result.privacyDetails,
    destinations: publicDestinations()
  });
});

// ---------------------------------------------------------------------------
// Breaking news (§3). Interrupts the running playlist loop: the current
// playlist child is stopped, the breaking clips play, then the playlist
// loop RESUMES automatically from the top (position NOT preserved).
// Breaking works ONLY while a broadcast is running.
// ---------------------------------------------------------------------------
// v1.0.3: the breaking-run core, shared by POST /api/breaking/start
// and the auto-resume path. Callers validate ids first. Returns
// { ok: true } or { ok: false, status, message, error }.
// On spawn failure the playlist is brought back (same as before).
function startBreakingRun({ mediaIds, introMediaId, repeat }) {
  let items;
  let ffmpegArgs;
  try {
    items = createBreakingPlaylist(mediaIds, introMediaId, repeat);
    ({ args: ffmpegArgs } = buildFfmpegArgs({
      listFile: FFMPEG_BREAKING_LIST,
      loop: false,
      firstVideo: firstVideoPath(items)
    }));
  } catch (error) {
    return { ok: false, status: 400, message: scrubSecrets(error.message) };
  }

  // Freeze the playlist timeline at the exact interruption point
  // (§7): captured NOW, before the playlist child is killed.
  const interruption = currentPosition();
  interruptedPosition = interruption;
  lastResumePosition = interruption
    ? {
        mediaId: interruption.mediaId,
        offsetSec: Math.round(interruption.offsetSec * 100) / 100
      }
    : null;
  if (interruption) {
    positionBaseSec = interruption.positionSec;
    positionEpochMs = null;
    persistBroadcastPosition();
  }

  const oldChild = broadcastProcess;
  broadcastProcess = null;
  currentChildKind = null;
  clearConnectTimer();
  clearStallTimer();
  killBroadcastChild(oldChild);

  let headline = null;
  try { headline = getGraphicsStatus().breaking || null; } catch {}

  breaking = {
    active: true,
    headline,
    mediaIds: [...mediaIds],
    introMediaId,
    repeat,
    currentRepeat: 1,
    startedAt: new Date().toISOString()
  };
  // v1.0.3: persist the breaking run on start (§2.1).
  saveBroadcastState({ breaking: persistedBreakingState() });

  try {
    spawnBroadcastChild('breaking', ffmpegArgs);
  } catch (error) {
    resetBreaking();
    try {
      resumePlaylistLoop();
    } catch {
      lastError = scrubSecrets(error.message);
      setBroadcastStatus('error');
    }
    return { ok: false, status: 500, message: 'Unable to start breaking news', error: scrubSecrets(error.message) };
  }
  return { ok: true };
}

app.post('/api/breaking/start', requireOperator, (req, res) => {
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

  const result = startBreakingRun({ mediaIds: uniqueIds, introMediaId, repeat });
  if (!result.ok) {
    const bodyOut = { success: false, message: result.message };
    if (result.error) bodyOut.error = result.error;
    return res.status(result.status).json(bodyOut);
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
app.post('/api/breaking/stop', requireOperator, (req, res) => {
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
    // Resume at the exact interrupted position (§7) — the v1.0.1
    // restart-from-the-top behaviour is superseded.
    resumePlaylistLoop();
    persistBroadcastPosition();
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
app.post('/api/broadcast/stop', requireOperator, (req, res) => {
  // A stop DURING the start (privacy await still pending) is 409
  // {error:"starting"} (§10a) — not "no active broadcast", because
  // the stream is about to start.
  if (broadcastStarting) {
    return res.status(409).json({
      success: false,
      error: 'starting',
      message: 'Broadcast is starting — stop will be available once it is running'
    });
  }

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
  // An explicit stop means the broadcast must NOT auto-resume on the
  // next process start (§5) — and a breaking run must not resume
  // either (§2.1).
  saveBroadcastState({ wasLive: false, breaking: defaultBreakingState() });

  child.once('close', () => {
    if (broadcastProcess === child) {
      broadcastProcess = null;
      setBroadcastStatus('offline');
    }
  });

  try {
    child.kill('SIGTERM');
  } catch {}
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
    // Top-level `live` means the encoder is running AND at least one
    // destination is receiving (§2) — the frame gate alone is not
    // enough once per-destination health exists.
    status:
      broadcastStatus === 'live' && !anyDestinationReceiving()
        ? 'error'
        : broadcastStatus,
    startedAt,
    lastError,
    playlistCount: playlist.length,
    breakingActive: breaking.active,
    destinations: publicDestinations(),
    allDestinationsLive: allDestinationsLive(),
    alertsConfigured: alertsConfigured(),
    clockSkewBlocked: clockSkewBlocked(),
    r2: {
      configured: r2Sync.configured,
      bucket: r2Sync.config.bucket,
      synced: mediaLibrary.filter((m) => m.r2Synced).length,
      total: mediaLibrary.length,
      lastSyncAt: lastR2Sync.at
    }
  });
});

// Configured destinations (Facebook / YouTube) — per-destination
// health objects (§2), the same objects as in the status response.
// Stream keys and URLs are never returned.
app.get('/api/broadcast/destinations', (req, res) => {
  res.json({
    success: true,
    destinations: publicDestinations()
  });
});

// ---------------------------------------------------------------------------
// Live preview (§3). One fresh JPEG snapshot of the current program:
// while live, the frame at the current playlist/breaking position;
// while idle, the first frame of the current playlist item. One frame
// on demand, cached 5 s — no second encode. The frame is extracted
// from the source clip (graphics overlays are NOT composited into the
// preview). Operator OR read-only token.
// ---------------------------------------------------------------------------
function capturePreviewFrame() {
  const now = Date.now();
  if (previewCache && now - previewCache.at < 5000) {
    return Promise.resolve(previewCache);
  }

  let item = null;
  let offsetSec = 0;
  let state = 'idle';
  const isLive = Boolean(
    broadcastProcess &&
    (broadcastStatus === 'live' ||
     broadcastStatus === 'sending' ||
     broadcastStatus === 'starting')
  );

  if (isLive) {
    state = 'live';
    let pos = null;
    if (breaking.active) {
      pos = breakingPlaybackPosition();
    } else {
      pos = currentPosition();
    }
    if (pos) {
      item = mediaLibrary.find((entry) => entry.id === pos.mediaId);
      offsetSec = pos.offsetSec || 0;
    }
    if (!item && playlist.length) item = playlist[0];
  } else if (playlist.length) {
    item = playlist[0];
  }

  if (!item || !SAFE_FILE_NAME.test(item.fileName || '')) {
    return Promise.resolve(null);
  }
  const filePath = path.resolve(VIDEO_DIR, item.fileName);
  if (!fs.existsSync(filePath)) return Promise.resolve(null);

  return new Promise((resolve) => {
    execFile(
      PREVIEW_FFMPEG_PATH,
      [
        '-hide_banner',
        '-loglevel', 'error',
        '-ss', String(Math.max(0, offsetSec)),
        '-i', filePath,
        '-frames:v', '1',
        '-q:v', '4',
        '-f', 'image2pipe',
        '-vcodec', 'mjpeg',
        '-'
      ],
      { timeout: 15000, maxBuffer: 10 * 1024 * 1024, encoding: 'buffer' },
      (error, stdout) => {
        if (error || !stdout || stdout.length < 100) {
          return resolve(null);
        }
        previewCache = {
          at: now,
          atIso: new Date(now).toISOString(),
          state,
          buf: Buffer.from(stdout)
        };
        resolve(previewCache);
      }
    );
  });
}

app.get('/api/broadcast/preview', async (req, res) => {
  const frame = await capturePreviewFrame();
  if (!frame) {
    return res.status(503).json({
      success: false,
      error: 'No preview frame available'
    });
  }
  res.setHeader('Content-Type', 'image/jpeg');
  res.setHeader('X-Preview-At', frame.atIso);
  res.setHeader('X-Preview-State', frame.state);
  res.send(frame.buf);
});

// Upload errors. An oversize upload is 413, not 400 (audit 1.66),
// so the app can distinguish "too big" from "invalid".
app.use((error, req, res, next) => {
  if (error instanceof multer.MulterError) {
    const tooLarge = error.code === 'LIMIT_FILE_SIZE';
    return res.status(tooLarge ? 413 : 400).json({
      success: false,
      error: tooLarge ? 'upload_too_large' : undefined,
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
// command line references THIS engine's playlist file — BOTH the
// playlist list and the breaking list (audit 1.11: the breaking child
// runs off FFMPEG_BREAKING_LIST and used to survive the sweep). Only
// the ffmpeg binary itself is matched — never node or a shell.
(function killStaleBroadcastFfmpeg() {
  const { execFileSync } = require('child_process');
  for (const listFile of [FFMPEG_LIST, FFMPEG_BREAKING_LIST]) {
    try {
      const out = execFileSync('pgrep', ['-af', listFile], { encoding: 'utf8' });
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
      // pgrep exits 1 when nothing matches — that is the normal case
      // (execFileSync puts the exit code in e.status, not e.code).
      // ENOENT means pgrep is not installed on this system.
      if (e && e.status !== 1 && e.code !== 'ENOENT') {
        console.log(`Stale-broadcast sweep skipped: ${e.message}`);
      }
    }
  }
})();

// Stale temp files (audit 1.73): writeJson / photo writes leave
// `*.tmp` files behind when the process dies mid-write. Sweep them
// on startup so they never accumulate.
(function sweepStaleTmpFiles() {
  for (const dir of [
    DATA_DIR,
    path.join(DATA_DIR, 'graphics'),
    VIDEO_DIR
  ]) {
    let entries = [];
    try {
      entries = fs.readdirSync(dir);
    } catch {
      continue;
    }
    for (const entry of entries) {
      if (!entry.endsWith('.tmp')) continue;
      try {
        fs.unlinkSync(path.join(dir, entry));
      } catch {}
    }
  }
})();

// ---------------------------------------------------------------------------
// v1.0.3 — R2 background sync (§3.2). Runs every R2_SYNC_INTERVAL_MS
// (default 5 min) when R2 is configured; a no-op otherwise.
//   1. fetch manifest.json from R2, download only missing/corrupt
//      files (size + SHA-256 verified, never played until verified);
//      new files get a media record so a fresh engine can play the
//      full playlist from R2 alone.
//   2. upload local media that is not yet synced (r2Synced: false),
//      hashing records that lack a sha256 (lazy backfill — NOT at
//      startup, so a big library never blocks the boot).
//   3. push the fresh manifest + broadcast-state snapshot + graphics
//      text files to R2.
// Never throws; failures are logged in lastR2Sync and retried next run.
// ---------------------------------------------------------------------------
async function runR2Sync() {
  if (!r2Sync.configured) return;
  const startedAtSync = new Date().toISOString();
  try {
    const manifestRes = await r2Sync.fetchManifest();
    if (!manifestRes.ok) {
      lastR2Sync = { at: startedAtSync, downloaded: [], skipped: [], failed: [], error: manifestRes.error };
      console.error(`[r2] manifest fetch failed: ${manifestRes.error}`);
      return;
    }
    const syncRes = await r2Sync.syncFromManifest(manifestRes.manifest, {
      videoDir: VIDEO_DIR,
      onFile: async (entry, filePath) => {
        const stat = fs.statSync(filePath);
        const existing = mediaLibrary.find((m) => m.id === entry.mediaId);
        if (existing) {
          existing.sha256 = entry.sha256;
          existing.size = entry.size != null ? entry.size : stat.size;
          existing.r2Key = entry.key;
          existing.r2Synced = true;
          if (!existing.fileName) existing.fileName = path.basename(filePath);
        } else {
          mediaLibrary.push({
            id: entry.mediaId,
            title: entry.mediaId,
            fileName: path.basename(filePath),
            size: entry.size != null ? entry.size : stat.size,
            uploadedAt: entry.updatedAt || startedAtSync,
            sha256: entry.sha256,
            r2Key: entry.key,
            r2Synced: true
          });
        }
      }
    });
    // Upload unsynced local media + hash records that lack a hash.
    let libraryChanged = syncRes.downloaded.length > 0;
    for (const item of mediaLibrary) {
      const filePath = path.join(VIDEO_DIR, item.fileName || '');
      if (!item.fileName || !fs.existsSync(filePath)) continue;
      if (!item.sha256) {
        try {
          item.sha256 = r2Sync.computeSha256(filePath);
          item.size = fs.statSync(filePath).size;
          libraryChanged = true;
        } catch {}
      }
      if (!item.r2Synced) {
        const up = await r2Sync.uploadMedia(item, filePath);
        if (up.ok) {
          item.r2Synced = true;
          item.r2Key = up.key;
          libraryChanged = true;
        } else {
          console.error(`[r2] sync upload failed for ${item.id}: ${up.error}`);
        }
      }
    }
    if (libraryChanged) writeJson(MEDIA_FILE, mediaLibrary);
    // Push the fresh manifest, the broadcast-state snapshot and the
    // graphics text files (local operator edits are the source of
    // truth for graphics).
    const manifest = r2Sync.buildManifest(mediaLibrary, VIDEO_DIR);
    const manifestPut = await r2Sync.putManifest(manifest);
    if (!manifestPut.ok) console.error(`[r2] manifest upload failed: ${manifestPut.error}`);
    const snapPut = await r2Sync.putBroadcastStateSnapshot(broadcastState);
    if (!snapPut.ok) console.error(`[r2] broadcast-state snapshot failed: ${snapPut.error}`);
    for (const name of ['ticker.txt', 'breaking.txt', 'reporter.txt', 'location.txt']) {
      const filePath = path.join(DATA_DIR, 'graphics', name);
      if (fs.existsSync(filePath)) {
        const g = await r2Sync.uploadGraphics(name, filePath);
        if (!g.ok) console.error(`[r2] graphics upload failed for ${name}: ${g.error}`);
      }
    }
    lastR2Sync = {
      at: startedAtSync,
      downloaded: syncRes.downloaded,
      skipped: syncRes.skipped,
      failed: syncRes.failed,
      error: null
    };
    if (syncRes.downloaded.length) {
      console.log(`[r2] sync downloaded ${syncRes.downloaded.length} file(s) from R2`);
    }
  } catch (error) {
    lastR2Sync = { at: startedAtSync, downloaded: [], skipped: [], failed: [], error: error.message };
    console.error(`[r2] sync failed: ${error.message}`);
  }
}

// v1.0.3 — conductor heartbeat client (started after listen).
heartbeatClient = createHeartbeatClient({
  getStatus: () => {
    const pos = currentPosition();
    return {
      broadcastStatus,
      currentItemId: pos ? pos.mediaId : broadcastState.currentItemId,
      offsetSec: pos ? pos.offsetSec : broadcastState.offsetSec,
      breakingActive: breaking.active,
      destinations: Object.fromEntries(
        DEST_IDS.map((id) => [id, { state: destinations[id].state, lastFrameAt: destinations[id].lastFrameAt, lastError: destinations[id].lastError }])
      ),
      usedBytes: mediaUsedBytes(),
      quotaBytes: MEDIA_QUOTA_BYTES,
      diskFree: diskFreeBytes(),
      engineVersion: ENGINE_VERSION,
      startedAt
    };
  }
});

const server = app.listen(PORT, HOST, () => {
  console.log(`Nigraan Cloud Engine listening on ${HOST}:${PORT}`);
  // v1.0.3: R2 sync (no-op when unconfigured) + conductor heartbeat.
  if (r2Sync.configured) {
    setTimeout(() => { runR2Sync().catch(() => {}); }, 1000);
    setInterval(() => { runR2Sync().catch(() => {}); }, R2_SYNC_INTERVAL_MS).unref();
  }
  if (heartbeatClient.enabled) {
    heartbeatClient.start().catch(() => {});
  }
  // Auto-resume (§5): if the previous process died while live,
  // systemd restarted the PROCESS — now the engine resumes the
  // BROADCAST. Runs after listen so /health answers during retries.
  setImmediate(() => {
    autoResumeBroadcast().catch((error) => {
      console.error(`[auto-resume] failed: ${error.message}`);
    });
  });
});

server.on('error', (error) => {
  console.error(`[fatal] HTTP server error: ${error.message}`);
  process.exit(1);
});

// Auto-resume (§5): on process start, if broadcast-state.json says
// the broadcast was live, resume it at the stored item + offset.
// Bounded retries with backoff (max AUTO_RESUME_MAX_ATTEMPTS); after
// the last attempt the status is `error` + an alert, and wasLive is
// cleared so a later restart does not loop forever.
async function autoResumeBroadcast() {
  const state = broadcastState;
  if (!state || !state.wasLive) return;
  // v1.0.3: never auto-resume with a proven wrong clock — wait for
  // the startup clock check (max ~6 s), then refuse if blocked.
  try {
    await Promise.race([
      clockCheckPromise,
      new Promise((resolve) => setTimeout(resolve, 6000))
    ]);
  } catch {}
  if (clockSkewBlocked()) {
    lastError = 'Auto-resume refused: system clock skew exceeds 2s';
    setBroadcastStatus('error');
    return;
  }
  if (!Array.isArray(state.playlist) || !state.playlist.length) {
    console.log('[auto-resume] wasLive but no stored playlist — not resuming');
    return;
  }
  const items = state.playlist
    .map((id) => mediaLibrary.find((entry) => entry.id === id))
    .filter(Boolean);
  if (items.length !== state.playlist.length) {
    console.error(
      '[auto-resume] stored playlist references missing media — not resuming'
    );
    lastError =
      'Auto-resume failed: playlist references media that no longer exists';
    setBroadcastStatus('error');
    sendAlert(
      'auto_resume_failed',
      'Auto-resume failed',
      lastError,
      'critical'
    );
    saveBroadcastState({ wasLive: false });
    return;
  }

  playlist = items;
  writeJson(PLAYLIST_FILE, playlist);
  const resumePosition =
    state.currentItemId != null
      ? {
          mediaId: state.currentItemId,
          offsetSec: state.offsetSec || 0
        }
      : null;

  for (let attempt = 1; attempt <= AUTO_RESUME_MAX_ATTEMPTS; attempt++) {
    if (broadcastProcess || broadcastStarting) return;
    console.log(
      `[auto-resume] attempt ${attempt}/${AUTO_RESUME_MAX_ATTEMPTS} ` +
      `to resume broadcast${resumePosition ? ` at ${resumePosition.mediaId} +${resumePosition.offsetSec}s` : ''}`
    );
    const result = await doStartBroadcast({
      privacy: state.privacy || 'public',
      resumePosition
    });
    if (result.ok) {
      console.log('[auto-resume] broadcast resumed');
      // v1.0.3 (§2.1): a crash mid-breaking resumes the BREAKING run,
      // not just the playlist. The breaking run restarts from its
      // first clip (a finite run has no mid-clip resume position —
      // the playlist resume point is preserved underneath it and the
      // playlist resumes there when breaking finishes/stops).
      if (state.breaking && state.breaking.active &&
          Array.isArray(state.breaking.mediaIds) &&
          state.breaking.mediaIds.length) {
        const idsOk = state.breaking.mediaIds.every((id) =>
          mediaLibrary.find((entry) => entry.id === id)
        ) && (!state.breaking.introMediaId ||
          mediaLibrary.find((entry) => entry.id === state.breaking.introMediaId));
        if (idsOk) {
          const br = startBreakingRun({
            mediaIds: [...state.breaking.mediaIds],
            introMediaId: state.breaking.introMediaId || null,
            repeat: state.breaking.repeat || 1
          });
          if (br.ok) {
            console.log('[auto-resume] breaking run resumed');
          } else {
            console.error(`[auto-resume] breaking resume failed: ${br.message} — playlist keeps playing`);
          }
        } else {
          console.error('[auto-resume] breaking media missing — breaking run dropped, playlist keeps playing');
          saveBroadcastState({ breaking: defaultBreakingState() });
        }
      }
      return;
    }
    console.error(
      `[auto-resume] attempt ${attempt} failed: ${result.message}`
    );
    if (attempt < AUTO_RESUME_MAX_ATTEMPTS) {
      const backoff = Math.min(
        AUTO_RESUME_BACKOFF_MS * Math.pow(2, attempt - 1),
        60000
      );
      await new Promise((resolve) => setTimeout(resolve, backoff));
    }
  }

  lastError =
    `Auto-resume failed after ${AUTO_RESUME_MAX_ATTEMPTS} attempts`;
  setBroadcastStatus('error');
  sendAlert(
    'auto_resume_failed',
    'Auto-resume failed',
    lastError,
    'critical'
  );
  saveBroadcastState({ wasLive: false });
}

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

async function shutdown(signal, exitCode = 0) {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(`Received ${signal}, shutting down...`);

  if (broadcastProcess) {
    // Persist the exact position before the child dies, so a restart
    // can resume mid-clip. wasLive is deliberately NOT cleared here:
    // a crash / reboot / service restart must auto-resume (§5); only
    // an explicit API stop clears it.
    persistBroadcastPosition();
    const child = broadcastProcess;
    setBroadcastStatus('stopping');
    try {
      child.kill('SIGTERM');
    } catch {}
    await waitForChildExit(child, 5000);
    broadcastProcess = null;
    setBroadcastStatus('offline');
  }

  server.close(() => process.exit(exitCode));
  setTimeout(() => process.exit(exitCode || 1), 10000);
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

// Crash handlers (audit 1.42): never die silently. Log loudly,
// attempt a clean shutdown (stop FFmpeg, close the server), then
// exit non-zero so systemd counts the failure and restarts us.
process.on('uncaughtException', (error) => {
  console.error('[fatal] uncaughtException:', error && error.stack ? error.stack : error);
  shutdown('uncaughtException', 1).catch(() => {
    setTimeout(() => process.exit(1), 1500);
  });
  setTimeout(() => process.exit(1), 1500);
});

process.on('unhandledRejection', (reason) => {
  console.error('[fatal] unhandledRejection:', reason && reason.stack ? reason.stack : reason);
  shutdown('unhandledRejection', 1).catch(() => {
    setTimeout(() => process.exit(1), 1500);
  });
  setTimeout(() => process.exit(1), 1500);
});

// Exported for the test suite (scrubSecrets is asserted directly by
// test/privacy.test.js). Harmless when run as `node server.js`.
module.exports = { app, scrubSecrets };
