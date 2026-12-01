// Conductor heartbeat client (v1.0.3 contract §4.3).
//
// The engine heartbeats the conductor every 10 s so the Durable
// Object can hold the leader lease and detect a dead leader after
// 3 missed beats (30 s). Disabled entirely when CONDUCTOR_URL is
// unset — the engine runs exactly as before.
//
// Registration: on start the engine POSTs /api/conductor/register
// with the registration secret (CONDUCTOR_REGISTER_SECRET) when one
// is configured; if no secret is configured registration is skipped
// and heartbeats are not sent (the conductor refuses unregistered
// heartbeats). The serverId defaults to SERVER_ID, else the
// hostname, else 'primary'.
'use strict';

const os = require('os');

function createHeartbeatClient({
  conductorUrl = (process.env.CONDUCTOR_URL || '').replace(/\/$/, ''),
  serverId = process.env.SERVER_ID || os.hostname() || 'primary',
  role = process.env.SERVER_ROLE || 'primary',
  baseUrl = process.env.SERVER_BASE_URL || '',
  registerSecret = process.env.CONDUCTOR_REGISTER_SECRET || '',
  intervalMs = Number(process.env.CONDUCTOR_HEARTBEAT_MS || 10000),
  fetchFn = globalThis.fetch,
  getStatus = () => ({})
} = {}) {
  let timer = null;
  let lastResult = null;
  let registered = false;

  const enabled = Boolean(conductorUrl && registerSecret);

  async function register() {
    if (!enabled) return { ok: false, error: 'conductor not configured' };
    try {
      const res = await fetchFn(`${conductorUrl}/api/conductor/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Conductor-Register-Secret': registerSecret
        },
        body: JSON.stringify({ serverId, name: serverId, role, baseUrl }),
        signal: AbortSignal.timeout(5000)
      });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) return { ok: false, error: json.error || `HTTP ${res.status}` };
      registered = true;
      return { ok: true, ...json };
    } catch (error) {
      return { ok: false, error: error.message };
    }
  }

  async function heartbeatOnce() {
    if (!enabled || !registered) return { ok: false, error: 'not registered' };
    const status = getStatus() || {};
    try {
      const res = await fetchFn(`${conductorUrl}/api/conductor/heartbeat`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Conductor-Register-Secret': registerSecret
        },
        body: JSON.stringify({
          serverId,
          term: lastResult && lastResult.term != null ? lastResult.term : 0,
          broadcastStatus: status.broadcastStatus || 'offline',
          currentItemId: status.currentItemId || null,
          offsetSec: status.offsetSec || 0,
          breakingActive: Boolean(status.breakingActive),
          destinations: status.destinations || {},
          usedBytes: status.usedBytes || 0,
          quotaBytes: status.quotaBytes || 0,
          diskFree: status.diskFree != null ? status.diskFree : null,
          uptimeSec: Math.round(process.uptime()),
          engineVersion: status.engineVersion || '',
          startedAt: status.startedAt || null
        }),
        signal: AbortSignal.timeout(5000)
      });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) {
        // Fencing: the conductor moved on to a newer term while this
        // engine was away. Adopt the current term and retry once —
        // the engine holds no lease, so re-heartbeating with the
        // fresh term is safe (a fenced old LEADER retries with its
        // old positive term and is rejected again).
        if (res.status === 409 && json.error === 'stale_term' && typeof json.term === 'number') {
          lastResult = { ...(lastResult || {}), term: json.term };
          return heartbeatOnce();
        }
        if (res.status === 404) registered = false;
        return { ok: false, error: json.error || `HTTP ${res.status}` };
      }
      lastResult = json;
      return { ok: true, ...json };
    } catch (error) {
      return { ok: false, error: error.message };
    }
  }

  async function start() {
    if (!enabled) return { ok: false, error: 'conductor not configured' };
    const reg = await register();
    if (!reg.ok) {
      console.error(`[conductor] registration failed: ${reg.error} — heartbeats disabled until restart`);
      return reg;
    }
    const first = await heartbeatOnce();
    if (!first.ok) console.error(`[conductor] first heartbeat failed: ${first.error}`);
    timer = setInterval(async () => {
      const res = await heartbeatOnce();
      if (!res.ok && res.error === 'not registered') {
        const re = await register();
        if (re.ok) await heartbeatOnce();
      }
    }, intervalMs);
    if (timer.unref) timer.unref();
    return { ok: true };
  }

  function stop() {
    if (timer) { clearInterval(timer); timer = null; }
  }

  return {
    enabled,
    serverId,
    role,
    get registered() { return registered; },
    get lastResult() { return lastResult; },
    register,
    heartbeatOnce,
    start,
    stop
  };
}

module.exports = { createHeartbeatClient };
