# Nigraan Broadcasting Conductor

Cloudflare Worker + Durable Object (free tier) — one logical endpoint
for the app, owner of the leader lease, playlist cursor, breaking
state, quota aggregates and failover history.

## Layout (plain JavaScript, no build step)

| File | What it is |
|---|---|
| `wrangler.toml` | Worker `nigraan-broadcasting-conductor`, DO binding `CONDUCTOR` (class `Conductor`), migration `v1` |
| `src/index.js` | Worker entry: routes + forwarding to the leader VM |
| `src/conductor.js` | `ConductorState` (pure state machine, testable without the Workers runtime) + `Conductor` Durable Object class |
| `test/conductor.test.js` | `node:test` unit tests for the state machine |

## Deploy (free tier only)

```bash
npm install -g wrangler   # or npx wrangler
wrangler deploy
```

Then set the secrets (never in the repo, never in `wrangler.toml`):

```bash
wrangler secret put CONDUCTOR_OPERATOR_TOKEN
wrangler secret put CONDUCTOR_REGISTER_SECRET
```

Optional alert channel (same as the engine):

```bash
wrangler secret put ALERT_NTFY_TOPIC
wrangler secret put ALERT_WEBHOOK_URL
```

The Worker URL is `https://nigraan-broadcasting-conductor.<your-subdomain>.workers.dev`
— report it after deploy; the Flutter app takes it as the **Conductor URL**
in Settings (it must NOT be hardcoded in the app).

The R2 bucket is `nigraan-broadcasting-media` (free 10 GB tier).
Create it once (Dashboard or API) and mint ONE R2 API token
(S3-compatible, read/write on that bucket ONLY) for the engine's
`.env` (`R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`).

## Runbook

- **No leader registered yet is the honest initial state.** No Oracle
  VM exists yet, so `GET /health` reports `leader: null` and
  `GET /api/conductor/servers` reports an empty list. `/api/*` returns
  `503 { ok:false, error:'no_leader' }` until an engine registers +
  heartbeats. Never a fake success.
- **Engine registration:** the engine registers on start
  (`POST /api/conductor/register`, registration secret) and heartbeats
  every 10 s (`POST /api/conductor/heartbeat`). The first heartbeat
  from a registered server grants the leader lease (30 s, renewed by
  heartbeat). Leader dead after 3 missed beats (30 s).
- **Failover:** only the Durable Object promotes, only after the
  dead-leader rule fires, only when a healthy standby is registered.
  With no standby it alerts "leader down, standby not ready" and does
  nothing. A standby never promotes itself.
- **Manual switch** (`POST /api/conductor/switch`, operator token):
  with a live old leader the switch is PENDING until the old leader
  acks (its next heartbeat) or its lease expires; with a dead/absent
  leader it completes at once. Request body: `{ "targetServerId":
  "<serverId>" }` (the field the Flutter app sends; `toServerId` is
  also accepted as a legacy alias). Fencing: every heartbeat carries a
  term; a stale term is rejected, so a fenced old leader cannot write
  state or resume broadcasting as leader.
- **Alerts:** failover + "leader down, standby not ready" go through
  ntfy.sh / webhook when configured; otherwise they are logged.
- **State:** the DO keeps one snapshot in its storage after every
  mutation; if the snapshot is lost the engines re-register +
  re-heartbeat and the lease is re-granted. Dead-leader evaluation is
  lazy (on every conductor request) plus a 10 s DO alarm.

## Tests

```bash
npm test   # node --test test/conductor.test.js (11 tests, no Miniflare)
```

Covers: lease grant/renew/expire, fencing (stale term), dead-leader
rule (3 missed beats → promote healthy standby), no-promotion-without-
standby (alert + no-op), standby never self-promotes, manual switch
(pending → ack, pending → lease expiry, unknown/unhealthy target),
unregistered heartbeat rejected, cursor/breaking/quota on heartbeat.
