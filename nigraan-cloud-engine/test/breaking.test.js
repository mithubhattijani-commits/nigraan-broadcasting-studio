// Breaking-news tests (contract §10.2, breaking.test.js).
// Broadcasts run against the stub ffmpeg: the breaking child exits 0
// (finite run), which exercises the automatic playlist resume.
// There is no RTMP sink in this environment, so the resume is
// verified through the stub child lifecycle, not a real destination.
// Run: node test/breaking.test.js — exits non-zero on any failure.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');
const { startEngine, makeFixtures, sleep, assert } = require('./harness');

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-breaking-'));
  const fx = makeFixtures(tmp);
  const eng = await startEngine();
  const { req, reqJson } = eng;

  const stubInvocations = () => {
    try {
      return fs.readFileSync(eng.stubLog, 'utf8')
        .split('\n')
        .filter(Boolean)
        .map((line) => JSON.parse(line));
    } catch {
      return [];
    }
  };

  try {
    // --- No broadcast running ----------------------------------------
    let res = await reqJson('POST', '/api/breaking/start', { mediaIds: ['x'] });
    assert.equal(res.status, 409);
    assert.equal(res.json.message, 'No active broadcast — start the broadcast first');

    res = await reqJson('POST', '/api/breaking/stop', {});
    assert.equal(res.status, 200);
    assert.equal(res.json.message, 'No active breaking news');
    assert.deepEqual(res.json.breaking, { status: 'idle' });

    res = await req('GET', '/api/breaking/status');
    assert.equal(res.status, 200);
    assert.deepEqual(res.json.breaking, {
      active: false,
      status: 'idle',
      headline: null,
      mediaIds: [],
      introMediaId: null,
      repeat: 1,
      currentRepeat: 0,
      startedAt: null,
      resumePosition: null
    });
    console.log('PASS: breaking start with no broadcast → 409; stop/status idle → 200');

    // --- Set up: two videos, playlist, live broadcast ----------------
    const intro = await eng.uploadVideo(fx.video1280, 'Intro');
    const clip = await eng.uploadVideo(fx.video640, 'Breaking clip');
    res = await reqJson('PUT', '/api/playlist', { mediaIds: [intro.id, clip.id] });
    assert.equal(res.status, 200);

    res = await reqJson('POST', '/api/broadcast/start', {});
    assert.equal(res.status, 200, JSON.stringify(res.json));
    const live1 = await eng.waitForStatus('live');
    const startedAt = live1.startedAt;
    assert.ok(startedAt, 'startedAt must be set');
    res = await req('GET', '/api/broadcast/status');
    assert.equal(res.json.breakingActive, false);
    assert.equal(res.json.playlistCount, 2);
    console.log('PASS: broadcast reaches live; status gains breakingActive=false');

    // --- Validation ---------------------------------------------------
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: ['no-such-id'] });
    assert.equal(res.status, 400);
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [] });
    assert.equal(res.status, 400);
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id], repeat: 0 });
    assert.equal(res.status, 400);
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id], repeat: 11 });
    assert.equal(res.status, 400);
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id], repeat: 1.5 });
    assert.equal(res.status, 400);
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id], introMediaId: 'no-such-id' });
    assert.equal(res.status, 400);
    console.log('PASS: breaking validation (unknown/empty ids, repeat range) → 400');

    // --- Start breaking ----------------------------------------------
    res = await reqJson('POST', '/api/breaking/start', {
      mediaIds: [clip.id],
      introMediaId: intro.id,
      repeat: 2
    });
    assert.equal(res.status, 200, JSON.stringify(res.json));
    assert.equal(res.json.message, 'Breaking news started.');
    assert.equal(res.json.breaking.status, 'playing');
    assert.deepEqual(res.json.breaking.mediaIds, [clip.id]);
    assert.equal(res.json.breaking.introMediaId, intro.id);
    assert.equal(res.json.breaking.repeat, 2);
    assert.equal(res.json.breaking.currentRepeat, 1);
    assert.ok(res.json.breaking.startedAt);

    res = await req('GET', '/api/broadcast/status');
    assert.equal(res.json.breakingActive, true);
    assert.equal(res.json.startedAt, startedAt, 'startedAt is NOT reset by a breaking interrupt');

    res = await req('GET', '/api/breaking/status');
    assert.equal(res.json.breaking.active, true);
    assert.equal(res.json.breaking.status, 'playing');

    // Second start while active → 409.
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id] });
    assert.equal(res.status, 409);
    assert.equal(res.json.message, 'Breaking news is already playing');

    // Playlist replace while breaking → 409.
    res = await reqJson('PUT', '/api/playlist', { mediaIds: [clip.id] });
    assert.equal(res.status, 409);

    // Broadcast start while breaking → 409.
    res = await reqJson('POST', '/api/broadcast/start', {});
    assert.equal(res.status, 409);
    console.log('PASS: breaking start → 200 shape; second start → 409; playlist PUT → 409; broadcast start → 409');

    // --- Breaking finishes normally → playlist resumes at the EXACT
    // interrupted position (v1.0.2 §7, supersedes the v1.0.1
    // restart-from-the-top behaviour) -------------------------------
    const loopCountBefore = stubInvocations().filter(
      (inv) => inv.args.includes('-stream_loop')
    ).length;
    const resumed = await eng.waitForBreaking(false);
    assert.equal(resumed.active, false);
    const live2 = await eng.waitForStatus('live');
    assert.equal(live2.status, 'live');
    assert.equal(live2.startedAt, startedAt, 'startedAt survives the full interrupt cycle');
    res = await req('GET', '/api/broadcast/status');
    assert.equal(res.json.breakingActive, false);
    // The resumed playlist child must seek to the interruption point,
    // not restart from the top: its args carry -ss with the position
    // captured when breaking started.
    const resumedInvocations = stubInvocations().filter(
      (inv) => inv.args.includes('-stream_loop')
    );
    assert.ok(
      resumedInvocations.length > loopCountBefore,
      'expected a resumed playlist child after breaking finished'
    );
    const resumedArgs = resumedInvocations[resumedInvocations.length - 1].args;
    const ssIdx = resumedArgs.indexOf('-ss');
    assert.ok(ssIdx >= 0, `resumed child must seek (-ss); args: ${resumedArgs.join(' ')}`);
    const seekSec = Number(resumedArgs[ssIdx + 1]);
    assert.ok(
      seekSec > 0 && seekSec < 4,
      `resume seek must be inside the 4s playlist loop, got ${seekSec}`
    );
    res = await req('GET', '/api/breaking/status');
    assert.ok(res.json.breaking.resumePosition, 'resumePosition is reported after breaking');
    assert.ok(
      [intro.id, clip.id].includes(res.json.breaking.resumePosition.mediaId),
      `resumePosition mediaId must be a playlist item, got ${JSON.stringify(res.json.breaking.resumePosition)}`
    );
    assert.ok(
      res.json.breaking.resumePosition.offsetSec >= 0 &&
      res.json.breaking.resumePosition.offsetSec < 2,
      `resumePosition offsetSec must be inside a 2s clip, got ${JSON.stringify(res.json.breaking.resumePosition)}`
    );
    console.log(`PASS: breaking child exit 0 → playlist resumes at exact position (-ss ${seekSec}s), broadcast live again, startedAt unchanged`);

    // --- Manual stop resumes the playlist -----------------------------
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id], repeat: 1 });
    assert.equal(res.status, 200);
    await eng.waitForBreaking(true);
    res = await reqJson('POST', '/api/breaking/stop', {});
    assert.equal(res.status, 200);
    assert.equal(res.json.message, 'Breaking news stopped, playlist resumed.');
    assert.deepEqual(res.json.breaking, { status: 'idle' });
    await eng.waitForBreaking(false);
    await eng.waitForStatus('live');
    // Idempotent stop.
    res = await reqJson('POST', '/api/breaking/stop', {});
    assert.equal(res.status, 200);
    assert.equal(res.json.message, 'No active breaking news');
    console.log('PASS: breaking stop → 200, playlist resumed and live; stop is idempotent');

    // --- Breaking child dies unexpectedly → error, NO silent resume ---
    const nonLoopCountBefore = stubInvocations().filter(
      (inv) => !inv.args.includes('-stream_loop')
    ).length;
    res = await reqJson('POST', '/api/breaking/start', { mediaIds: [clip.id] });
    assert.equal(res.status, 200);
    await eng.waitForBreaking(true);
    // The breaking child is spawned asynchronously — wait until its
    // stub invocation actually appears in the log before killing it.
    let breakingPid = null;
    const killDeadline = Date.now() + 10000;
    while (Date.now() < killDeadline) {
      const invocations = stubInvocations().filter(
        (inv) => !inv.args.includes('-stream_loop')
      );
      if (invocations.length > nonLoopCountBefore) {
        breakingPid = invocations[invocations.length - 1].pid;
        break;
      }
      await sleep(100);
    }
    assert.ok(breakingPid, 'expected a breaking stub invocation to appear');
    process.kill(breakingPid, 'SIGKILL');
    const errStatus = await eng.waitForStatus('error');
    assert.equal(errStatus.status, 'error');
    assert.ok(errStatus.lastError, 'lastError must explain the failure');
    res = await req('GET', '/api/breaking/status');
    assert.equal(res.json.breaking.active, false);
    // The playlist must NOT have resumed on its own.
    await sleep(3000);
    res = await req('GET', '/api/broadcast/status');
    assert.equal(res.json.status, 'error', 'no silent resume after breaking failure');
    assert.equal(res.json.breakingActive, false);
    console.log('PASS: breaking child killed → error with lastError, no silent playlist resume');

    // --- Broadcast stop ends everything --------------------------------
    res = await reqJson('POST', '/api/broadcast/stop', {});
    assert.equal(res.status, 200);
    await eng.waitForStatus('offline');
    res = await req('GET', '/api/breaking/status');
    assert.equal(res.json.breaking.active, false);
    console.log('PASS: broadcast stop → offline, breaking idle');

    console.log('breaking.test.js: ALL PASS');
  } finally {
    await eng.stop();
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
    try { execFileSync('pkill', ['-f', 'stub-ffmpeg']); } catch {}
  }
}

main().catch((error) => {
  console.error('FAIL:', error);
  process.exit(1);
});
