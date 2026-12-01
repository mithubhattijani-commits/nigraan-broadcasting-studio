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

  const token = crypto.randomBytes(32).toString('hex');
  const port = nextPort++;
  const stubLog = path.join(dir, 'stub-ffmpeg.log');

  const env = {
    ...process.env,
    PORT: String(port),
    API_TOKEN: token,
    FFMPEG_PATH: path.join(__dirname, 'stub-ffmpeg.js'),
    FFPROBE_PATH: 'ffprobe',
    GRAPHICS_FONT_PATH: FONT_PATH,
    FACEBOOK_RTMPS_URL: 'rtmps://facebook.example.com/live/fbstreamkey1',
    YOUTUBE_RTMPS_URL: 'rtmps://youtube.example.com/live/ytstreamkey1',
    RATE_LIMIT_GENERAL_MAX: '100000',
    RATE_LIMIT_UPLOAD_MAX: '100000',
    STUB_LOG: stubLog,
    ...extraEnv
  };

  const child = spawn('node', ['server.js'], {
    cwd: dir,
    env,
    stdio: ['ignore', 'pipe', 'pipe']
  });

  let serverOutput = '';
  child.stdout.on('data', (d) => { serverOutput += d; });
  child.stderr.on('data', (d) => { serverOutput += d; });

  const base = `http://127.0.0.1:${port}`;
  const headers = { Authorization: `Bearer ${token}` };

  // Wait for /health.
  const deadline = Date.now() + 15000;
  for (;;) {
    try {
      const res = await fetch(`${base}/health`);
      if (res.ok) break;
    } catch {}
    if (Date.now() > deadline) {
      try { child.kill('SIGKILL'); } catch {}
      throw new Error(
        `engine did not come up on port ${port}. Output:\n${serverOutput}`
      );
    }
    await sleep(200);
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
    token,
    stubLog,
    child,
    req,
    reqJson,
    waitForStatus,
    waitForBreaking,
    uploadVideo,
    stop,
    graphicsDir: path.join(dir, 'data', 'graphics'),
    videoDir: path.join(dir, 'data', 'videos')
  };
}

module.exports = { startEngine, makeFixtures, sleep, assert };
