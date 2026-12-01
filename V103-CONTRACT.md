# Broadcasting v1.0.3 — FREE Multi-Server Foundation — CONTRACT (binding)

| | |
|---|---|
| **Version** | app **1.0.3+4**, engine `package.json` **1.0.3** |
| **Source** | `MULTI-SERVER-ARCHITECTURE.md` — implement ONLY the free foundation: **Phase 0 + Phase 1 + Phase 2 (conductor)**. Phase 3 auto-promotion machinery lives in the conductor (lease + dead-detection + promotion path) but fires ONLY when a healthy standby is registered; with no standby it alerts "leader down, standby not ready" and does nothing (report §3.6 step 2). Phase 4 (paid backup VM) and Phase 5 (hot standby) are OUT of scope. |
| **Hard rules** | (1) Do NOT change `PlaylistService`, `MediaLibraryService`, or Breaking News functionality. (2) Do NOT bypass any provider's free limits/terms. (3) Do NOT assume an unverified API — anything the report marks NOT VERIFIED is either verified against official docs or left out and reported. (4) No paid VM (no Hetzner/Contabo). No Oracle deploy (no VM exists yet). (5) Never fake a backup — anything that needs a backup server that does not exist yet is shown as unavailable. (6) Secrets (R2 API token, stream keys, API tokens) NEVER in the repo, never in a shared state store, never in the app. |

## 1. Current ground truth (verified by the coordinator, 2026-12-01)

- Engine `server.js`: `broadcast-state.json` = `{ wasLive, playlist, currentItemId, offsetSec, startedAt, privacy, updatedAt }`, written via `saveBroadcastState(patch)`. Breaking state is **in-memory only**: `breaking = { active, mediaIds, introMediaId, repeat, currentRepeat, startedAt }` + frozen `interruptedPosition` / `lastResumePosition`. Auth: two tokens (`API_TOKEN_OPERATOR` + `API_TOKEN_READONLY`), binds `127.0.0.1`, rate limits. Alerts: `alerts.js` (ntfy.sh + webhook).
- App: `AppConfig.apiBaseUrl` = dart-define `API_BASE_URL` (CI default `https://stream.nigraantv.xyz`) or the Settings runtime override; all cloud calls go through `ApiClient` (`${apiBaseUrl}${path}`). Tokens in secure storage; role proven by write outcomes; 401/403 map on status code.
- Cloudflare: connector `/opt/hatch/bin/cloudflare`, `execute` runs JS against the Cloudflare API (Worker Versions API, R2 bucket create, R2 API tokens). Deploys need the user's approval on a card.
- Sync record: 10 entries, head `32a14b4d`. Divergence-check against it for every modified path.

## 2. ENGINE — Phase 0 (foundations, no behaviour change)

### 2.1 Persisted breaking state
- `broadcast-state.json` gains a `breaking` field: `{ active: bool, headline: string|null, mediaIds: string[], introMediaId: string|null, repeat: int, startedAt: string|null, resumePosition: { mediaId: string|null, offsetSec: number } }`.
- Written on EVERY breaking transition (start / stop / finish) via `saveBroadcastState`. On process start, restore breaking state from disk; if `active` was true at crash/shutdown, the existing auto-resume path must resume the breaking run (not silently drop it) — the server half decides the exact semantics and documents them in its report. The local `breaking.txt` graphics file continues to be written as today.
- Test: breaking state survives an engine restart mid-breaking (restart → breaking still active, same clip/position).

### 2.2 Clock-skew guard (report risk R8)
- At startup the engine checks system time against a trusted time source (NTP via UDP, or an HTTPS time source as fallback — server half picks the reliable one; the time source must be injectable/overridable for tests). If skew > 2 s, the engine REFUSES to start broadcasting and reports a clear error (log + `/health` shows the skew); it must not silently broadcast with a wrong clock.
- Test: guard fires when the time source disagrees by > 2 s; does not fire when in sync.

### 2.3 State export / import (operator-only)
- `GET /api/state/export` (operator token only): returns one versioned JSON document `{ version: 1, exportedAt, media: [...], playlist: [...], broadcastState: {...}, graphics: { ticker, breaking, reporter, location } }`. Never includes secrets.
- `POST /api/state/import` (operator token only): validates `version` + shape, restores media list + playlist + broadcast state + graphics (atomic-ish: `.tmp` + rename, `.bak` kept, same as existing state writes). Refused with 409 while a broadcast is live. Never touches secrets.
- Test: export → wipe `data/` → import → broadcast resumes at the same position.

### 2.4 Secrets runbook
- Update `DEPLOY.md`: per-server `.env` provisioning procedure (same values on both servers, rotation procedure, "never in R2/DO/app"). No code.

## 3. ENGINE — Phase 1 (shared media via R2)

### 3.1 R2 client (new module, e.g. `r2_sync.js`)
- S3-compatible client via AWS SDK v3 `@aws-sdk/client-s3` (new dependency — verify it installs; `npm ci` on the deploy machine confirms the lockfile).
- Env: `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET` (default `nigraan-broadcasting-media`). Endpoint derived from account ID: `https://<account-id>.r2.cloudflarestorage.com`.
- **R2 is OPTIONAL.** If not configured, the engine runs exactly as today (local-only mode) — fail-soft, never refuses to start. Every R2-dependent behaviour must degrade to local-only with an honest state field (`r2Synced: false`).

### 3.2 Upload + manifest sync
- Upload flow: upload → R2 first (key `videos/<mediaId>.<ext>`), then local cache; media record stores `sha256`, `size`, `r2Key`, `r2Synced`. If R2 is unconfigured or the upload fails, fall back to local-only and record `r2Synced: false` (retry later via the sync job).
- Manifest sync: background job (interval configurable, default every 5 min) lists the R2 manifest and downloads only files the local cache lacks (verified by size + SHA-256). A file is **never played until its checksum matches** (mark `verified: true` only after the check). A corrupted cache file is detected by checksum and re-fetched, never played.
- Graphics: `graphics/<name>` keys in R2, same sync as media.
- R2 bucket layout: `videos/<mediaId>.<ext>`, `graphics/<name>`, `snapshots/broadcast-state.json`, `manifest.json` (list of `{key, size, sha256, updatedAt}`).
- Test: a fresh engine with an empty disk plays the full playlist from R2 alone (mock R2 or a test bucket); an upload on one instance appears in another's cache; a corrupted cache file is re-fetched, never played.

### 3.3 Retention policy
- `RETENTION_DAYS` env (default: unset = keep all). An operator-triggered endpoint (e.g. `POST /api/media/retention`, operator-only) — and an optional scheduled sweep — deletes media older than N days from R2 + local cache. NEVER deletes a file in the current playlist or currently playing (same guard as `DELETE /api/media/:id`: 409 `in_playlist`).

## 4. CONDUCTOR — Phase 2 (Cloudflare free tier) + Phase 3 machinery

New directory `conductor/` in the repo. Plain JavaScript (no build step): `wrangler.toml` (`main = "src/index.js"`, current `compatibility_date`), `src/index.js` (Worker), `src/conductor.js` (Durable Object class + state machine, testable as a module), `package.json` (name `nigraan-broadcasting-conductor`, `node:test` for tests — no new test deps), `README.md` (deploy + runbook).

### 4.1 What gets deployed (FREE only, via the Cloudflare connector — user approval on a card)
- Worker **`nigraan-broadcasting-conductor`** (free tier). URL reported after deploy (workers.dev).
- Durable Object class **`Conductor`** (SQLite storage, free tier), bound to the Worker.
- R2 bucket **`nigraan-broadcasting-media`** (free 10 GB tier).
- One R2 API token (S3-compatible, read/write on that bucket ONLY) for the engine. The token secret is reported to the parent for the deploy-time `.env` — NEVER committed to the repo, never written to any file in the repo.

### 4.2 Durable Object state (single writer, strongly consistent)
- Leader lease: `{ serverId, term, expiresAt }` — one holder, 30 s, renewed by heartbeat.
- Heartbeat registry: `{ serverId: { name, role: 'primary'|'backup', baseUrl, lastSeen, status, engineVersion } }`.
- Playlist cursor: `{ currentItemId, offsetSec, startedAt }`.
- Breaking state: `{ active, headline, clipIds, startedAt, resumePosition }` (same shape as §2.1).
- Quota aggregates: `{ serverId: { usedBytes, quotaBytes, diskFree, r2Bytes, ingestRateGBperDay } }`.
- Failover history: `[{ at, from, to, reason, resumePosition }]`.

### 4.3 Worker routes
- `GET /health` → conductor state (or forwarded to leader if up).
- `/api/*` → forwarded to the leader VM (base URL from the DO leader record), caller's `Authorization` header passed through untouched. If no leader: `503 { ok:false, error:'no_leader', message }` — honest, never a fake success.
- `POST /api/conductor/heartbeat` (engine → DO): payload `{ serverId, term, broadcastStatus, currentItemId, offsetSec, breakingActive, destinations: { facebook: {state,lastFrameAt,lastError}, youtube: {...} }, usedBytes, quotaBytes, diskFree, uptimeSec, engineVersion, startedAt }`. Returns `{ term, isLeader, leaseExpiresAt }`. Engine heartbeats every 10 s. Leader declared dead after **3 missed beats (30 s)**.
- `GET /api/conductor/servers` → registered servers with status (`leader` / `standby` / `down`), last heartbeat, engine version, disk/quota.
- `GET /api/conductor/state` → leader + cursor + breaking + quota aggregates.
- `GET /api/conductor/failover-history`.
- `POST /api/conductor/switch` (operator token only): manual failover — move the lease; wait for old leader ack or lease expiry, whichever comes first. Fencing enforced: the old leader is told to stop first.
- `POST /api/conductor/register` (operator token only, or engine with a registration secret — server half picks one and documents it): `{ serverId, name, role: 'primary'|'backup', baseUrl }`.
- Fencing: every heartbeat/state write carries `term`; a stale term is rejected. A standby NEVER promotes itself; only the DO promotes, only after the dead-leader rule fires, only when a healthy standby is registered. With no standby registered: the DO alerts (ntfy/webhook, env-gated, same channel as the engine) "leader down, standby not ready" and does nothing.
- Alerts: conductor sends failover/quota alerts through the same ntfy.sh/webhook channel (env-gated; if unconfigured, alerts are logged, never fatal).

### 4.4 Conductor tests
- `node:test` unit tests for the DO state machine (lease grant/renew/expire, fencing, dead-leader rule, no-promotion-without-standby, manual switch). No Miniflare (too heavy) — the DO logic must be a pure module testable without the Workers runtime.
- After deploy: a smoke test against the live Worker URL (`/health`, `/api/conductor/servers`, a heartbeat round-trip).

## 5. APP — multi-server management + monitoring (additive only)

### 5.1 Conductor client + Settings
- New service (e.g. `lib/services/conductor_service.dart`): talks to the conductor URL when configured — `GET /api/conductor/servers`, `/api/conductor/state`, `/api/conductor/failover-history`, `POST /api/conductor/switch` (operator-only; 403 maps as today).
- Settings: add a **Conductor URL** field (stored in `CloudSettings`, same pattern as `apiBaseUrl`). When set, `ApiClient`'s base becomes the conductor URL (the conductor forwards `/api/*` to the leader); when unset, direct to `apiBaseUrl` (today's behaviour, unchanged). Existing Settings fields keep their behaviour.
- Fallback: if the conductor is unreachable, the app falls back to the last-known leader URL directly (stored in `CloudSettings`) and shows an honest "Conductor unreachable — using last-known leader" state. Never silently pretend the conductor is up.

### 5.2 Servers screen (new, additive)
- Lists servers from the conductor: Primary / Backup with status (`leader` / `standby` / `down`), last heartbeat, engine version, disk/quota gauge with remaining-time estimate, per-destination health, failover history.
- When no conductor is configured: honest "Conductor not set up" state. When no backup is registered: "Backup: not set up — failover unavailable" (never a fake backup, never a fake "protected" badge).
- Dashboard: leader badge ("LIVE on Primary" / "LIVE on Backup — failed over …") from conductor state when available; otherwise unchanged.
- Quota display: per-server disk/quota + R2 usage + remaining-time estimate (from conductor aggregates; falls back to the engine's `/api/media` quota when direct).
- Failover settings: auto-failover toggle + manual switch controls (operator-only; read-only tokens see no controls — existing 403 rule). With no backup registered, controls are disabled with an honest reason.

### 5.3 Hard limits
- Do NOT change `PlaylistService`, `MediaLibraryService`, or Breaking News functionality. Do NOT change the existing Settings fields' behaviour. The app never holds stream keys, never picks an encoder, never streams.

## 6. Verification (both halves, before reporting done)

- `flutter analyze` — 0 issues.
- `flutter test --dart-define=API_BASE_URL=http://localhost:18099` — green; plain `flutter test` — green (exactly as CI runs them).
- Server `npm test` — green (incl. new Phase 0/1 tests: breaking persistence round-trip, export/import round-trip, checksum gate, clock-skew guard).
- Conductor `node:test` — green (incl. lease/fencing/dead-leader/no-standby tests) + a smoke test against the deployed Worker URL.
- New tests for every new piece (conductor service + Servers screen + fallback in the app; R2 sync + export/import + breaking persistence in the engine).

## 7. Push (coordinator's job, after both halves report)

- Connector snapshot method; sync record `~/workspace/nigraan-broadcasting-studio.muse-github-snapshot-sync.json` (10 entries, head `32a14b4d`); divergence-check every modified path against head `32a14b4d`; any divergence → STOP and report. After a confirmed push, update the sync record and verify by reading back the new head. Binary files the connector cannot push → report explicitly (parent uploads via browser). Do NOT watch CI.
