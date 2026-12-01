// Clock-skew guard (v1.0.3 contract §2.2, risk R8).
//
// At startup the engine checks the system clock against a trusted
// HTTPS time source. If the proven skew is > 2 s the engine REFUSES
// to start broadcasting (see server.js: broadcast start + auto-resume
// both check `clockSkewBlocked()`); /health reports the skew.
// If the time source is unreachable the check is UNKNOWN and the
// engine starts anyway (fail-open on an unprovable check, fail-closed
// on a proven skew) — a dead time API must not take the broadcast
// down, but a wrong clock must never silently broadcast.
//
// Primary source: https://timeapi.io (returns ISO dateTime).
// Fallback: https://worldtimeapi.org (returns unixtime) and
// https://www.cloudflare.com/cdn-cgi/trace (ts=<epoch> line).
// The source URL is injectable via CLOCK_TIME_URL (tests point it at
// a local mock server) and via the `fetchFn` / `url` options here.
'use strict';

const CLOCK_SKEW_MAX_SEC = 2;
const DEFAULT_URLS = [
  'https://timeapi.io/api/Time/current/zone?timeZone=UTC',
  'https://worldtimeapi.org/api/timezone/Etc/UTC',
  'https://www.cloudflare.com/cdn-cgi/trace'
];

function parseTrustedMs(body, url) {
  if (url.includes('timeapi.io')) {
    const parsed = JSON.parse(body);
    const ms = Date.parse(parsed.dateTime);
    if (Number.isFinite(ms)) return ms;
    throw new Error('timeapi.io response has no parseable dateTime');
  }
  if (url.includes('worldtimeapi.org')) {
    const parsed = JSON.parse(body);
    if (typeof parsed.unixtime === 'number') return parsed.unixtime * 1000;
    throw new Error('worldtimeapi.org response has no unixtime');
  }
  if (url.includes('cdn-cgi/trace')) {
    const m = String(body).match(/^ts=(\d+(?:\.\d+)?)$/m);
    if (m) return Math.round(Number(m[1]) * 1000);
    throw new Error('cloudflare trace has no ts= line');
  }
  // Generic fallback: try JSON unixtime, then ISO dateTime.
  try {
    const parsed = JSON.parse(body);
    if (typeof parsed.unixtime === 'number') return parsed.unixtime * 1000;
    if (parsed.dateTime) {
      const ms = Date.parse(parsed.dateTime);
      if (Number.isFinite(ms)) return ms;
    }
  } catch {}
  throw new Error('unrecognised time-source response');
}

// nowMs: local time in ms (default Date.now()).
// fetchFn: fetch-compatible function (default global fetch).
// url: single URL to try, or urls: list tried in order.
// timeoutMs: per-source timeout (default 5000).
// Returns { ok, skewSec, trustedMs, source, error? }.
// ok=false means the source was unreachable/unparseable (unknown skew).
async function checkClockSkew({
  nowMs = Date.now(),
  fetchFn = globalThis.fetch,
  url = null,
  urls = null,
  timeoutMs = 5000
} = {}) {
  const candidates = urls || (url ? [url] : [...DEFAULT_URLS]);
  // CLOCK_TIME_URL overrides the source list (tests / operators).
  const envUrl = process.env.CLOCK_TIME_URL;
  const list = envUrl && !url && !urls ? [envUrl] : candidates;
  let lastError = null;
  for (const candidate of list) {
    try {
      const res = await fetchFn(candidate, {
        signal: AbortSignal.timeout(timeoutMs)
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const body = await res.text();
      const trustedMs = parseTrustedMs(body, candidate);
      const skewSec = (nowMs - trustedMs) / 1000;
      return {
        ok: true,
        skewSec: Math.round(skewSec * 100) / 100,
        trustedMs,
        source: candidate,
        blocked: Math.abs(skewSec) > CLOCK_SKEW_MAX_SEC
      };
    } catch (error) {
      lastError = error;
    }
  }
  return {
    ok: false,
    skewSec: null,
    trustedMs: null,
    source: null,
    blocked: false,
    error: lastError ? lastError.message : 'time source unreachable'
  };
}

module.exports = { checkClockSkew, parseTrustedMs, CLOCK_SKEW_MAX_SEC };
