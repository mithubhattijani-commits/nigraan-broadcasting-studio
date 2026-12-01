// Conductor state-machine tests (v1.0.3 contract §4.4).
// Pure node:test, no Miniflare — ConductorState is a plain module.
// Run: npm test (node --test test/conductor.test.js)
import test from 'node:test';
import assert from 'node:assert/strict';
import { ConductorState, LEASE_MS } from '../src/conductor.js';

function makeState() {
  let now = 1_000_000;
  const alerts = [];
  const state = new ConductorState({
    now: () => now,
    alert: (kind, title, message) => alerts.push({ kind, title, message })
  });
  return { state, alerts, advance: (ms) => { now += ms; }, now: () => now };
}

function registerPrimary(s) {
  const r = s.register({ serverId: 'primary', name: 'Primary', role: 'primary', baseUrl: 'https://primary.example' });
  assert.equal(r.ok, true);
}
function registerBackup(s) {
  const r = s.register({ serverId: 'backup', name: 'Backup', role: 'backup', baseUrl: 'https://backup.example' });
  assert.equal(r.ok, true);
}
function hb(s, serverId, extra = {}) {
  return s.heartbeat({ serverId, term: 0, broadcastStatus: 'live', ...extra });
}

test('lease grant on first heartbeat, renew on heartbeat, expire after 30s', () => {
  const { state, advance } = makeState();
  registerPrimary(state);
  let r = hb(state, 'primary');
  assert.equal(r.ok, true);
  assert.equal(r.isLeader, true);
  assert.equal(r.term, 1);
  const firstExpiry = r.leaseExpiresAt;
  advance(10000);
  r = hb(state, 'primary', { term: 1 });
  assert.equal(r.isLeader, true);
  assert.equal(r.term, 1, 'renewal keeps the term');
  assert.notEqual(r.leaseExpiresAt, firstExpiry, 'renewal extends the lease');
  // No heartbeat for 31 s: the lease expires.
  advance(31000);
  const servers = state.getServers();
  assert.equal(servers[0].status, 'down', 'server with no heartbeat for 30s is down');
  assert.equal(state.getState().leader, null, 'dead leader is cleared by tick');
});

test('fencing: stale term rejected', () => {
  const { state } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  // Advance the term to 2 with a manual switch.
  state.switchLeader({ targetServerId: 'backup' });
  state.heartbeat({ serverId: 'primary', term: 1, acknowledgeSwitch: true });
  assert.equal(state.getState().term, 2);
  // The old leader retrying with its positive old term (1) is stale.
  const r = state.heartbeat({ serverId: 'primary', term: 1, broadcastStatus: 'live' });
  assert.equal(r.ok, false);
  assert.equal(r.error, 'stale_term');
  assert.equal(r.term, 2);
});

test('dead-leader rule: 3 missed beats promote a healthy standby', () => {
  const { state, alerts, advance } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  // Primary dies; backup keeps heartbeating every 10 s.
  advance(10000); hb(state, 'backup', { term: 1 });
  advance(10000); hb(state, 'backup', { term: 1 });
  advance(11000);
  const r = hb(state, 'backup', { term: 1 });
  assert.equal(r.isLeader, true, 'healthy standby is promoted by the DO after the dead-leader rule fires');
  assert.equal(r.term, 2, 'promotion bumps the term (fencing)');
  const history = state.getFailoverHistory();
  assert.equal(history.length, 1);
  assert.equal(history[0].from, 'primary');
  assert.equal(history[0].to, 'backup');
  assert.equal(history[0].reason, 'leader_dead');
  assert.ok(alerts.some((a) => a.kind === 'failover'));
});

test('no promotion without a standby: alert and do nothing', () => {
  const { state, alerts, advance } = makeState();
  registerPrimary(state);
  hb(state, 'primary');
  advance(31000);
  const out = state.tick();
  assert.equal(out.promoted, null);
  assert.equal(out.reason, 'no_standby');
  assert.equal(state.getState().leader, null);
  assert.equal(state.getFailoverHistory().length, 0, 'no failover is recorded');
  assert.ok(alerts.some((a) => a.kind === 'leader_down_no_standby'));
  assert.ok(alerts.some((a) => a.title.includes('standby not ready')));
});

test('a standby never promotes itself: heartbeat alone does not make it leader while the leader is alive', () => {
  const { state, advance } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  advance(10000);
  const r = hb(state, 'backup', { term: 1 });
  assert.equal(r.isLeader, false, 'standby stays standby while the leader is alive');
  assert.equal(r.leader, 'primary');
  assert.equal(state.getState().leader.serverId, 'primary');
});

test('manual switch: pending while old leader alive, completes on ack', () => {
  const { state, advance } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  const sw = state.switchLeader({ targetServerId: 'backup' });
  assert.equal(sw.ok, true);
  assert.equal(sw.status, 'pending', 'switch waits for the old leader ack or lease expiry');
  assert.equal(state.getState().leader.serverId, 'primary', 'old leader keeps serving while pending');
  // Old leader acks the switch on its next heartbeat.
  const ack = state.heartbeat({ serverId: 'primary', term: 1, acknowledgeSwitch: true });
  assert.equal(ack.isLeader, false, 'old leader is fenced after acking');
  const after = state.getState();
  assert.equal(after.leader.serverId, 'backup');
  assert.equal(after.leader.term, 2);
  assert.equal(after.pendingSwitch, null);
  const history = state.getFailoverHistory();
  assert.equal(history.length, 1);
  assert.ok(history[0].reason.startsWith('manual_switch:old_leader_ack'));
});

test('manual switch: completes on lease expiry when the old leader never acks', () => {
  const { state, advance } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  const sw = state.switchLeader({ targetServerId: 'backup' });
  assert.equal(sw.status, 'pending');
  advance(10000); hb(state, 'backup', { term: 1 });
  advance(10000); hb(state, 'backup', { term: 1 });
  advance(11000); // old lease expires
  const after = state.getState();
  assert.equal(after.leader.serverId, 'backup');
  assert.equal(after.pendingSwitch, null);
  assert.ok(state.getFailoverHistory()[0].reason.startsWith('manual_switch:lease_expired'));
});

test('manual switch accepts targetServerId (Flutter field); legacy toServerId still works', () => {
  const { state } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  const sw = state.switchLeader({ targetServerId: 'backup' });
  assert.equal(sw.ok, true);
  assert.equal(sw.status, 'pending');
  assert.equal(sw.to, 'backup');
  // Legacy alias:
  const { state: s2 } = makeState();
  registerPrimary(s2);
  const direct = s2.switchLeader({ toServerId: 'primary' });
  assert.equal(direct.ok, true);
  assert.equal(direct.status, 'complete');
});

test('manual switch: unknown target rejected; no leader means immediate grant', () => {
  const { state, advance } = makeState();
  registerPrimary(state);
  const unknown = state.switchLeader({ targetServerId: 'ghost' });
  assert.equal(unknown.ok, false);
  assert.equal(unknown.error, 'server_not_registered');
  // No leader yet: switch to the freshly registered server (proof
  // of life at registration) completes at once.
  const direct = state.switchLeader({ targetServerId: 'primary' });
  assert.equal(direct.ok, true);
  assert.equal(direct.status, 'complete');
  // A server whose last heartbeat is > 30 s old is not healthy.
  registerBackup(state);
  hb(state, 'backup', { term: 1 });
  advance(31000);
  const stale = state.switchLeader({ targetServerId: 'backup' });
  assert.equal(stale.ok, false);
  assert.equal(stale.error, 'target_not_healthy');
});

test('heartbeat from an unregistered server is rejected; register validates', () => {
  const { state } = makeState();
  const r = state.heartbeat({ serverId: 'ghost', term: 0 });
  assert.equal(r.ok, false);
  assert.equal(r.error, 'not_registered');
  assert.equal(state.register({ serverId: '', role: 'primary', baseUrl: 'x' }).ok, false);
  assert.equal(state.register({ serverId: 'a', role: 'middle', baseUrl: 'x' }).ok, false);
  assert.equal(state.register({ serverId: 'a', role: 'primary', baseUrl: '' }).ok, false);
});

test('cursor, breaking and quota ride on the leader heartbeat', () => {
  const { state } = makeState();
  registerPrimary(state);
  hb(state, 'primary', {
    term: 0,
    currentItemId: 'clip-9',
    offsetSec: 12.5,
    breakingActive: true,
    breakingHeadline: 'BREAKING',
    usedBytes: 1234,
    quotaBytes: 9999,
    diskFree: 555
  });
  const s = state.getState();
  assert.equal(s.cursor.currentItemId, 'clip-9');
  assert.equal(s.cursor.offsetSec, 12.5);
  assert.equal(s.breaking.active, true);
  assert.equal(s.quota.primary.usedBytes, 1234);
  assert.equal(s.quota.primary.diskFree, 555);
  const json = JSON.parse(JSON.stringify(state.toJSON()));
  const restored = ConductorState.fromJSON(json, { now: () => 1_000_000 });
  assert.equal(restored.getState().cursor.currentItemId, 'clip-9');
  assert.equal(restored.getState().leader.serverId, 'primary');
});

test('term 0 means holds-no-lease: accepted even when the term advanced; a positive old term is stale', () => {
  const { state } = makeState();
  registerPrimary(state);
  registerBackup(state);
  hb(state, 'primary');
  hb(state, 'backup');
  // Advance the term with a manual switch.
  state.switchLeader({ targetServerId: 'backup' });
  state.heartbeat({ serverId: 'primary', term: 1, acknowledgeSwitch: true });
  assert.equal(state.getState().term, 2);
  // A freshly registered engine heartbeats with term 0: accepted,
  // told the current term, not leader (a leader exists).
  const fresh = state.register({ serverId: 'fresh', name: 'Fresh', role: 'backup', baseUrl: 'https://fresh.example' });
  assert.equal(fresh.ok, true);
  const r = state.heartbeat({ serverId: 'fresh', term: 0, broadcastStatus: 'offline' });
  assert.equal(r.ok, true);
  assert.equal(r.isLeader, false);
  assert.equal(r.term, 2);
  // The old leader retrying with its positive old term is still fenced.
  const stale = state.heartbeat({ serverId: 'primary', term: 1, broadcastStatus: 'offline' });
  assert.equal(stale.ok, false);
  assert.equal(stale.error, 'stale_term');
});

test('lease is 30s', () => {
  assert.equal(LEASE_MS, 30000);
});
