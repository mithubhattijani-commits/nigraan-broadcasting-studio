// Shared harness for the nigraan-cloud-engine server tests (plain
// Node, no test framework — see contract §10.2).
//
// Each test file boots a DISPOSABLE copy of the engine in a temp dir
// (fresh data/, symlinked node_modules) so tests never touch the real
// data/ or media library. Broadcasts run against a stub ffmpeg
// (test/stub-ffmpeg.js) that prints frame= progress lines and — for
// finite (breaking) runs — exits 0, so the honest-live gate and the
// breaking→playlist resume path are exercised without a real RTMP
// sink. There is no RTMP sink in this environment, so the resume
// path is verified through the stub, not through a real destination
// (see the report).
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn, execFileSync } = require('child_process');
const assert = require('node:assert/strict');

const ENGINE_DIR = path.join(__dirname, '..');
const FONT_PATH = '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf';

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Generate small fixtures with the real ffmpeg/ffprobe.
function makeFixtures(dir) {
  const video1280 = path.join(dir, 'video-1280.mp4');
  const video640 = path.join(dir, 'video-640.mp4');
  const pngRgba = path.join(dir, 'photo-rgba.png');
  const pngRgb = path.join(dir, 'photo-rgb.png');
  const jpg = path.join(dir, 'photo.jpg');

  execFileSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=1280x720:rate=25:duration=2',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-y', video1280
  ]);
  execFileSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=640x360:rate=25:duration=2',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-y', video640
  ]);
  execFileSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=64x48:rate=1:duration=1',
    '-frames:v', '1', '-pix_fmt', 'rgba', '-y', pngRgba
  ]);
  execFileSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=64x48:rate=1:duration=1',
    '-frames:v', '1', '-pix_fmt', 'rgb24', '-y', pngRgb
  ]);
  execFileSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'testsrc=size=80x60:rate=1:duration=1',
    '-frames:v', '1', '-y', jpg
  ]);

  return { video1280, video640, pngRgba, pngRgb, jpg };
}

let nextPort = 31200 + Math.floor(Math.random() * 500);

// Boot a disposable engine copy. `extraEnv` overrides the defaults.
async function startEngine(extraEnv = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-test-'));

  for (const file of [
    'server.js',
    'graphics_engine.js',
    'stream_targets.js',
    'youtube_privacy.js',
    'alerts.js',
    'clock.js',
    'r2_sync.js',
    'heartbeat.js',
    'package.json'
  ]) {
    fs.copyFileSync(path.join(ENGINE_DIR, file), path.join(dir, file));
  }
  fs.symlinkSync(
    path.join(ENGINE_DIR, 'node_modules'),
    path.join(dir, 'node_modules'),
    'dir'
  );
  fs.mkdirSync(path.join(dir, 'assets'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'data', 'videos'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'data', 'graphics'), { recursive: true });
  // The logo is optional; copy the real one so the logo-input branch
  // (reporter photo is input 2 when the logo exists) is exercised.
  const logo = path.join(ENGINE_DIR, 'assets', 'nigraan_logo.png');
  if (fs.existsSync(logo)) {
    fs.copyFileSync(logo, path.join(dir, 'assets', 'nigraan_logo.png'));
  }

  // v1.0.3: local time source for the clock-skew guard — the engine
  // checks CLOCK_TIME_URL at startup; pointing it here makes the
  // check fast and in-sync. Tests that need a skew override it.
  const http = require('http');
  const timeServer = http.createServer((req, res) => {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ dateTime: new Date().toISOString() }));
  });
  await new Promise((resolve) => timeServer.listen(0, '127.0.0.1', resolve));
  const timeUrl = `http://127.0.0.1:${timeServer.address().port}/time`;

  const operatorToken = crypto.randomBytes(32).toString('hex');
  const readonlyToken = crypto.randomBytes(32).toString('hex');
  const port = nextPort++;
  const stubLog = path.join(dir, 'stub-ffmpeg.log');

  const env = {
    ...process.env,
    PORT: String(port),
    API_TOKEN_OPERATOR: operatorToken,
    API_TOKEN_READONLY: readonlyToken,
    FFMPEG_PATH: path.join(__dirname, 'stub-ffmpeg.js'),
    FFPROBE_PATH: 'ffprobe',
    // The preview endpoint extracts a real JPEG frame — it needs the
    // real ffmpeg, not the stub.
    PREVIEW_FFMPEG_PATH: 'ffmpeg',
    GRAPHICS_FONT_PATH: FONT_PATH,
    FACEBOOK_RTMPS_URL: 'rtmps://facebook.example.com/live/fbstreamkey1',
    YOUTUBE_RTMPS_URL: 'rtmps://youtube.example.com/live/ytstreamkey1',
    RATE_LIMIT_GENERAL_MAX: '100000',
    RATE_LIMIT_UPLOAD_MAX: '100000',
    // The harness runs in os.tmpdir() (a small tmpfs here), so the
    // 5 GB disk-free guard would refuse every upload. Tests that
    // cover the guard set DISK_FREE_MIN_MB explicitly.
    DISK_FREE_MIN_MB: '0',
    CLOCK_TIME_URL: timeUrl,
    STUB_LOG: stubLog,
    STUB_FACEBOOK_URL: 'rtmps://facebook.example.com/live/fbstreamkey1',
    STUB_YOUTUBE_URL: 'rtmps://youtube.example.com/live/ytstreamkey1',
    ...extraEnv
  };

  const base = `http://127.0.0.1:${port}`;
  const headers = { Authorization: `Bearer ${operatorToken}` };
  const readonlyHeaders = { Authorization: `Bearer ${readonlyToken}` };

  let child = null;
  let serverOutput = '';

  function spawnServer() {
    child = spawn('node', ['server.js'], {
      cwd: dir,
      env,
      stdio: ['ignore', 'pipe', 'pipe']
    });
    child.stdout.on('data', (d) => { serverOutput += d; });
    child.stderr.on('data', (d) => { serverOutput += d; });
    return child;
  }

  async function waitForHealth(timeoutMs = 15000) {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      try {
        const res = await fetch(`${base}/health`);
        if (res.ok) return;
      } catch {}
      if (Date.now() > deadline) {
        try { child.kill('SIGKILL'); } catch {}
        throw new Error(
          `engine did not come up on port ${port}. Output:\n${serverOutput}`
        );
      }
      await sleep(200);
    }
  }

  spawnServer();

  // Wait for /health.
  await waitForHealth();

  // Kill just the server process (no dir cleanup) and wait for it to
  // exit — the data dir survives, so a later startAgain() boots from
  // the same state (crash simulation without the pkill/rm of stop()).
  async function killServer(signal = 'SIGKILL') {
    try {
      child.kill(signal);
    } catch {}
    await new Promise((resolve) => {
      const timer = setTimeout(resolve, 5000);
      child.once('exit', () => {
        clearTimeout(timer);
        resolve();
      });
    });
  }

  // Boot a fresh server process in the same dir (assumes the previous
  // one is dead) and wait for /health.
  async function startAgain() {
    spawnServer();
    await waitForHealth();
  }

  // Crash-restart in place (v1.0.2): SIGKILL the server (as a crash
  // or power loss would — no graceful shutdown, no state cleanup),
  // then boot a fresh process in the SAME dir with the SAME env and
  // port, so auto-resume / orphan-sweep behaviour can be observed.
  // Returns the pids of the stub ffmpeg children that were alive
  // before the kill (for orphan assertions).
  async function restart() {
    const before = stubInvocations();
    await killServer('SIGKILL');
    await startAgain();
    return before.map((inv) => inv.pid);
  }

  function stubInvocations() {
    try {
      return fs.readFileSync(stubLog, 'utf8')
        .split('\n')
        .filter(Boolean)
        .map((line) => JSON.parse(line));
    } catch {
      return [];
    }
  }

  async function req(method, urlPath, options = {}) {
    const init = {
      method,
      headers: { ...headers, ...(options.headers || {}) }
    };
    if (options.body !== undefined) {
      init.body = options.body;
    }
    const res = await fetch(`${base}${urlPath}`, init);
    let json = null;
    try {
      json = await res.json();
    } catch {}
    return { status: res.status, json, text: JSON.stringify(json) };
  }

  // Same as req() but with an explicit Bearer token (or none).
  async function reqWith(authToken, method, urlPath, options = {}) {
    const init = {
      method,
      headers: {
        ...(authToken ? { Authorization: `Bearer ${authToken}` } : {}),
        ...(options.headers || {})
      }
    };
    if (options.body !== undefined) {
      init.body = options.body;
    }
    const res = await fetch(`${base}${urlPath}`, init);
    let json = null;
    try {
      json = await res.json();
    } catch {}
    return { status: res.status, json, text: JSON.stringify(json) };
  }

  async function reqJson(method, urlPath, body) {
    return req(method, urlPath, {
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body === undefined ? {} : body)
    });
  }

  async function waitForStatus(wanted, timeoutMs = 20000) {
    const deadlineMs = Date.now() + timeoutMs;
    let last = null;
    while (Date.now() < deadlineMs) {
      const res = await req('GET', '/api/broadcast/status');
      last = res.json;
      if (last && last.status === wanted) return last;
      await sleep(250);
    }
    throw new Error(
      `timed out waiting for broadcast status '${wanted}'; last: ${JSON.stringify(last)}`
    );
  }

  async function waitForBreaking(active, timeoutMs = 20000) {
    const deadlineMs = Date.now() + timeoutMs;
    let last = null;
    while (Date.now() < deadlineMs) {
      const res = await req('GET', '/api/breaking/status');
      last = res.json && res.json.breaking;
      if (last && last.active === active) return last;
      await sleep(250);
    }
    throw new Error(
      `timed out waiting for breaking.active=${active}; last: ${JSON.stringify(last)}`
    );
  }

  async function uploadVideo(filePath, title) {
    const bytes = fs.readFileSync(filePath);
    const form = new FormData();
    form.append(
      'video',
      new Blob([bytes], { type: 'video/mp4' }),
      path.basename(filePath)
    );
    if (title) form.append('title', title);
    const res = await fetch(`${base}/api/media/upload`, {
      method: 'POST',
      headers,
      body: form
    });
    const json = await res.json();
    assert.equal(res.status, 201, `video upload failed: ${JSON.stringify(json)}`);
    return json.media;
  }

  async function stop() {
    try { timeServer.close(); } catch {}
    try {
      child.kill('SIGTERM');
    } catch {}
    await new Promise((resolve) => {
      const timer = setTimeout(() => {
        try { child.kill('SIGKILL'); } catch {}
        resolve();
      }, 8000);
      child.once('exit', () => {
        clearTimeout(timer);
        resolve();
      });
    });
    // Belt and braces: kill any stub ffmpeg the server left behind.
    try {
      execFileSync('pkill', ['-f', path.join(dir, 'stub-ffmpeg')]);
    } catch {}
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {}
  }

  return {
    dir,
    base,
    token: operatorToken,
    operatorToken,
    readonlyToken,
    readonlyHeaders,
    stubLog,
    get child() { return child; },
    req,
    reqWith,
    reqJson,
    waitForStatus,
    waitForBreaking,
    uploadVideo,
    stop,
    restart,
    killServer,
    startAgain,
    stubInvocations,
    graphicsDir: path.join(dir, 'data', 'graphics'),
    videoDir: path.join(dir, 'data', 'videos')
  };
}

module.exports = { startEngine, makeFixtures, sleep, assert };
