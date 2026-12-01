// v1.0.2 server tests (contract §14): double-start race, per-destination
// health + detach, media delete + quota + 413, exact breaking resume,
// operator vs read-only auth matrix, orphan sweep (breaking child),
// normalisation fields, auto-resume, alerts with rate-limiting,
// honest /health, preview, corrupt media.json recovery.
// Run: node test/v102.test.js — exits non-zero on any failure.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { startEngine, makeFixtures, sleep, assert } = require('./harness');

function pidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForPidDeath(pid, timeoutMs = 8000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (!pidAlive(pid)) return true;
    await sleep(200);
  }
  return !pidAlive(pid);
}

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-v102-'));
  const fx = makeFixtures(tmp);

  // --- Combined mock: YouTube API (for the double-start race) + alert
  // endpoints (ntfy topic + generic webhook) ---------------------------
  let mockMode = 'success'; // success | slow (token mint delayed 1.5s)
  const allPosts = []; // { path, body }
  const mock = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', async () => {
      allPosts.push({ path: url.pathname, body });
      res.setHeader('Content-Type', 'application/json');
      if (url.pathname === '/o/oauth2/token' && req.method === 'POST') {
        if (mockMode === 'slow') await sleep(1500);
        return res.end(JSON.stringify({
          access_token: 'mock-access-token',
          token_type: 'Bearer',
          expires_in: 3600
        }));
      }
      if (url.pathname === '/youtube/v3/liveStreams' && req.method === 'GET') {
        return res.end(JSON.stringify({
          items: [{
            id: 'mock-stream-id',
            snippet: {
              cdn: { ingestInfo: { streamName: 'ytstreamkey1' } }
            }
          }]
        }));
      }
      if (url.pathname === '/youtube/v3/liveBroadcasts' && req.method === 'POST') {
        let requested = 'private';
        try {
          requested = JSON.parse(body).status.privacyStatus;
        } catch {}
        return res.end(JSON.stringify({
          id: 'mock-broadcast-id',
          status: { privacyStatus: requested }
        }));
      }
      if (url.pathname === '/youtube/v3/liveBroadcasts/bind' && req.method === 'POST') {
        return res.end(JSON.stringify({
          id: 'mock-broadcast-id',
          contentDetails: { boundStreamId: 'mock-stream-id' }
        }));
      }
      // ntfy topic + generic webhook: accept anything, record it.
      return res.end(JSON.stringify({ ok: true }));
    });
  });
  await new Promise((resolve) => mock.listen(0, '127.0.0.1', resolve));
  const mockBase = `http://127.0.0.1:${mock.address().port}`;

  const ntfyPosts = () =>
    allPosts.filter((p) => p.path === '/test-topic');
  const webhookPosts = () =>
    allPosts.filter((p) => p.path === '/webhook');
  const alertWithTitle = (needle) =>
    allPosts.filter((p) => {
      try {
        return JSON.parse(p.body).title.includes(needle);
      } catch {
        return false;
      }
    });

  async function uploadRaw(eng, filePath) {
    const bytes = fs.readFileSync(filePath);
    const form = new FormData();
    form.append(
      'video',
      new Blob([bytes], { type: 'video/mp4' }),
      path.basename(filePath)
    );
    const res = await fetch(`${eng.base}/api/media/upload`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${eng.token}` },
      body: form
    });
    let json = null;
    try { json = await res.json(); } catch {}
    return { status: res.status, json };
  }

  try {
    // --- 1. Operator vs read-only auth matrix -------------------------
    {
      const eng = await startEngine();
      try {
        const { reqWith, reqJson } = eng;
        let res = await reqWith(null, 'GET', '/api/broadcast/status');
        assert.equal(res.status, 401, 'no token → 401');
        res = await reqWith('x'.repeat(64), 'GET', '/api/broadcast/status');
        assert.equal(res.status, 401, 'wrong token → 401');
        res = await reqWith(
          'a'.repeat(64), 'GET', '/api/broadcast/status'
        );
        assert.equal(res.status, 401, 'unconfigured token → 401');
        // The old single API_TOKEN is ignored: a token that is not
        // one of the two configured ones grants nothing (same 401).
        for (const urlPath of [
          '/api/broadcast/status',
          '/api/broadcast/destinations',
          '/api/media',
          '/api/playlist',
          '/api/graphics'
        ]) {
          res = await reqWith(eng.readonlyToken, 'GET', urlPath);
          assert.equal(res.status, 200, `readonly GET ${urlPath} → 200`);
        }
        for (const [method, urlPath, body] of [
          ['POST', '/api/broadcast/start', {}],
          ['POST', '/api/broadcast/stop', {}],
          ['PUT', '/api/playlist', { mediaIds: ['x'] }],
          ['PUT', '/api/graphics', { ticker: 'x' }],
          ['POST', '/api/breaking/start', { mediaIds: ['x'] }],
          ['POST', '/api/breaking/stop', {}],
          ['DELETE', '/api/media/no-such-id', undefined]
        ]) {
          res = await reqWith(
            eng.readonlyToken, method, urlPath,
            body === undefined
              ? {}
              : {
                  headers: { 'Content-Type': 'application/json' },
                  body: JSON.stringify(body)
                }
          );
          assert.equal(
            res.status, 403,
            `readonly ${method} ${urlPath} → 403 (got ${res.status})`
          );
        }
        // Operator passes auth (empty playlist → 400, not 401/403).
        res = await reqJson('POST', '/api/broadcast/start', {});
        assert.equal(res.status, 400);
        console.log('PASS: auth matrix — no/wrong token 401; readonly GET 200, mutations 403; operator passes auth');
      } finally {
        await eng.stop();
      }
    }

    // --- 2. Normalisation fields stored + applied ---------------------
    {
      const eng = await startEngine();
      try {
        const m1280 = await eng.uploadVideo(fx.video1280, 'News 1280');
        assert.equal(m1280.width, 1280);
        assert.equal(m1280.height, 720);
        assert.ok(
          Math.abs(m1280.durationSec - 2) < 0.2,
          `durationSec ≈ 2, got ${m1280.durationSec}`
        );
        assert.equal(m1280.fps, 25);
        assert.equal(m1280.codec, 'h264');
        assert.equal(m1280.hasAudio, false);
        const m640 = await eng.uploadVideo(fx.video640, 'News 640');
        assert.equal(m640.width, 640);
        assert.equal(m640.height, 360);

        let res = await eng.req('GET', '/api/media');
        assert.equal(res.status, 200);
        assert.equal(res.json.media.length, 2);
        assert.equal(res.json.media[0].durationSec, m1280.durationSec);
        assert.ok(res.json.storage);
        assert.equal(
          res.json.storage.quotaBytes, 150000 * 1024 * 1024
        );
        assert.equal(
          res.json.storage.usedBytes, m1280.size + m640.size
        );
        assert.equal(
          res.json.storage.freeBytes,
          res.json.storage.quotaBytes - res.json.storage.usedBytes
        );

        await eng.reqJson('PUT', '/api/playlist', {
          mediaIds: [m1280.id, m640.id]
        });
        res = await eng.reqJson('POST', '/api/broadcast/start', {});
        assert.equal(res.status, 200, JSON.stringify(res.json));
        await eng.waitForStatus('live');
        const inv = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'))
          .pop();
        const argStr = inv.args.join(' ');
        assert.ok(
          argStr.includes('scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720'),
          `encode must normalise to 1280x720: ${argStr}`
        );
        assert.ok(argStr.includes('fps=25,format=yuv420p'), argStr);
        assert.ok(inv.args.includes('-af'), 'audio normalisation (-af) must be present');
        assert.ok(
          argStr.includes('aresample=48000,aformat=channel_layouts=stereo'),
          argStr
        );

        res = await eng.req('GET', '/api/broadcast/status');
        assert.equal(res.json.destinations.length, 2);
        for (const d of res.json.destinations) {
          assert.ok(['facebook', 'youtube'].includes(d.id));
          assert.equal(d.state, 'live');
          assert.ok(d.bytesSent > 0, 'bytesSent must advance while live');
          assert.ok(d.lastFrameAt);
          assert.equal(d.lastError, null);
        }
        assert.equal(res.json.allDestinationsLive, true);
        assert.equal(res.json.alertsConfigured, false);
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log('PASS: normalisation fields stored + applied (1280x720/25fps/yuv420p/AAC-stereo); per-destination objects live with bytesSent');
      } finally {
        await eng.stop();
      }
    }

    // --- 3. Media delete + quota + 413 --------------------------------
    {
      const eng = await startEngine({ MEDIA_QUOTA_MB: '0.1' });
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'V1');
        // Empty playlist is rejected at save time (audit 1.65).
        let res = await eng.reqJson('PUT', '/api/playlist', { mediaIds: [] });
        assert.equal(res.status, 400);

        // Keep uploading until the quota refuses one (413).
        let got413 = null;
        for (let i = 0; i < 8 && !got413; i++) {
          const up = await uploadRaw(eng, fx.video640);
          if (up.status === 413) got413 = up.json;
          else assert.equal(up.status, 201, `upload ${i} → ${up.status}`);
        }
        assert.ok(got413, 'expected a quota 413');
        assert.equal(got413.error, 'quota_exceeded');

        // Delete: in the playlist → 409 in_playlist.
        res = await eng.reqJson('PUT', '/api/playlist', { mediaIds: [v1.id] });
        assert.equal(res.status, 200);
        res = await eng.req('DELETE', `/api/media/${v1.id}`);
        assert.equal(res.status, 409);
        assert.equal(res.json.error, 'in_playlist');
        // Remove from the playlist first, then delete works.
        const media = (await eng.req('GET', '/api/media')).json.media;
        const other = media.find((m) => m.id !== v1.id);
        assert.ok(other, 'need a second video to take v1\'s playlist place');
        res = await eng.reqJson('PUT', '/api/playlist', { mediaIds: [other.id] });
        assert.equal(res.status, 200);
        res = await eng.req('DELETE', `/api/media/${v1.id}`);
        assert.equal(res.status, 200);
        assert.ok(
          !fs.existsSync(path.join(eng.videoDir, v1.fileName)),
          'deleted file must be gone from disk'
        );
        assert.ok(
          !(await eng.req('GET', '/api/media')).json.media
            .some((m) => m.id === v1.id),
          'deleted entry must be gone from the library'
        );
        res = await eng.req('DELETE', `/api/media/${v1.id}`);
        assert.equal(res.status, 404);
        console.log('PASS: media delete (409 in_playlist, then 200 + file gone, then 404); quota 413; empty playlist 400');
      } finally {
        await eng.stop();
      }
    }

    // --- 4. Disk-full + oversize 413s, alerts with rate-limiting ------
    {
      const eng = await startEngine({
        DISK_FREE_MIN_MB: '999999999',
        ALERT_NTFY_TOPIC: 'test-topic',
        ALERT_NTFY_BASE_URL: mockBase,
        ALERT_WEBHOOK_URL: `${mockBase}/webhook`,
        ALERT_RATE_LIMIT_MS: '60000'
      });
      try {
        const before = ntfyPosts().length;
        let up = await uploadRaw(eng, fx.video1280);
        assert.equal(up.status, 413);
        assert.equal(up.json.error, 'disk_full');
        up = await uploadRaw(eng, fx.video1280);
        assert.equal(up.status, 413);
        await sleep(800);
        const diskAlerts = ntfyPosts()
          .slice(before)
          .filter((p) => {
            try {
              return JSON.parse(p.body).title.includes('Disk full');
            } catch {
              return false;
            }
          });
        assert.equal(
          diskAlerts.length, 1,
          `two disk-full refusals must produce exactly 1 alert, got ${diskAlerts.length}`
        );
        const alert = JSON.parse(diskAlerts[0].body);
        assert.equal(alert.severity, 'critical');
        assert.ok(alert.at);
        assert.ok(alert.message);
        assert.ok(
          webhookPosts().length >= 1,
          'the generic webhook must receive the alert too'
        );
        const st = await eng.req('GET', '/api/broadcast/status');
        assert.equal(st.json.alertsConfigured, true);
        console.log('PASS: disk-full 413 (twice) → exactly 1 critical alert via ntfy + webhook; alertsConfigured true');
      } finally {
        await eng.stop();
      }

      const eng2 = await startEngine({ MEDIA_MAX_UPLOAD_BYTES: '1024' });
      try {
        const up = await uploadRaw(eng2, fx.video1280);
        assert.equal(up.status, 413);
        assert.equal(up.json.error, 'upload_too_large');
        console.log('PASS: oversize upload → 413 upload_too_large (not 400)');
      } finally {
        await eng2.stop();
      }
    }

    // --- 5. Per-destination health: dead slave does not freeze the
    // healthy one -------------------------------------------------------
    {
      const eng = await startEngine({
        STUB_FIFO_FAIL: 'facebook',
        DEST_MAX_FAILURES: '2',
        DEST_REATTACH_MS: '3600000',
        ALERT_NTFY_TOPIC: 'test-topic',
        ALERT_NTFY_BASE_URL: mockBase,
        ALERT_WEBHOOK_URL: `${mockBase}/webhook`,
        ALERT_RATE_LIMIT_MS: '60000'
      });
      try {
        const a = await eng.uploadVideo(fx.video1280, 'A');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [a.id] });
        let res = await eng.reqJson('POST', '/api/broadcast/start', {});
        assert.equal(res.status, 200, JSON.stringify(res.json));
        await eng.waitForStatus('live');

        let st = null;
        const deadline = Date.now() + 30000;
        while (Date.now() < deadline) {
          st = (await eng.req('GET', '/api/broadcast/status')).json;
          const fb = st.destinations.find((d) => d.id === 'facebook');
          const yt = st.destinations.find((d) => d.id === 'youtube');
          if (st.status === 'live' && fb.state === 'dead' && yt.state === 'live') break;
          await sleep(250);
        }
        assert.equal(st.status, 'live', 'healthy destination keeps the broadcast live');
        const fb = st.destinations.find((d) => d.id === 'facebook');
        const yt = st.destinations.find((d) => d.id === 'youtube');
        assert.equal(fb.state, 'dead');
        assert.ok(
          fb.lastError && fb.lastError.includes('Connection refused'),
          `facebook lastError: ${fb.lastError}`
        );
        assert.equal(yt.state, 'live');
        assert.ok(yt.bytesSent > 0, 'youtube bytesSent must be > 0');
        assert.equal(st.allDestinationsLive, false);

        res = await eng.req('GET', '/api/broadcast/destinations');
        assert.equal(res.json.destinations.length, 2);
        assert.deepEqual(
          res.json.destinations.map((d) => d.id),
          ['facebook', 'youtube']
        );
        assert.equal(
          res.json.destinations.find((d) => d.id === 'facebook').state,
          'dead'
        );

        // The healthy destination keeps receiving after the detach.
        const ytBefore = yt.bytesSent;
        await sleep(1500);
        st = (await eng.req('GET', '/api/broadcast/status')).json;
        const ytAfter = st.destinations.find((d) => d.id === 'youtube');
        assert.ok(
          ytAfter.bytesSent > ytBefore,
          `youtube bytesSent must keep growing after detach (${ytBefore} → ${ytAfter.bytesSent})`
        );

        // The detach respawn excludes the dead destination and seeks.
        const loops = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'));
        assert.ok(loops.length >= 2, 'expected a detach respawn');
        const lastArgs = loops[loops.length - 1].args.join(' ');
        assert.ok(
          !lastArgs.includes('facebook.example.com'),
          'detached encode must not include facebook'
        );
        assert.ok(
          lastArgs.includes('youtube.example.com'),
          'detached encode must still include youtube'
        );
        assert.ok(
          lastArgs.includes('-ss'),
          'detached encode must resume at the current position'
        );

        await sleep(500);
        assert.ok(
          alertWithTitle('destination dead').length >= 1,
          'expected a destination_dead alert'
        );
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log('PASS: facebook dead → youtube stays live, bytesSent keeps growing, encode respawned without facebook (+ -ss); destination_dead alert fired');
      } finally {
        await eng.stop();
      }
    }

    // --- 6. Double-start race + stop during starting -------------------
    {
      mockMode = 'slow';
      const eng = await startEngine({
        YOUTUBE_OAUTH_CLIENT_ID: 'yt-client-id-TEST-11111111',
        YOUTUBE_OAUTH_CLIENT_SECRET: 'yt-client-secret-TEST-22222222',
        YOUTUBE_OAUTH_REFRESH_TOKEN: 'yt-refresh-token-TEST-33333333',
        YOUTUBE_API_BASE_URL: mockBase,
        YOUTUBE_OAUTH_TOKEN_URL: `${mockBase}/o/oauth2/token`
      });
      try {
        const m = await eng.uploadVideo(fx.video1280, 'M');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [m.id] });
        const [r1, r2] = await Promise.all([
          eng.reqJson('POST', '/api/broadcast/start', { privacy: 'private' }),
          eng.reqJson('POST', '/api/broadcast/start', { privacy: 'private' })
        ]);
        assert.deepEqual(
          [r1.status, r2.status].sort(), [200, 409],
          `concurrent starts → one 200, one 409 (got ${r1.status}, ${r2.status})`
        );
        await eng.waitForStatus('live');
        const loops = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'));
        assert.equal(
          loops.length, 1,
          'exactly one playlist child must exist after concurrent starts'
        );
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');

        // Stop while the privacy call is still pending → 409 starting.
        const startP = eng.reqJson('POST', '/api/broadcast/start', {
          privacy: 'private'
        });
        await sleep(300);
        const stopRes = await eng.reqJson('POST', '/api/broadcast/stop', {});
        assert.equal(stopRes.status, 409);
        assert.equal(stopRes.json.error, 'starting');
        const startRes = await startP;
        assert.equal(startRes.status, 200, 'the start must still succeed after the refused stop');
        await eng.waitForStatus('live');
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log('PASS: double-start race → one broadcast, no orphan; stop during starting → 409 {error:"starting"}');
      } finally {
        mockMode = 'success';
        await eng.stop();
      }
    }

    // --- 7. Exact-position breaking resume (manual stop) ---------------
    {
      const eng = await startEngine();
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'V1');
        const v2 = await eng.uploadVideo(fx.video640, 'V2');
        const v3 = await eng.uploadVideo(fx.video1280, 'V3');
        await eng.reqJson('PUT', '/api/playlist', {
          mediaIds: [v1.id, v2.id, v3.id]
        });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await sleep(2500);
        let res = await eng.reqJson('POST', '/api/breaking/start', {
          mediaIds: [v2.id],
          repeat: 1
        });
        assert.equal(res.status, 200, JSON.stringify(res.json));
        assert.ok(
          res.json.breaking.resumePosition,
          'resumePosition is set at breaking start'
        );
        const loopCount = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop')).length;
        await eng.waitForBreaking(true);
        res = await eng.reqJson('POST', '/api/breaking/stop', {});
        assert.equal(res.status, 200);
        await eng.waitForStatus('live');
        const loops = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'));
        assert.ok(
          loops.length > loopCount,
          'manual stop must respawn the playlist child'
        );
        const args = loops[loops.length - 1].args;
        const ssIdx = args.indexOf('-ss');
        assert.ok(ssIdx >= 0, 'manual stop must resume with -ss');
        const seek = Number(args[ssIdx + 1]);
        assert.ok(seek > 0 && seek < 6, `seek must be inside the 6s loop, got ${seek}`);
        res = await eng.req('GET', '/api/breaking/status');
        const rp = res.json.breaking.resumePosition;
        assert.ok(rp, 'resumePosition reported after stop');
        assert.ok([v1.id, v2.id, v3.id].includes(rp.mediaId));
        assert.ok(rp.offsetSec >= 0 && rp.offsetSec < 2);
        const itemStart = rp.mediaId === v1.id ? 0 : rp.mediaId === v2.id ? 2 : 4;
        assert.ok(
          Math.abs(seek - (itemStart + rp.offsetSec)) < 0.6,
          `seek ${seek} must match resumePosition ${JSON.stringify(rp)}`
        );
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log(`PASS: manual breaking stop resumes at the exact position (-ss ${seek}s, resumePosition ${rp.mediaId.slice(0, 8)}+${rp.offsetSec}s)`);
      } finally {
        await eng.stop();
      }
    }

    // --- 8. Orphan sweep covers the breaking child ---------------------
    // The stub cannot be swept (its cmdline is `node stub-ffmpeg.js`,
    // not the ffmpeg binary), so this engine runs the REAL ffmpeg
    // against the fake RTMP URLs — the sweep matches real ffmpeg
    // processes whose cmdline references the breaking list file.
    {
      const eng = await startEngine({ FFMPEG_PATH: 'ffmpeg' });
      try {
        const b1 = await eng.uploadVideo(fx.video1280, 'B1');
        const b2 = await eng.uploadVideo(fx.video640, 'B2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [b1.id, b2.id] });
        let res = await eng.reqJson('POST', '/api/broadcast/start', {});
        assert.equal(res.status, 200, JSON.stringify(res.json));
        await sleep(2000); // let the real playlist child spawn
        res = await eng.reqJson('POST', '/api/breaking/start', {
          mediaIds: [b2.id],
          repeat: 10
        });
        assert.equal(res.status, 200, JSON.stringify(res.json));
        await eng.waitForBreaking(true);
        // Find the breaking child via the breaking list file.
        const breakingList = path.join(eng.dir, 'data', 'ffmpeg-breaking.txt');
        let breakingPid = null;
        const deadline = Date.now() + 10000;
        while (Date.now() < deadline && !breakingPid) {
          try {
            const out = require('child_process').execFileSync(
              'pgrep', ['-af', breakingList], { encoding: 'utf8' }
            );
            const m = out.match(/^\s*(\d+)\s+ffmpeg\s/);
            if (m) breakingPid = Number(m[1]);
          } catch {}
          if (!breakingPid) await sleep(200);
        }
        assert.ok(breakingPid, 'expected a real breaking ffmpeg child');
        assert.ok(pidAlive(breakingPid), 'breaking child must be alive before the crash');
        // Crash the server mid-breaking; the restart must sweep the orphan.
        await eng.restart();
        assert.ok(
          await waitForPidDeath(breakingPid, 8000),
          'breaking orphan must be swept on restart'
        );
        console.log('PASS: orphan sweep kills the breaking child (FFMPEG_BREAKING_LIST) on restart');
      } finally {
        await eng.stop();
        try {
          require('child_process').execFileSync('pkill', ['-f', 'ffmpeg-breaking']);
        } catch {}
      }
    }

    // --- 9. Auto-resume from broadcast-state.json ----------------------
    {
      const eng = await startEngine({
        AUTO_RESUME_BACKOFF_MS: '200',
        AUTO_RESUME_MAX_ATTEMPTS: '3'
      });
      try {
        const r1 = await eng.uploadVideo(fx.video1280, 'R1');
        const r2 = await eng.uploadVideo(fx.video640, 'R2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [r1.id, r2.id] });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await sleep(1500);
        const stateFile = path.join(eng.dir, 'data', 'broadcast-state.json');
        const st = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        assert.equal(st.wasLive, true);
        assert.deepEqual(st.playlist, [r1.id, r2.id]);
        assert.ok(st.currentItemId);
        await eng.restart(); // SIGKILL + fresh boot in the same dir
        await eng.waitForStatus('live');
        const res = await eng.req('GET', '/api/broadcast/status');
        assert.equal(res.json.status, 'live');
        assert.equal(res.json.playlistCount, 2);
        const loops = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'));
        assert.ok(loops.length >= 2, 'expected a resumed child after restart');
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log('PASS: auto-resume after SIGKILL crash → broadcast live again from broadcast-state.json');
      } finally {
        await eng.stop();
      }
    }

    // --- 10. Auto-resume failure → error + alert -----------------------
    {
      const eng = await startEngine({
        AUTO_RESUME_BACKOFF_MS: '100',
        AUTO_RESUME_MAX_ATTEMPTS: '3',
        ALERT_NTFY_TOPIC: 'test-topic',
        ALERT_NTFY_BASE_URL: mockBase,
        ALERT_WEBHOOK_URL: `${mockBase}/webhook`,
        ALERT_RATE_LIMIT_MS: '60000'
      });
      try {
        const f1 = await eng.uploadVideo(fx.video1280, 'F1');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [f1.id] });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await eng.killServer('SIGKILL');
        fs.unlinkSync(path.join(eng.videoDir, f1.fileName));
        const alertsBefore = ntfyPosts().length;
        await eng.startAgain();
        let st = null;
        const deadline = Date.now() + 15000;
        while (Date.now() < deadline) {
          st = (await eng.req('GET', '/api/broadcast/status')).json;
          if (st.status === 'error') break;
          await sleep(250);
        }
        assert.equal(st.status, 'error');
        assert.ok(
          st.lastError && st.lastError.includes('Auto-resume'),
          `lastError: ${st.lastError}`
        );
        await sleep(800);
        const resumeAlerts = ntfyPosts()
          .slice(alertsBefore)
          .filter((p) => {
            try {
              return JSON.parse(p.body).title.includes('Auto-resume');
            } catch {
              return false;
            }
          });
        assert.ok(
          resumeAlerts.length >= 1,
          'expected an auto_resume_failed alert'
        );
        const stateFile = path.join(eng.dir, 'data', 'broadcast-state.json');
        const saved = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        assert.equal(
          saved.wasLive, false,
          'wasLive cleared after exhausted auto-resume'
        );
        console.log('PASS: auto-resume with missing media → error + alert, wasLive cleared');
      } finally {
        await eng.stop();
      }
    }

    // --- 11. Corrupt media.json → loud log + .bak recovery ------------
    {
      const eng = await startEngine();
      try {
        const c1 = await eng.uploadVideo(fx.video1280, 'C1');
        const mediaJsonPath = path.join(eng.dir, 'data', 'media.json');
        const goodContent = fs.readFileSync(mediaJsonPath, 'utf8');
        await eng.killServer('SIGKILL');
        fs.writeFileSync(mediaJsonPath, '{corrupt json,,,');
        fs.writeFileSync(`${mediaJsonPath}.bak`, goodContent);
        await eng.startAgain();
        let media = (await eng.req('GET', '/api/media')).json.media;
        assert.equal(media.length, 1);
        assert.equal(media[0].id, c1.id);

        await eng.killServer('SIGKILL');
        fs.unlinkSync(`${mediaJsonPath}.bak`);
        fs.writeFileSync(mediaJsonPath, '{corrupt again');
        await eng.startAgain();
        media = (await eng.req('GET', '/api/media')).json.media;
        assert.equal(media.length, 0);
        assert.ok(
          fs.existsSync(`${mediaJsonPath}.bak`),
          'corrupt file must be preserved as .bak'
        );
        assert.equal(
          fs.readFileSync(`${mediaJsonPath}.bak`, 'utf8'),
          '{corrupt again'
        );
        console.log('PASS: corrupt media.json recovers from .bak; without .bak it starts empty with the corrupt bytes preserved');
      } finally {
        await eng.stop();
      }
    }

    // --- 12. Live preview ----------------------------------------------
    {
      const eng = await startEngine();
      try {
        const p1 = await eng.uploadVideo(fx.video1280, 'P1');
        const p2 = await eng.uploadVideo(fx.video640, 'P2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [p1.id, p2.id] });

        let pr = await fetch(`${eng.base}/api/broadcast/preview`, {
          headers: { Authorization: `Bearer ${eng.readonlyToken}` }
        });
        assert.equal(pr.status, 200, 'readonly token may fetch the preview');
        assert.ok(pr.headers.get('content-type').includes('image/jpeg'));
        assert.ok(pr.headers.get('x-preview-at'));
        assert.equal(pr.headers.get('x-preview-state'), 'idle');
        let buf = Buffer.from(await pr.arrayBuffer());
        assert.equal(buf[0], 0xff);
        assert.equal(buf[1], 0xd8);
        const at1 = pr.headers.get('x-preview-at');
        pr = await fetch(`${eng.base}/api/broadcast/preview`, {
          headers: { Authorization: `Bearer ${eng.token}` }
        });
        assert.equal(
          pr.headers.get('x-preview-at'), at1,
          'preview is cached for 5s'
        );

        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await sleep(6000); // let the 5s cache expire
        pr = await fetch(`${eng.base}/api/broadcast/preview`, {
          headers: { Authorization: `Bearer ${eng.token}` }
        });
        assert.equal(pr.status, 200);
        assert.equal(pr.headers.get('x-preview-state'), 'live');
        assert.notEqual(pr.headers.get('x-preview-at'), at1);
        buf = Buffer.from(await pr.arrayBuffer());
        assert.equal(buf[0], 0xff);
        assert.equal(buf[1], 0xd8);

        pr = await fetch(`${eng.base}/api/broadcast/preview`);
        assert.equal(pr.status, 401);
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        console.log('PASS: preview returns real JPEGs (idle + live, cached 5s, readonly OK, no token 401)');
      } finally {
        await eng.stop();
      }

      const eng2 = await startEngine();
      try {
        const pr = await fetch(`${eng2.base}/api/broadcast/preview`, {
          headers: { Authorization: `Bearer ${eng2.token}` }
        });
        assert.equal(pr.status, 503);
        assert.equal((await pr.json()).error, 'No preview frame available');
        console.log('PASS: preview with no playlist → 503 JSON error, never a fake frame');
      } finally {
        await eng2.stop();
      }
    }

    // --- 13. Honest /health --------------------------------------------
    {
      const eng = await startEngine({
        RATE_LIMIT_HEALTH_MAX: '8',
        RATE_LIMIT_HEALTH_WINDOW_MS: '60000'
      });
      try {
        let h = await fetch(`${eng.base}/health`);
        assert.equal(h.status, 200);
        let hj = await h.json();
        assert.equal(hj.broadcastState, 'offline');
        assert.equal(hj.status, 'available');

        const h1 = await eng.uploadVideo(fx.video1280, 'H1');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [h1.id] });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        hj = await (await fetch(`${eng.base}/health`)).json();
        assert.equal(hj.broadcastState, 'live');

        const loopPid = eng.stubInvocations()
          .filter((i) => i.args.includes('-stream_loop'))
          .pop().pid;
        process.kill(loopPid, 'SIGKILL');
        let lastHealth = null;
        const deadline = Date.now() + 15000;
        while (Date.now() < deadline) {
          lastHealth = await (await fetch(`${eng.base}/health`)).json();
          if (lastHealth.broadcastState === 'error') break;
          await sleep(250);
        }
        assert.equal(
          lastHealth.broadcastState, 'error',
          'health must report error when the broadcast dies'
        );

        let saw429 = false;
        for (let i = 0; i < 15; i++) {
          const r = await fetch(`${eng.base}/health`);
          if (r.status === 429) { saw429 = true; break; }
        }
        assert.ok(saw429, 'expected /health to rate-limit with 429');
        console.log('PASS: /health reports broadcastState honestly (offline/live/error) and rate-limits');
      } finally {
        await eng.stop();
      }
    }

    console.log('v102.test.js: ALL PASS');
  } finally {
    mock.close();
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
    try {
      require('child_process').execFileSync('pkill', ['-f', 'stub-ffmpeg']);
    } catch {}
  }
}

main().catch((error) => {
  console.error('FAIL:', error);
  process.exit(1);
});
