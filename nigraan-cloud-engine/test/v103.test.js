// v1.0.3 server tests (contract §6): breaking persistence round-trip,
// export/import round-trip, checksum gate, clock-skew guard (unit +
// integration), R2 sync with a mock S3 client, heartbeat client.
// Run: node test/v103.test.js — exits non-zero on any failure.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { startEngine, makeFixtures, sleep, assert } = require('./harness');
const { checkClockSkew } = require('../clock');
const { createR2Sync, verifyFile, computeSha256 } = require('../r2_sync');
const { createHeartbeatClient } = require('../heartbeat');

// Mock S3 client (in-memory bucket) for the R2 tests. Commands are
// AWS SDK v3 command objects; the mock reads cmd.input.
class MockS3 {
  constructor() { this.store = new Map(); }
  async send(cmd) {
    const name = cmd.constructor.name;
    const input = cmd.input || {};
    if (name === 'PutObjectCommand') {
      let buf;
      if (Buffer.isBuffer(input.Body)) buf = input.Body;
      else if (typeof input.Body === 'string') buf = Buffer.from(input.Body);
      else {
        const chunks = [];
        for await (const chunk of input.Body) chunks.push(chunk);
        buf = Buffer.concat(chunks);
      }
      this.store.set(input.Key, buf);
      return {};
    }
    if (name === 'GetObjectCommand') {
      if (!this.store.has(input.Key)) {
        const err = new Error('The specified key does not exist.');
        err.name = 'NoSuchKey';
        throw err;
      }
      const buf = this.store.get(input.Key);
      return { Body: { transformToByteArray: async () => buf } };
    }
    if (name === 'DeleteObjectCommand') {
      this.store.delete(input.Key);
      return {};
    }
    throw new Error(`unexpected command ${name}`);
  }
}

function skewedTimeServer(offsetSec) {
  const server = http.createServer((req, res) => {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({
      dateTime: new Date(Date.now() + offsetSec * 1000).toISOString()
    }));
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => resolve({
      server,
      url: `http://127.0.0.1:${server.address().port}/time`
    }));
  });
}

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-v103-'));
  const fx = makeFixtures(tmp);

  try {
    // --- 1. Clock-skew guard, unit level ------------------------------
    {
      const skewedFetch = async () => ({
        ok: true,
        text: async () => JSON.stringify({
          dateTime: new Date(Date.now() + 10000).toISOString()
        })
      });
      let r = await checkClockSkew({
        nowMs: Date.now(), fetchFn: skewedFetch,
        url: 'https://timeapi.io/api/Time/current/zone?timeZone=UTC'
      });
      assert.equal(r.ok, true);
      assert.equal(r.blocked, true, '10s skew must block');
      assert.ok(Math.abs(r.skewSec + 10) < 1, `skewSec ≈ -10, got ${r.skewSec}`);

      const syncedFetch = async () => ({
        ok: true,
        text: async () => JSON.stringify({
          dateTime: new Date().toISOString()
        })
      });
      r = await checkClockSkew({
        nowMs: Date.now(), fetchFn: syncedFetch,
        url: 'https://timeapi.io/api/Time/current/zone?timeZone=UTC'
      });
      assert.equal(r.blocked, false, 'in-sync clock must not block');

      const deadFetch = async () => { throw new Error('network down'); };
      r = await checkClockSkew({ fetchFn: deadFetch, urls: ['https://timeapi.io/x'] });
      assert.equal(r.ok, false);
      assert.equal(r.blocked, false, 'unreachable source must not block (unknown skew)');
      console.log('PASS: clock-skew unit — 10s skew blocks, in-sync passes, unreachable source is unknown (not blocking)');
    }

    // --- 2. Clock-skew guard, engine integration (skewed source) -----
    {
      const { server: skewServer, url } = await skewedTimeServer(10);
      try {
        const eng = await startEngine({ CLOCK_TIME_URL: url });
        try {
          const h = await (await fetch(`${eng.base}/health`)).json();
          assert.equal(h.clockSkew.status, 'blocked', `health clockSkew: ${JSON.stringify(h.clockSkew)}`);
          assert.ok(Math.abs(h.clockSkew.skewSec + 10) < 2);
          const m = await eng.uploadVideo(fx.video1280, 'S1');
          await eng.reqJson('PUT', '/api/playlist', { mediaIds: [m.id] });
          const start = await eng.reqJson('POST', '/api/broadcast/start', {});
          assert.equal(start.status, 503, `skewed clock start → 503, got ${start.status}`);
          assert.equal(start.json.error, 'clock_skew');
          console.log('PASS: clock-skew integration — /health blocked, broadcast start refused 503 clock_skew');
        } finally {
          await eng.stop();
        }
      } finally {
        skewServer.close();
      }
    }

    // --- 3. Breaking persistence round-trip (crash mid-breaking) -----
    {
      const eng = await startEngine({ AUTO_RESUME_BACKOFF_MS: '200' });
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'V1');
        const v2 = await eng.uploadVideo(fx.video640, 'V2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [v1.id, v2.id] });
        await eng.reqJson('PUT', '/api/graphics', { breaking: 'BREAKING TEST' });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await sleep(1500);
        const br = await eng.reqJson('POST', '/api/breaking/start', {
          mediaIds: [v2.id], repeat: 10
        });
        assert.equal(br.status, 200, JSON.stringify(br.json));
        await eng.waitForBreaking(true);
        // Persisted on disk while breaking is active.
        const stateFile = path.join(eng.dir, 'data', 'broadcast-state.json');
        const saved = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        assert.equal(saved.breaking.active, true, 'breaking must be persisted active');
        assert.deepEqual(saved.breaking.mediaIds, [v2.id]);
        assert.equal(saved.breaking.repeat, 10);
        assert.ok(saved.breaking.resumePosition, 'resumePosition persisted');
        assert.ok(saved.breaking.resumePosition.mediaId, 'resumePosition.mediaId persisted');
        assert.equal(saved.breaking.headline, 'BREAKING TEST');
        // Crash mid-breaking; the restart must resume the BREAKING
        // run, not silently drop it (playlist keeps playing under it).
        await eng.restart();
        await eng.waitForStatus('live');
        const resumed = await eng.waitForBreaking(true, 20000);
        assert.equal(resumed.active, true);
        assert.deepEqual(resumed.mediaIds, [v2.id]);
        assert.equal(resumed.repeat, 10);
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        const after = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        assert.equal(after.breaking.active, false, 'breaking persisted inactive after stop');
        console.log('PASS: breaking persistence — crash mid-breaking → breaking still active after restart (same clip, repeat 10)');
      } finally {
        await eng.stop();
      }
    }

    // --- 4. Export / import round-trip -------------------------------
    {
      const eng = await startEngine();
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'E1');
        const v2 = await eng.uploadVideo(fx.video640, 'E2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [v1.id, v2.id] });
        await eng.reqJson('PUT', '/api/graphics', { ticker: 'EXPORT TICKER' });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        // Import refused while live.
        let res = await eng.reqJson('POST', '/api/state/import', { version: 1 });
        assert.equal(res.status, 409, 'import while live → 409');
        // Export (operator only; readonly gets 403).
        res = await eng.reqWith(eng.readonlyToken, 'GET', '/api/state/export');
        assert.equal(res.status, 403, 'readonly export → 403');
        const exported = await eng.req('GET', '/api/state/export');
        assert.equal(exported.status, 200);
        assert.equal(exported.json.version, 1);
        assert.equal(exported.json.media.length, 2);
        assert.equal(exported.json.playlist.length, 2);
        assert.equal(exported.json.graphics.ticker, 'EXPORT TICKER');
        assert.equal(exported.json.broadcastState.wasLive, true);
        assert.ok(exported.json.broadcastState.currentItemId);
        assert.ok(!JSON.stringify(exported.json).includes(eng.token), 'export must never contain secrets');
        const doc = exported.json;
        // Stop, wipe the state files, import, verify everything back.
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        await eng.killServer('SIGKILL');
        for (const f of ['media.json', 'playlist.json', 'broadcast-state.json']) {
          fs.unlinkSync(path.join(eng.dir, 'data', f));
        }
        fs.writeFileSync(path.join(eng.graphicsDir, 'ticker.txt'), 'WIPED');
        await eng.startAgain();
        let media = (await eng.req('GET', '/api/media')).json.media;
        assert.equal(media.length, 0, 'state wiped before import');
        res = await eng.reqJson('POST', '/api/state/import', doc);
        assert.equal(res.status, 200, JSON.stringify(res.json));
        media = (await eng.req('GET', '/api/media')).json.media;
        assert.equal(media.length, 2);
        const pl = (await eng.req('GET', '/api/playlist')).json.playlist;
        assert.deepEqual(pl.map((i) => i.id), [v1.id, v2.id]);
        const g = (await eng.req('GET', '/api/graphics')).json.graphics;
        assert.equal(g.ticker, 'EXPORT TICKER');
        const stateFile = path.join(eng.dir, 'data', 'broadcast-state.json');
        const restored = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        assert.equal(restored.wasLive, true);
        assert.equal(restored.currentItemId, doc.broadcastState.currentItemId);
        // Bad version rejected.
        res = await eng.reqJson('POST', '/api/state/import', { ...doc, version: 99 });
        assert.equal(res.status, 400);
        console.log('PASS: export/import round-trip — wipe data/ → import → media, playlist, graphics and broadcast position restored; 409 while live, 403 readonly, 400 bad version');
      } finally {
        await eng.stop();
      }
    }

    // --- 5. Checksum gate + upload hashing ---------------------------
    {
      const eng = await startEngine();
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'C1');
        assert.ok(v1.sha256, 'upload must store sha256');
        assert.equal(v1.r2Synced, false, 'no R2 configured → r2Synced false (honest local-only)');
        assert.ok(v1.r2Key && v1.r2Key.startsWith('videos/'), `r2Key: ${v1.r2Key}`);
        const listed = (await eng.req('GET', '/api/media')).json.media;
        assert.equal(listed[0].sha256, v1.sha256);
        const r2 = await eng.req('GET', '/api/r2/status');
        assert.equal(r2.json.r2.configured, false);
        assert.equal(r2.json.r2.bucket, 'nigraan-broadcasting-media');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [v1.id] });
        await eng.reqJson('POST', '/api/broadcast/start', {});
        await eng.waitForStatus('live');
        await eng.reqJson('POST', '/api/broadcast/stop', {});
        await eng.waitForStatus('offline');
        // Corrupt the cached file; the next start must refuse it.
        await eng.killServer('SIGKILL');
        const filePath = path.join(eng.videoDir, v1.fileName);
        const buf = fs.readFileSync(filePath);
        buf[Math.floor(buf.length / 2)] ^= 0xff;
        fs.writeFileSync(filePath, buf);
        await eng.startAgain();
        const start = await eng.reqJson('POST', '/api/broadcast/start', {});
        assert.equal(start.status, 400, `corrupt cache start → 400, got ${start.status}`);
        assert.ok(
          (start.json.message || '').includes('checksum'),
          `message must name the checksum gate: ${JSON.stringify(start.json)}`
        );
        console.log('PASS: checksum gate — upload hashed (sha256 + r2Key, r2Synced false local-only); corrupt cache file refused at start');
      } finally {
        await eng.stop();
      }
    }

    // --- 6. Retention endpoint ----------------------------------------
    {
      const eng = await startEngine();
      try {
        const v1 = await eng.uploadVideo(fx.video1280, 'R1');
        const v2 = await eng.uploadVideo(fx.video640, 'R2');
        await eng.reqJson('PUT', '/api/playlist', { mediaIds: [v1.id] });
        // v1 is in the playlist → must be skipped, never deleted.
        // v2 is old (backdate its record) → deleted.
        await eng.killServer('SIGKILL');
        const mediaPath = path.join(eng.dir, 'data', 'media.json');
        const media = JSON.parse(fs.readFileSync(mediaPath, 'utf8'));
        const old = new Date(Date.now() - 10 * 24 * 60 * 60 * 1000).toISOString();
        media.find((m) => m.id === v1.id).uploadedAt = old;
        media.find((m) => m.id === v2.id).uploadedAt = old;
        fs.writeFileSync(mediaPath, JSON.stringify(media, null, 2));
        await eng.startAgain();
        const res = await eng.reqJson('POST', '/api/media/retention', { days: 5 });
        assert.equal(res.status, 200, JSON.stringify(res.json));
        assert.deepEqual(res.json.deleted, [v2.id]);
        assert.equal(res.json.skipped[0].id, v1.id);
        assert.equal(res.json.skipped[0].reason, 'in_playlist');
        assert.ok(!fs.existsSync(path.join(eng.videoDir, v2.fileName)), 'retention must delete the file');
        assert.ok(fs.existsSync(path.join(eng.videoDir, v1.fileName)), 'playlist file must survive retention');
        const bad = await eng.reqJson('POST', '/api/media/retention', { days: 0 });
        assert.equal(bad.status, 400);
        console.log('PASS: retention — old media deleted, playlist media skipped (in_playlist), bad days 400');
      } finally {
        await eng.stop();
      }
    }

    // --- 7. R2 sync with a mock S3 client -----------------------------
    {
      const mock = new MockS3();
      const env = {
        R2_ACCOUNT_ID: 'test-account',
        R2_ACCESS_KEY_ID: 'test-key',
        R2_SECRET_ACCESS_KEY: 'test-secret',
        R2_BUCKET: 'nigraan-broadcasting-media'
      };
      const r2 = createR2Sync({ env, client: mock });
      assert.equal(r2.configured, true);
      assert.equal(r2.config.endpoint, 'https://test-account.r2.cloudflarestorage.com');

      // Empty bucket → empty manifest.
      let m = await r2.fetchManifest();
      assert.equal(m.ok, true);
      assert.deepEqual(m.manifest, []);

      // Upload a media file to R2, then publish a manifest for it.
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-r2-'));
      const filePath = path.join(dir, 'clip.mp4');
      fs.copyFileSync(fx.video1280, filePath);
      const sha = computeSha256(filePath);
      const item = { id: 'media-1', fileName: 'clip.mp4', size: fs.statSync(filePath).size, uploadedAt: new Date().toISOString() };
      const up = await r2.uploadMedia(item, filePath);
      assert.equal(up.ok, true);
      assert.equal(up.key, 'videos/media-1.mp4');
      assert.ok(mock.store.has('videos/media-1.mp4'));
      const manifest = [{ key: 'videos/media-1.mp4', mediaId: 'media-1', size: item.size, sha256: sha, updatedAt: item.uploadedAt }];
      const put = await r2.putManifest(manifest);
      assert.equal(put.ok, true);
      m = await r2.fetchManifest();
      assert.equal(m.manifest.length, 1);

      // Fresh engine, empty disk: sync downloads + verifies the file.
      const cacheDir = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-r2cache-'));
      let synced = await r2.syncFromManifest(m.manifest, { videoDir: cacheDir });
      assert.deepEqual(synced.downloaded, ['media-1']);
      const cached = path.join(cacheDir, 'media-1.mp4');
      assert.ok(fs.existsSync(cached));
      assert.equal(verifyFile(cached, { sha256: sha, size: item.size }), true);
      // Second sync: already verified → skipped, nothing re-downloaded.
      synced = await r2.syncFromManifest(m.manifest, { videoDir: cacheDir });
      assert.deepEqual(synced.skipped, ['media-1']);
      assert.deepEqual(synced.downloaded, []);
      // Corrupt the cache: the next sync re-fetches it, never plays it.
      const buf = fs.readFileSync(cached);
      buf[10] ^= 0xff;
      fs.writeFileSync(cached, buf);
      assert.equal(verifyFile(cached, { sha256: sha, size: item.size }), false, 'corrupt cache must fail verification');
      synced = await r2.syncFromManifest(m.manifest, { videoDir: cacheDir });
      assert.deepEqual(synced.downloaded, ['media-1']);
      assert.equal(verifyFile(cached, { sha256: sha, size: item.size }), true, 're-fetched file must verify');
      // Unconfigured R2 → local-only, never throws.
      const off = createR2Sync({ env: {} });
      assert.equal(off.configured, false);
      const offSync = await off.syncFromManifest(m.manifest, { videoDir: cacheDir });
      assert.deepEqual(offSync, { downloaded: [], skipped: [], failed: [] });
      console.log('PASS: R2 sync (mock) — manifest round-trip, fresh-disk download, verified skip, corrupt cache re-fetched, unconfigured = local-only');
    }

    // --- 8. Heartbeat client ------------------------------------------
    {
      const calls = [];
      const fetchFn = async (url, opts) => {
        calls.push({ url, body: JSON.parse(opts.body) });
        if (url.endsWith('/register')) {
          return { ok: true, json: async () => ({ ok: true, serverId: 'primary-1' }) };
        }
        return { ok: true, json: async () => ({ term: 7, isLeader: true, leaseExpiresAt: new Date(Date.now() + 30000).toISOString() }) };
      };
      const hb = createHeartbeatClient({
        conductorUrl: 'https://conductor.example.workers.dev',
        serverId: 'primary-1',
        role: 'primary',
        registerSecret: 'reg-secret',
        fetchFn,
        getStatus: () => ({ broadcastStatus: 'live', engineVersion: '1.0.3' })
      });
      assert.equal(hb.enabled, true);
      const started = await hb.start();
      assert.equal(started.ok, true);
      assert.equal(hb.registered, true);
      assert.equal(hb.lastResult.isLeader, true);
      assert.equal(hb.lastResult.term, 7);
      assert.equal(calls.length, 2, 'register + one heartbeat');
      assert.equal(calls[1].body.serverId, 'primary-1');
      assert.equal(calls[1].body.broadcastStatus, 'live');
      hb.stop();
      // Stale term: conductor moved to term 5 while the engine was
      // away — the client adopts the term and retries once.
      let calls2 = 0;
      const fetchFn2 = async (url, opts) => {
        calls2 += 1;
        if (url.endsWith('/register')) {
          return { ok: true, json: async () => ({ ok: true, serverId: 'primary-1' }) };
        }
        if (calls2 === 2) {
          return { ok: false, status: 409, json: async () => ({ ok: false, error: 'stale_term', term: 5 }) };
        }
        return { ok: true, json: async () => ({ term: 5, isLeader: false, leaseExpiresAt: new Date().toISOString() }) };
      };
      const hb2 = createHeartbeatClient({
        conductorUrl: 'https://conductor.example.workers.dev',
        serverId: 'primary-1',
        role: 'primary',
        registerSecret: 'reg-secret',
        fetchFn: fetchFn2,
        getStatus: () => ({ broadcastStatus: 'live' })
      });
      await hb2.register();
      const r2 = await hb2.heartbeatOnce();
      assert.equal(r2.ok, true, 'heartbeat must succeed after adopting the new term');
      assert.equal(r2.term, 5);
      assert.equal(calls2, 3, 'register + rejected heartbeat + retried heartbeat');
      hb2.stop();
      const off = createHeartbeatClient({ fetchFn });
      assert.equal(off.enabled, false, 'no conductor URL/secret → disabled');
      console.log('PASS: heartbeat client — register + heartbeat round-trip, disabled when unconfigured');
    }

    console.log('v103.test.js: ALL PASS');
  } finally {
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
