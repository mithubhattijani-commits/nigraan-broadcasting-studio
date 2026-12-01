// YouTube privacy via the YouTube Live Streaming API (Data API v3).
// v1.0.1 contract §4.3. No OAuth consent flow, no callback server —
// the refresh token arrives in the server .env at deploy time.
//
// Flow: mint an access token from the refresh token, find the live
// stream whose ingest stream-name equals the last path segment of
// YOUTUBE_RTMPS_URL, create the broadcast with the requested privacy
// (liveBroadcasts.insert) and bind it to that stream
// (liveBroadcasts.bind) — all BEFORE FFmpeg spawns, so the broadcast
// exists with the right privacy when the RTMP push arrives.
//
// Returns { applied, reason } where reason is one of:
//   'applied' | 'tokens_not_configured' | 'api_error' |
//   'broadcast_not_found'.
// This function NEVER throws: any failure is reported as a reason,
// so privacy can never block going live. The API error itself is
// logged server-side (scrubbed) and never put in a response body.
//
// Facebook is NOT handled here: in v1.0.1 its privacy is
// 'not_supported_via_rtmp' (§4.3) — an RTMP push cannot set it.
const YOUTUBE_API_BASE_URL =
  process.env.YOUTUBE_API_BASE_URL || 'https://www.googleapis.com';
const YOUTUBE_OAUTH_TOKEN_URL =
  process.env.YOUTUBE_OAUTH_TOKEN_URL || 'https://oauth2.googleapis.com/token';

function scrubYouTubeSecrets(text) {
  let out = String(text == null ? '' : text);
  for (const value of [
    process.env.YOUTUBE_OAUTH_CLIENT_ID,
    process.env.YOUTUBE_OAUTH_CLIENT_SECRET,
    process.env.YOUTUBE_OAUTH_REFRESH_TOKEN
  ]) {
    if (value && value.length >= 8) {
      out = out.split(value).join('[REDACTED]');
    }
  }
  return out;
}

function logError(message) {
  console.error(`[youtube-privacy] ${scrubYouTubeSecrets(message)}`);
}

// Every YouTube API call gets a 10 s timeout (v1.0.2 contract §8 /
// audit 1.12): a hung Google API must never stall a broadcast start
// indefinitely, and it widens the double-start race window.
const YOUTUBE_CALL_TIMEOUT_MS = 10000;

async function timedFetch(fetchFn, url, options = {}) {
  return fetchFn(url, {
    ...options,
    signal: AbortSignal.timeout(YOUTUBE_CALL_TIMEOUT_MS)
  });
}

async function applyYouTubePrivacy({ privacy, youtubeRtmpsUrl, fetchImpl }) {
  const clientId = process.env.YOUTUBE_OAUTH_CLIENT_ID;
  const clientSecret = process.env.YOUTUBE_OAUTH_CLIENT_SECRET;
  const refreshToken = process.env.YOUTUBE_OAUTH_REFRESH_TOKEN;

  if (!clientId || !clientSecret || !refreshToken) {
    return { applied: false, reason: 'tokens_not_configured' };
  }

  const fetchFn = fetchImpl || globalThis.fetch;
  if (typeof fetchFn !== 'function') {
    logError('fetch is not available');
    return { applied: false, reason: 'api_error' };
  }

  try {
    // 1. Mint an access token from the refresh token.
    const tokenRes = await timedFetch(fetchFn, YOUTUBE_OAUTH_TOKEN_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({
        client_id: clientId,
        client_secret: clientSecret,
        refresh_token: refreshToken,
        grant_type: 'refresh_token'
      })
    });

    if (!tokenRes.ok) {
      logError(`token mint failed (HTTP ${tokenRes.status})`);
      return { applied: false, reason: 'api_error' };
    }

    const tokenJson = await tokenRes.json();
    const accessToken = tokenJson && tokenJson.access_token;
    if (!accessToken) {
      logError('token mint returned no access_token');
      return { applied: false, reason: 'api_error' };
    }

    const authHeaders = { Authorization: `Bearer ${accessToken}` };

    // 2. Find the live stream whose ingest stream-name equals the
    // last path segment of YOUTUBE_RTMPS_URL.
    const streamName = String(youtubeRtmpsUrl || '')
      .split('/')
      .filter(Boolean)
      .pop();

    if (!streamName) {
      return { applied: false, reason: 'broadcast_not_found' };
    }

    const listRes = await timedFetch(
      fetchFn,
      `${YOUTUBE_API_BASE_URL}/youtube/v3/liveStreams?part=id,snippet&mine=true&maxResults=50`,
      { headers: authHeaders }
    );

    if (!listRes.ok) {
      logError(`liveStreams.list failed (HTTP ${listRes.status})`);
      return { applied: false, reason: 'api_error' };
    }

    const listJson = await listRes.json();
    const stream = (listJson.items || []).find(
      (item) =>
        item.snippet &&
        item.snippet.cdn &&
        item.snippet.cdn.ingestInfo &&
        item.snippet.cdn.ingestInfo.streamName === streamName
    );

    if (!stream) {
      return { applied: false, reason: 'broadcast_not_found' };
    }

    // 3. Create the broadcast with the requested privacy.
    const insertRes = await timedFetch(
      fetchFn,
      `${YOUTUBE_API_BASE_URL}/youtube/v3/liveBroadcasts?part=id,snippet,status`,
      {
        method: 'POST',
        headers: { ...authHeaders, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          snippet: {
            title: 'Nigraan TV Live',
            scheduledStartTime: new Date().toISOString()
          },
          status: { privacyStatus: privacy }
        })
      }
    );

    if (!insertRes.ok) {
      logError(`liveBroadcasts.insert failed (HTTP ${insertRes.status})`);
      return { applied: false, reason: 'api_error' };
    }

    const broadcast = await insertRes.json();

    // 4. Bind the broadcast to the ingest stream.
    const bindRes = await timedFetch(
      fetchFn,
      `${YOUTUBE_API_BASE_URL}/youtube/v3/liveBroadcasts/bind` +
        `?id=${encodeURIComponent(broadcast.id)}` +
        `&streamId=${encodeURIComponent(stream.id)}` +
        `&part=id,contentDetails`,
      { method: 'POST', headers: authHeaders }
    );

    if (!bindRes.ok) {
      logError(`liveBroadcasts.bind failed (HTTP ${bindRes.status})`);
      return { applied: false, reason: 'api_error' };
    }

    // 5. Confirmed only when the created broadcast's privacy equals
    // the requested value.
    if (
      broadcast.status &&
      broadcast.status.privacyStatus === privacy
    ) {
      return { applied: true, reason: 'applied' };
    }

    logError(
      'liveBroadcasts.insert returned privacyStatus ' +
        `'${broadcast.status && broadcast.status.privacyStatus}' ` +
        `instead of '${privacy}'`
    );
    return { applied: false, reason: 'api_error' };
  } catch (error) {
    logError(`YouTube API call failed: ${error.message}`);
    return { applied: false, reason: 'api_error' };
  }
}

module.exports = { applyYouTubePrivacy };
