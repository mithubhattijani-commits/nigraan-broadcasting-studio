// Conductor state machine (v1.0.3 contract §4.2–§4.3).
//
// Pure module — no Workers runtime globals, testable with node:test.
// The Durable Object class `Conductor` (below) wraps one instance
// and persists snapshots to its storage; the Worker (src/index.js)
// only routes HTTP to it.
//
// Rules (all enforced here, not in the Worker):
// - Leader lease: one holder, 30 s, renewed by heartbeat (10 s).
// - Leader dead after 3 missed beats (30 s without a heartbeat).
// - Fencing: every heartbeat/state write carries a term; a stale
//   term is rejected. The old leader is fenced the moment a new
//   term is issued — its heartbeats are rejected until it
//   re-registers.
// - A standby NEVER promotes itself; only this state machine
//   promotes, only after the dead-leader rule fires, only when a
//   healthy standby is registered.
// - With no standby: alert "leader down, standby not ready" and do
//   nothing (leader is cleared, nothing is promoted).
// - Manual switch: when the old leader is alive, the switch is
//   PENDING until the old leader acks (heartbeat with
//   acknowledgeSwitch) or its lease expires — whichever comes first.
//   When the old leader is already dead the switch completes at once.
const LEASE_MS = 30 * 1000;
const DEAD_AFTER_MS = 30 * 1000;

class ConductorState {
  constructor({ now = () => Date.now(), alert = () => {} } = {}) {
    this._now = now;
    this._alert = alert;
    // serverId -> { serverId, name, role, baseUrl, lastSeen, status, engineVersion, ... }
    this.servers = new Map();
    this.leader = null; // { serverId, term, expiresAt } | null
    this.term = 0;
    this.cursor = { currentItemId: null, offsetSec: 0, startedAt: null };
    this.breaking = {
      active: false,
      headline: null,
      clipIds: [],
      startedAt: null,
      resumePosition: { mediaId: null, offsetSec: 0 }
    };
    this.quota = {}; // serverId -> { usedBytes, quotaBytes, diskFree, r2Bytes, ingestRateGBperDay }
    this.failoverHistory = [];
    this.pendingSwitch = null; // { from, to, term, requestedAt } | null
  }

  _isHealthy(server) {
    return this._now() - server.lastSeen <= DEAD_AFTER_MS;
  }

  _serverStatus(server) {
    if (this.leader && this.leader.serverId === server.serverId && this._now() <= this.leader.expiresAt) {
      return 'leader';
    }
    return this._isHealthy(server) ? 'standby' : 'down';
  }

  register({ serverId, name, role, baseUrl }) {
    if (!serverId || typeof serverId !== 'string') {
      return { ok: false, error: 'serverId is required' };
    }
    if (role !== 'primary' && role !== 'backup') {
      return { ok: false, error: "role must be 'primary' or 'backup'" };
    }
    if (!baseUrl || typeof baseUrl !== 'string') {
      return { ok: false, error: 'baseUrl is required' };
    }
    const existing = this.servers.get(serverId);
    this.servers.set(serverId, {
      serverId,
      name: name || serverId,
      role,
      baseUrl,
      // A fresh registration is proof of life at this moment; a
      // re-registration keeps the last heartbeat time.
      lastSeen: existing ? existing.lastSeen : this._now(),
      status: existing ? existing.status : {},
      engineVersion: existing ? existing.engineVersion : null,
      registeredAt: existing ? existing.registeredAt : new Date(this._now()).toISOString()
    });
    return { ok: true, serverId, role };
  }

  // Evaluate the dead-leader rule. Called on every heartbeat/poll
  // (lazy — there is no background timer in a Durable Object without
  // an alarm; the DO also arms an alarm, see below).
  // Returns the promotion that happened, if any.
  tick() {
    const now = this._now();
    // A pending manual switch completes when the old lease expires.
    if (this.pendingSwitch && this.leader && now > this.leader.expiresAt) {
      return this._completeSwitch('lease_expired');
    }
    if (!this.leader) return null;
    if (now <= this.leader.expiresAt) return null;
    // Leader is dead: 3 missed beats / 30 s without a heartbeat.
    const dead = this.servers.get(this.leader.serverId);
    const from = this.leader.serverId;
    const deadTerm = this.leader.term;
    this.leader = null;
    // Only a healthy standby may be promoted — never self-promotion,
    // only this state machine promotes.
    const standby = [...this.servers.values()]
      .filter((s) => s.serverId !== from && this._isHealthy(s))
      .sort((a, b) => (a.role === 'backup' ? 0 : 1) - (b.role === 'backup' ? 0 : 1))[0];
    if (!standby) {
      this._alert(
        'leader_down_no_standby',
        'Leader down, standby not ready',
        `Leader ${from} (term ${deadTerm}) missed 3 heartbeats and no healthy standby is registered — broadcasting is down until a server is restored. No failover was attempted.`
      );
      return { promoted: null, reason: 'no_standby' };
    }
    this.term += 1;
    this.leader = {
      serverId: standby.serverId,
      term: this.term,
      expiresAt: now + LEASE_MS
    };
    const entry = {
      at: new Date(now).toISOString(),
      from,
      to: standby.serverId,
      reason: 'leader_dead',
      resumePosition: { ...this.cursor }
    };
    this.failoverHistory.push(entry);
    this._alert(
      'failover',
      `Failover: ${from} -> ${standby.serverId}`,
      `Leader ${from} missed 3 heartbeats; ${standby.serverId} promoted (term ${this.term}). Resume at ${this.cursor.currentItemId || 'top'} +${this.cursor.offsetSec}s.`
    );
    return { promoted: standby.serverId, reason: 'leader_dead', term: this.term };
  }

  _completeSwitch(reason) {
    const pending = this.pendingSwitch;
    if (!pending) return null;
    this.pendingSwitch = null;
    const to = this.servers.get(pending.to);
    if (!to || !this._isHealthy(to)) {
      this.leader = null;
      this._alert(
        'failover',
        'Manual switch aborted',
        `Target ${pending.to} is no longer healthy — the leader lease was released, no server is leader now.`
      );
      return { promoted: null, reason: 'target_unhealthy' };
    }
    this.term = pending.term;
    this.leader = {
      serverId: pending.to,
      term: pending.term,
      expiresAt: this._now() + LEASE_MS
    };
    const entry = {
      at: new Date(this._now()).toISOString(),
      from: pending.from,
      to: pending.to,
      reason: `manual_switch:${reason}`,
      resumePosition: { ...this.cursor }
    };
    this.failoverHistory.push(entry);
    this._alert(
      'failover',
      `Manual switch: ${pending.from} -> ${pending.to}`,
      `Operator moved the leader lease (${reason}); new term ${pending.term}.`
    );
    return { promoted: pending.to, reason: `manual_switch:${reason}`, term: pending.term };
  }

  heartbeat(payload) {
    const now = this._now();
    const server = this.servers.get(payload.serverId);
    if (!server) {
      return { ok: false, status: 404, error: 'not_registered' };
    }
    // Fencing: a stale term is rejected outright. Term 0 (or an
    // absent term) means "this server holds no lease" — a freshly
    // registered engine heartbeats with term 0 even when the
    // conductor's term has already advanced, and that must be
    // accepted (it is told the current term in the reply). Only a
    // positive term older than the current term is stale.
    if (typeof payload.term === 'number' && payload.term > 0 && payload.term < this.term) {
      return { ok: false, status: 409, error: 'stale_term', term: this.term };
    }
    // The sender is alive right now: record that BEFORE tick(), so
    // the dead-leader rule counts a heartbeating standby as healthy.
    server.lastSeen = now;
    server.status = {
      broadcastStatus: payload.broadcastStatus || 'offline',
      currentItemId: payload.currentItemId || null,
      offsetSec: payload.offsetSec || 0,
      breakingActive: Boolean(payload.breakingActive),
      destinations: payload.destinations || {},
      uptimeSec: payload.uptimeSec || 0
    };
    if (payload.engineVersion) server.engineVersion = payload.engineVersion;
    if (payload.startedAt) server.startedAt = payload.startedAt;
    // Playlist cursor + breaking state ride on the leader heartbeat.
    if (payload.currentItemId !== undefined) {
      this.cursor = {
        currentItemId: payload.currentItemId,
        offsetSec: payload.offsetSec || 0,
        startedAt: payload.startedAt || this.cursor.startedAt
      };
    }
    if (payload.breakingActive !== undefined) {
      this.breaking.active = Boolean(payload.breakingActive);
      if (payload.breakingActive && payload.breakingHeadline !== undefined) {
        this.breaking.headline = payload.breakingHeadline;
      }
    }
    if (payload.usedBytes !== undefined) {
      this.quota[payload.serverId] = {
        usedBytes: payload.usedBytes,
        quotaBytes: payload.quotaBytes || 0,
        diskFree: payload.diskFree != null ? payload.diskFree : null,
        r2Bytes: payload.r2Bytes || 0,
        ingestRateGBperDay: payload.ingestRateGBperDay || 0
      };
    }
    // An old leader acknowledging a pending manual switch lets the
    // switch complete at once (instead of waiting for lease expiry).
    if (
      this.pendingSwitch &&
      payload.serverId === this.pendingSwitch.from &&
      payload.acknowledgeSwitch
    ) {
      this._completeSwitch('old_leader_ack');
    }
    this.tick();
    const isLeader = Boolean(
      this.leader && this.leader.serverId === payload.serverId
    );
    if (isLeader) {
      // Renew the lease on every heartbeat.
      this.leader.expiresAt = now + LEASE_MS;
      return { ok: true, term: this.leader.term, isLeader: true, leaseExpiresAt: new Date(this.leader.expiresAt).toISOString() };
    }
    if (!this.leader) {
      // No leader: grant the lease to this healthy registered
      // server (first heartbeat wins; a standby only ever becomes
      // leader through this path or the dead-leader rule).
      this.term += 1;
      this.leader = {
        serverId: payload.serverId,
        term: this.term,
        expiresAt: now + LEASE_MS
      };
      return { ok: true, term: this.term, isLeader: true, leaseExpiresAt: new Date(this.leader.expiresAt).toISOString() };
    }
    // A live leader exists and this server is not it.
    return {
      ok: true,
      term: this.leader.term,
      isLeader: false,
      leaseExpiresAt: new Date(this.leader.expiresAt).toISOString(),
      leader: this.leader.serverId
    };
  }

  // Request body field is `targetServerId` (the Flutter half sends
  // exactly that; contract §4.3 did not name the field). `toServerId`
  // is kept as a legacy alias so older callers keep working.
  switchLeader({ targetServerId, toServerId }) {
    const now = this._now();
    this.tick();
    toServerId = targetServerId || toServerId;
    const target = this.servers.get(toServerId);
    if (!target) {
      return { ok: false, status: 404, error: 'server_not_registered' };
    }
    if (!this._isHealthy(target)) {
      return { ok: false, status: 409, error: 'target_not_healthy' };
    }
    if (!this.leader) {
      this.term += 1;
      this.leader = { serverId: toServerId, term: this.term, expiresAt: now + LEASE_MS };
      this.failoverHistory.push({
        at: new Date(now).toISOString(),
        from: null,
        to: toServerId,
        reason: 'manual_switch:no_leader',
        resumePosition: { ...this.cursor }
      });
      return { ok: true, status: 'complete', from: null, to: toServerId, term: this.term };
    }
    if (this.leader.serverId === toServerId) {
      return { ok: true, status: 'complete', from: toServerId, to: toServerId, term: this.leader.term, note: 'already leader' };
    }
    // Old leader is alive: the switch stays PENDING until it acks or
    // its lease expires — the old leader keeps serving meanwhile and
    // is fenced by the new term the moment the switch completes.
    this.pendingSwitch = {
      from: this.leader.serverId,
      to: toServerId,
      term: this.term + 1,
      requestedAt: new Date(now).toISOString()
    };
    return {
      ok: true,
      status: 'pending',
      from: this.leader.serverId,
      to: toServerId,
      term: this.term + 1,
      message: 'Waiting for the old leader to acknowledge or for its lease to expire'
    };
  }

  getServers() {
    this.tick();
    return [...this.servers.values()].map((s) => ({
      serverId: s.serverId,
      name: s.name,
      role: s.role,
      baseUrl: s.baseUrl,
      status: this._serverStatus(s),
      lastSeen: s.lastSeen ? new Date(s.lastSeen).toISOString() : null,
      engineVersion: s.engineVersion,
      broadcastStatus: s.status ? s.status.broadcastStatus : null,
      destinations: s.status ? s.status.destinations : {}
    }));
  }

  getState() {
    this.tick();
    return {
      leader: this.leader
        ? { ...this.leader, expiresAtIso: new Date(this.leader.expiresAt).toISOString() }
        : null,
      term: this.term,
      pendingSwitch: this.pendingSwitch,
      cursor: { ...this.cursor },
      breaking: JSON.parse(JSON.stringify(this.breaking)),
      quota: JSON.parse(JSON.stringify(this.quota)),
      servers: this.getServers()
    };
  }

  getFailoverHistory() {
    return [...this.failoverHistory];
  }

  toJSON() {
    return {
      servers: [...this.servers.values()],
      leader: this.leader,
      term: this.term,
      cursor: this.cursor,
      breaking: this.breaking,
      quota: this.quota,
      failoverHistory: this.failoverHistory,
      pendingSwitch: this.pendingSwitch
    };
  }

  static fromJSON(data, opts = {}) {
    const state = new ConductorState(opts);
    if (!data || typeof data !== 'object') return state;
    state.servers = new Map((data.servers || []).map((s) => [s.serverId, s]));
    state.leader = data.leader || null;
    state.term = data.term || 0;
    state.cursor = data.cursor || state.cursor;
    state.breaking = data.breaking || state.breaking;
    state.quota = data.quota || {};
    state.failoverHistory = data.failoverHistory || [];
    state.pendingSwitch = data.pendingSwitch || null;
    return state;
  }
}

// Durable Object class. Wraps one ConductorState, persists a snapshot
// to storage after every mutation (best effort — a lost snapshot only
// loses the in-memory picture, the engines re-register + re-heartbeat
// and the lease is re-granted). Also arms a 10 s alarm so the
// dead-leader rule is evaluated even with no incoming traffic.
class Conductor {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
    this.state = null;
    this._ready = this._load();
  }

  _alert(kind, title, message) {
    const topic = (this.env.ALERT_NTFY_TOPIC || '').trim();
    const webhook = (this.env.ALERT_WEBHOOK_URL || '').trim();
    if (!topic && !webhook) {
      console.log(`[conductor-alert] ${kind}: ${title} — ${message}`);
      return;
    }
    const alert = { title, message, severity: 'critical', at: new Date().toISOString() };
    const jobs = [];
    if (topic) {
      jobs.push(fetch(`https://ntfy.sh/${encodeURIComponent(topic)}`, {
        method: 'POST',
        headers: { Title: title.replace(/[^\x20-\x7E]/g, '-'), Priority: '5', 'Content-Type': 'application/json' },
        body: JSON.stringify(alert),
        signal: AbortSignal.timeout(5000)
      }).catch(() => {}));
    }
    if (webhook) {
      jobs.push(fetch(webhook, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(alert),
        signal: AbortSignal.timeout(5000)
      }).catch(() => {}));
    }
    if (this.ctx.waitUntil) this.ctx.waitUntil(Promise.allSettled(jobs));
  }

  async _load() {
    try {
      const snap = await this.ctx.storage.get('state');
      this.state = ConductorState.fromJSON(snap || null, {
        alert: (kind, title, message) => this._alert(kind, title, message)
      });
    } catch {
      this.state = new ConductorState({
        alert: (kind, title, message) => this._alert(kind, title, message)
      });
    }
    try {
      await this.ctx.storage.setAlarm(Date.now() + 10000);
    } catch {}
  }

  async _save() {
    try {
      await this.ctx.storage.put('state', this.state.toJSON());
    } catch {}
    try {
      await this.ctx.storage.setAlarm(Date.now() + 10000);
    } catch {}
  }

  async alarm() {
    await this._ready;
    this.state.tick();
    await this._save();
  }

  _json(body, status = 200) {
    return new Response(JSON.stringify(body), {
      status,
      headers: { 'Content-Type': 'application/json' }
    });
  }

  async fetch(request) {
    await this._ready;
    const url = new URL(request.url);
    const path = url.pathname;
    try {
      if (request.method === 'POST' && path === '/register') {
        const body = await request.json().catch(() => ({}));
        const res = this.state.register(body);
        if (res.ok) await this._save();
        return this._json(res, res.ok ? 200 : 400);
      }
      if (request.method === 'POST' && path === '/heartbeat') {
        const body = await request.json().catch(() => ({}));
        const res = this.state.heartbeat(body);
        if (res.ok) await this._save();
        return this._json(res, res.ok ? 200 : (res.status || 400));
      }
      if (request.method === 'POST' && path === '/switch') {
        const body = await request.json().catch(() => ({}));
        const res = this.state.switchLeader(body);
        if (res.ok) await this._save();
        return this._json(res, res.ok ? 200 : (res.status || 400));
      }
      if (request.method === 'GET' && path === '/servers') {
        return this._json({ ok: true, servers: this.state.getServers() });
      }
      if (request.method === 'GET' && path === '/state') {
        return this._json({ ok: true, ...this.state.getState() });
      }
      if (request.method === 'GET' && path === '/failover-history') {
        return this._json({ ok: true, history: this.state.getFailoverHistory() });
      }
      if (request.method === 'GET' && path === '/health') {
        const s = this.state.getState();
        return this._json({
          ok: true,
          service: 'nigraan-broadcasting-conductor',
          leader: s.leader ? s.leader.serverId : null,
          servers: s.servers.length,
          term: s.term
        });
      }
      return this._json({ ok: false, error: 'not_found' }, 404);
    } catch (error) {
      return this._json({ ok: false, error: error.message }, 500);
    }
  }
}

export { ConductorState, Conductor, LEASE_MS, DEAD_AFTER_MS };
