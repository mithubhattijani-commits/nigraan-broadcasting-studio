// Privacy tests (contract §10.2, privacy.test.js).
// The YouTube Live Streaming API is mocked by a local HTTP server in
// this process (mockMode switches its behaviour); no real Google
// account or network access is involved.
// Run: node test/privacy.test.js — exits non-zero on any failure.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { spawn } = require('child_process');
const { startEngine, makeFixtures, sleep, assert } = require('./harness');

const NOT_CONFIGURED =
  "YouTube privacy not configured — the stream is live with YouTube's default visibility. Set the YouTube OAuth tokens in the server .env to enable privacy control.";
const API_ERROR =
  "YouTube privacy could not be set — the stream is live with YouTube's default visibility. Check the server logs.";
const NOT_FOUND =
  "YouTube privacy could not be set — no matching live stream found. The stream is live with YouTube's default visibility.";

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-privacy-'));
  const fx = makeFixtures(tmp);

  // --- Mock YouTube API ------------------------------------------------
  let mockMode = 'success'; // success | token-fail | no-stream | privacy-mismatch
  const mock = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => {
      res.setHeader('Content-Type', 'application/json');
      if (url.pathname === '/o/oauth2/token' && req.method === 'POST') {
        if (mockMode === 'token-fail') {
          res.statusCode = 400;
          return res.end(JSON.stringify({ error: 'invalid_grant' }));
        }
        return res.end(JSON.stringify({
          access_token: 'mock-access-token',
          token_type: 'Bearer',
          expires_in: 3600
        }));
      }
      if (url.pathname === '/youtube/v3/liveStreams' && req.method === 'GET') {
        if (mockMode === 'no-stream') {
          return res.end(JSON.stringify({ items: [] }));
        }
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
          status: {
            privacyStatus: mockMode === 'privacy-mismatch' ? 'public' : requested
          }
        }));
      }
      if (url.pathname === '/youtube/v3/liveBroadcasts/bind' && req.method === 'POST') {
        return res.end(JSON.stringify({
          id: 'mock-broadcast-id',
          contentDetails: { boundStreamId: 'mock-stream-id' }
        }));
      }
      res.statusCode = 404;
      res.end(JSON.stringify({ error: 'not found' }));
    });
  });
  await new Promise((resolve) => mock.listen(0, '127.0.0.1', resolve));
  const mockPort = mock.address().port;
  const mockBase = `http://127.0.0.1:${mockPort}`;

  // Engine WITHOUT YouTube tokens (server A).
  const engA = await startEngine();
  // Engine WITH YouTube tokens pointed at the mock (server B).
  const engB = await startEngine({
    YOUTUBE_OAUTH_CLIENT_ID: 'yt-client-id-TEST-11111111',
    YOUTUBE_OAUTH_CLIENT_SECRET: 'yt-client-secret-TEST-22222222',
    YOUTUBE_OAUTH_REFRESH_TOKEN: 'yt-refresh-token-TEST-33333333',
    FACEBOOK_PAGE_ID: 'fb-page-id-TEST-44444444',
    FACEBOOK_PAGE_ACCESS_TOKEN: 'fb-page-token-TEST-55555555',
    YOUTUBE_API_BASE_URL: mockBase,
    YOUTUBE_OAUTH_TOKEN_URL: `${mockBase}/o/oauth2/token`
  });

  async function prepareBroadcast(eng) {
    const media = await eng.uploadVideo(fx.video1280, 'News 1');
    const res = await eng.reqJson('PUT', '/api/playlist', { mediaIds: [media.id] });
    assert.equal(res.status, 200, JSON.stringify(res.json));
  }

  try {
    // --- No tokens: stream starts, privacy NOT applied -----------------
    await prepareBroadcast(engA);
    let res = await engA.reqJson('POST', '/api/broadcast/start', { privacy: 'unlisted' });
    assert.equal(res.status, 200, JSON.stringify(res.json));
    assert.equal(res.json.privacyApplied, false);
    assert.equal(res.json.privacyMessage, NOT_CONFIGURED);
    assert.deepEqual(res.json.privacyDetails, {
      youtube: { applied: false, reason: 'tokens_not_configured' },
      facebook: { applied: false, reason: 'not_supported_via_rtmp' }
    });
    assert.equal(res.json.status, 'starting');
    await engA.waitForStatus('live');
    res = await engA.reqJson('POST', '/api/broadcast/stop', {});
    assert.equal(res.status, 200);
    await engA.waitForStatus('offline');
    console.log('PASS: no tokens → stream starts, privacyApplied false, exact not-configured message');

    // --- Invalid privacy value -----------------------------------------
    res = await engA.reqJson('POST', '/api/broadcast/start', { privacy: 'bogus' });
    assert.equal(res.status, 400);
    assert.equal(res.json.message, 'privacy must be one of: public, unlisted, private');
    console.log('PASS: privacy "bogus" → 400 with exact message');

    // --- public + no tokens = false (deliberate asymmetry, §4.4) -------
    res = await engA.reqJson('POST', '/api/broadcast/start', { privacy: 'public' });
    assert.equal(res.status, 200);
    assert.equal(res.json.privacyApplied, false);
    assert.equal(res.json.privacyMessage, NOT_CONFIGURED);
    res = await engA.reqJson('POST', '/api/broadcast/stop', {});
    await engA.waitForStatus('offline');
    console.log('PASS: public + no tokens → privacyApplied false (not claimed)');

    // --- Mocked YouTube success → applied -------------------------------
    await prepareBroadcast(engB);
    mockMode = 'success';
    res = await engB.reqJson('POST', '/api/broadcast/start', { privacy: 'private' });
    assert.equal(res.status, 200, JSON.stringify(res.json));
    assert.equal(res.json.privacyApplied, true);
    assert.equal(
      res.json.privacyMessage,
      "Privacy set to private on YouTube. Facebook streams use the Page's default audience."
    );
    assert.deepEqual(res.json.privacyDetails, {
      youtube: { applied: true, reason: 'applied' },
      facebook: { applied: false, reason: 'not_supported_via_rtmp' }
    });
    await engB.waitForStatus('live');
    res = await engB.reqJson('POST', '/api/broadcast/stop', {});
    await engB.waitForStatus('offline');
    console.log('PASS: mocked YouTube success → privacyApplied true, exact applied message');

    // --- Mocked YouTube API failure → stream still starts --------------
    mockMode = 'token-fail';
    res = await engB.reqJson('POST', '/api/broadcast/start', { privacy: 'private' });
    assert.equal(res.status, 200, JSON.stringify(res.json));
    assert.equal(res.json.privacyApplied, false);
    assert.equal(res.json.privacyMessage, API_ERROR);
    assert.equal(res.json.privacyDetails.youtube.reason, 'api_error');
    // No token value may leak into the response.
    assert.ok(!JSON.stringify(res.json).includes('yt-refresh-token-TEST-33333333'));
    assert.ok(!JSON.stringify(res.json).includes('yt-client-secret-TEST-22222222'));
    await engB.waitForStatus('live');
    res = await engB.reqJson('POST', '/api/broadcast/stop', {});
    await engB.waitForStatus('offline');
    console.log('PASS: mocked YouTube failure → stream still starts, privacyApplied false, exact api-error message');

    // --- No matching live stream → broadcast_not_found ------------------
    mockMode = 'no-stream';
    res = await engB.reqJson('POST', '/api/broadcast/start', { privacy: 'unlisted' });
    assert.equal(res.status, 200);
    assert.equal(res.json.privacyApplied, false);
    assert.equal(res.json.privacyMessage, NOT_FOUND);
    assert.equal(res.json.privacyDetails.youtube.reason, 'broadcast_not_found');
    res = await engB.reqJson('POST', '/api/broadcast/stop', {});
    await engB.waitForStatus('offline');
    console.log('PASS: no matching stream → broadcast_not_found, exact message');

    // --- Privacy mismatch on insert → api_error -------------------------
    mockMode = 'privacy-mismatch';
    res = await engB.reqJson('POST', '/api/broadcast/start', { privacy: 'private' });
    assert.equal(res.status, 200);
    assert.equal(res.json.privacyApplied, false);
    assert.equal(res.json.privacyMessage, API_ERROR);
    res = await engB.reqJson('POST', '/api/broadcast/stop', {});
    await engB.waitForStatus('offline');
    console.log('PASS: insert returns wrong privacyStatus → api_error, not applied');

    // --- Scrubber redacts all five §4.5 tokens -------------------------
    const scrubCheck = `
      const { scrubSecrets } = require(${JSON.stringify(engB.dir + '/server.js')});
      const line = 'ffmpeg: [fifo] Error opening rtmps://youtube.example.com/live/ytstreamkey1 and token yt-refresh-token-TEST-33333333 secret yt-client-secret-TEST-22222222 id yt-client-id-TEST-11111111 page fb-page-id-TEST-44444444 pageToken fb-page-token-TEST-55555555';
      const out = scrubSecrets(line);
      const assert = require('node:assert/strict');
      for (const secret of ['yt-refresh-token-TEST-33333333', 'yt-client-secret-TEST-22222222', 'yt-client-id-TEST-11111111', 'fb-page-id-TEST-44444444', 'fb-page-token-TEST-55555555', 'ytstreamkey1', 'youtube.example.com']) {
        assert.ok(!out.includes(secret), 'leaked: ' + secret);
      }
      assert.ok(out.includes('[REDACTED]'));
      console.log('scrub-ok');
      process.exit(0);
    `;
    const scrubResult = await new Promise((resolve, reject) => {
      const proc = spawn('node', ['-e', scrubCheck], {
        env: {
          ...process.env,
          PORT: '31999',
          API_TOKEN_OPERATOR: 'a'.repeat(64),
          API_TOKEN_READONLY: 'b'.repeat(64),
          GRAPHICS_FONT_PATH: '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf',
          YOUTUBE_OAUTH_CLIENT_ID: 'yt-client-id-TEST-11111111',
          YOUTUBE_OAUTH_CLIENT_SECRET: 'yt-client-secret-TEST-22222222',
          YOUTUBE_OAUTH_REFRESH_TOKEN: 'yt-refresh-token-TEST-33333333',
          FACEBOOK_PAGE_ID: 'fb-page-id-TEST-44444444',
          FACEBOOK_PAGE_ACCESS_TOKEN: 'fb-page-token-TEST-55555555',
          FACEBOOK_RTMPS_URL: 'rtmps://facebook.example.com/live/fbstreamkey1',
          YOUTUBE_RTMPS_URL: 'rtmps://youtube.example.com/live/ytstreamkey1'
        }
      });
      let out = '';
      let err = '';
      proc.stdout.on('data', (d) => { out += d; });
      proc.stderr.on('data', (d) => { err += d; });
      proc.on('close', (code) => resolve({ code, out, err }));
      proc.on('error', reject);
    });
    assert.equal(scrubResult.code, 0, `scrub check failed: ${scrubResult.out} ${scrubResult.err}`);
    assert.ok(scrubResult.out.includes('scrub-ok'));
    console.log('PASS: scrubber redacts all five privacy tokens + stream URL/key');

    console.log('privacy.test.js: ALL PASS');
  } finally {
    await engA.stop();
    await engB.stop();
    mock.close();
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
  }
}

main().catch((error) => {
  console.error('FAIL:', error);
  process.exit(1);
});
