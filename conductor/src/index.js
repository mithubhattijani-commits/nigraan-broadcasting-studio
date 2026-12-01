// Nigraan Broadcasting Conductor — Cloudflare Worker (v1.0.3).
//
// One logical endpoint for the app: the conductor forwards /api/*
// to the leader VM and owns the leader lease, the playlist cursor,
// breaking state, quota aggregates and failover history in a single
// Durable Object (`Conductor`, src/conductor.js).
//
// Routes:
//   GET  /health                       conductor state (never faked)
//   GET  /api/conductor/servers       registered servers + status
//   GET  /api/conductor/state         leader + cursor + breaking + quota
//   GET  /api/conductor/failover-history
//   POST /api/conductor/heartbeat     engine heartbeat (registration secret)
//   POST /api/conductor/register      operator token OR registration secret
//   POST /api/conductor/switch        operator token only (manual failover)
//   /api/* (anything else)            forwarded to the leader VM;
//                                     caller's Authorization passed
//                                     through untouched; no leader ->
//                                     503 { ok:false, error:'no_leader' }
//
// Auth (env, set as Worker secrets — never in the repo):
//   CONDUCTOR_OPERATOR_TOKEN   — operator token for /switch (and /register)
//   CONDUCTOR_REGISTER_SECRET  — engine registration secret for
//                                /register + /heartbeat
// If neither is configured, /register returns 503
// (registration_not_configured) — registration is never open.
// Alerts (env-gated, same channel as the engine): ALERT_NTFY_TOPIC,
// ALERT_WEBHOOK_URL. Unconfigured = alerts logged, never fatal.
import { Conductor } from './conductor.js';

export { Conductor };

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' }
  });
}

function getStub(env) {
  const id = env.CONDUCTOR.idFromName('main');
  return env.CONDUCTOR.get(id);
}

async function doFetch(stub, path, init) {
  const res = await stub.fetch(`https://conductor${path}`, init);
  return res;
}

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const path = url.pathname;

    // --- Conductor routes (handled by the Durable Object) ---
    if (path === '/health') {
      try {
        const stub = getStub(env);
        const res = await doFetch(stub, '/health', { method: 'GET' });
        return res;
      } catch (error) {
        return json({ ok: false, error: error.message }, 500);
      }
    }

    if (path === '/api/conductor/servers' && request.method === 'GET') {
      const res = await doFetch(getStub(env), '/servers', { method: 'GET' });
      return res;
    }
    if (path === '/api/conductor/state' && request.method === 'GET') {
      const res = await doFetch(getStub(env), '/state', { method: 'GET' });
      return res;
    }
    if (path === '/api/conductor/failover-history' && request.method === 'GET') {
      const res = await doFetch(getStub(env), '/failover-history', { method: 'GET' });
      return res;
    }

    if (path === '/api/conductor/register' && request.method === 'POST') {
      const operatorToken = (env.CONDUCTOR_OPERATOR_TOKEN || '').trim();
      const registerSecret = (env.CONDUCTOR_REGISTER_SECRET || '').trim();
      const auth = request.headers.get('Authorization') || '';
      const suppliedSecret = request.headers.get('X-Conductor-Register-Secret') || '';
      const operatorOk = operatorToken && auth === `Bearer ${operatorToken}`;
      const secretOk = registerSecret && suppliedSecret === registerSecret;
      if (!operatorToken && !registerSecret) {
        return json({ ok: false, error: 'registration_not_configured' }, 503);
      }
      if (!operatorOk && !secretOk) {
        return json({ ok: false, error: 'unauthorized' }, 401);
      }
      const res = await doFetch(getStub(env), '/register', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: await request.text()
      });
      return res;
    }

    if (path === '/api/conductor/heartbeat' && request.method === 'POST') {
      const registerSecret = (env.CONDUCTOR_REGISTER_SECRET || '').trim();
      if (registerSecret) {
        const supplied = request.headers.get('X-Conductor-Register-Secret') || '';
        if (supplied !== registerSecret) {
          return json({ ok: false, error: 'unauthorized' }, 401);
        }
      }
      const res = await doFetch(getStub(env), '/heartbeat', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: await request.text()
      });
      return res;
    }

    if (path === '/api/conductor/switch' && request.method === 'POST') {
      const operatorToken = (env.CONDUCTOR_OPERATOR_TOKEN || '').trim();
      if (!operatorToken) {
        return json({ ok: false, error: 'operator_token_not_configured' }, 503);
      }
      const auth = request.headers.get('Authorization') || '';
      if (auth !== `Bearer ${operatorToken}`) {
        return json({ ok: false, error: 'unauthorized' }, 401);
      }
      const res = await doFetch(getStub(env), '/switch', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: await request.text()
      });
      return res;
    }

    // --- /api/* forwarded to the leader VM ---
    if (path.startsWith('/api/')) {
      let state;
      try {
        const res = await doFetch(getStub(env), '/state', { method: 'GET' });
        state = await res.json();
      } catch (error) {
        return json({ ok: false, error: 'conductor_unavailable', message: error.message }, 503);
      }
      const leader = state.leader;
      if (!leader) {
        return json({
          ok: false,
          error: 'no_leader',
          message: 'No leader server is registered — no broadcast server is available yet.'
        }, 503);
      }
      const servers = state.servers || [];
      const leaderServer = servers.find((s) => s.serverId === leader.serverId);
      const baseUrl = (leaderServer && leaderServer.baseUrl || '').replace(/\/$/, '');
      if (!baseUrl) {
        return json({ ok: false, error: 'no_leader', message: 'Leader has no base URL registered.' }, 503);
      }
      const target = `${baseUrl}${path}${url.search}`;
      const headers = new Headers(request.headers);
      headers.delete('host');
      const init = {
        method: request.method,
        headers,
        body: ['GET', 'HEAD'].includes(request.method) ? undefined : await request.arrayBuffer(),
        redirect: 'manual'
      };
      try {
        return await fetch(target, init);
      } catch (error) {
        return json({ ok: false, error: 'leader_unreachable', message: error.message }, 502);
      }
    }

    return json({ ok: false, error: 'not_found' }, 404);
  }
};
