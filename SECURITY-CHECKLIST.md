# Nigraan Broadcasting Studio — Security Checklist

## Authentication
- [ ] Replace shared static API token with individual user authentication.
- [ ] Use short-lived access tokens.
- [ ] Implement secure session renewal.
- [ ] Never embed server secrets in Flutter APK.

## Authorization
- [ ] Admin can manage all broadcast settings.
- [ ] Editor can manage approved media and playlists.
- [ ] Reporter can submit news but cannot control server settings.
- [ ] Protect every sensitive API endpoint.

## Upload Security
- [ ] Validate actual file type and content.
- [ ] Enforce upload size limits.
- [ ] Generate safe server-side filenames.
- [ ] Prevent path traversal.
- [ ] Restrict upload permissions.

## Network Security
- [ ] Use HTTPS.
- [ ] Restrict CORS to approved origins.
- [ ] Add rate limiting.
- [ ] Validate all API inputs.
- [ ] Avoid exposing RTMP URLs and stream keys.

## Cloud Process Security
- [ ] Use a process supervisor.
- [ ] Restart safely after unexpected crashes.
- [ ] Store playlist state persistently.
- [ ] Keep logs free of credentials.
- [ ] Implement controlled shutdown.

## Recovery
- [ ] Recover after network interruption.
- [ ] Restore the last valid playlist state.
- [ ] Avoid duplicate FFmpeg processes.
- [ ] Verify both streaming destinations independently.

## Implementation status — verified 2026-12-01, updated for v1.0.2

Verified against `nigraan-cloud-engine/server.js` (hardened), `DEPLOY.md`, `API.md`, the Flutter app under `app/lib/`, and the Phase 5 hardening + API test reports. Counts: **DONE 14, PARTIAL 6, TODO 7 (of 27)**.

v1.0.2 note: the single shared token is replaced by TWO tokens
(`API_TOKEN_OPERATOR` full control + `API_TOKEN_READONLY` GET-only;
the old `API_TOKEN` is ignored and the server refuses to start
without both). That is a step toward individual auth, not individual
auth itself — the three Authentication TODOs below stay TODO.

### Authentication
- TODO — Replace shared static API token with individual user authentication: `server.js` `authenticate()` compares one shared `API_TOKEN` via `timingSafeEqual`; no user accounts or sessions exist.
- TODO — Use short-lived access tokens: no token issuance or expiry exists; the only credential is the static `API_TOKEN`.
- TODO — Implement secure session renewal: no sessions exist, so there is nothing to renew.
- DONE — Never embed server secrets in Flutter APK: grep of `app/lib/` finds no token/secret literal (only a README note stating secrets are never stored in the app); services receive auth headers via callback (`api_client.dart`, `graphics_service.dart`); `AppConfig` carries only the base URL from a dart-define.

### Authorization
- TODO — Admin can manage all broadcast settings: no role concept in `server.js` (grep for admin/editor/reporter finds nothing); the single token grants everything.
- TODO — Editor can manage approved media and playlists: same as above — no roles exist.
- TODO — Reporter can submit news but cannot control server settings: same as above — no roles exist.
- DONE — Protect every sensitive API endpoint: `app.use('/api', authenticate)` (`server.js`) gates every `/api/*` route; unauthenticated requests return 401 (tested: no-token and wrong-token both → 401); only `/health` is public by design. v1.0.2: mutating routes additionally require the operator token — a read-only token gets 403 (tested: full 401/403 matrix in `test/v102.test.js`).

### Upload Security
- DONE — Validate actual file type and content: ffprobe checks for a real video stream after upload, with a magic-byte fallback; tested: a `.txt` file renamed to `.mp4` → 400 "not a valid video" and the file was deleted.
- DONE — Enforce upload size limits: multer caps `fileSize` at 2 GB in code (env-overridable via `MEDIA_MAX_UPLOAD_BYTES`), and an oversize upload now returns 413, not 400 (audit 1.66) — tested with a 10 MB+ photo → 413 and an over-cap video upload → 413. On top of the per-file cap there is now a total quota: `MEDIA_QUOTA_MB` (default 150000) with 413 refusals at ≥90% of quota, under 5 GB disk free, or when a single upload would exceed the quota (tested).
- DONE — Generate safe server-side filenames: filenames are `crypto.randomUUID()` + extension (`server.js:288`); tested: upload 201 stored a UUID filename.
- DONE — Prevent path traversal: `createFFmpegPlaylist()` resolves paths and rejects any `fileName` outside `data/videos/` (`server.js:415-425`); tested: planted `../../etc/passwd` → 400 "Invalid media file name".
- PARTIAL — Restrict upload permissions: uploads require the API token (401 without it, tested), and since v1.0.2 they require the OPERATOR token specifically (a read-only token gets 403, tested) — but any operator token holder can upload; there is no per-role restriction (no roles exist).

### Network Security
- PARTIAL — Use HTTPS: the server listens on plain HTTP; `DEPLOY.md` documents nginx reverse proxy + certbot (free Let's Encrypt) but it is not deployed/live yet.
- TODO — Restrict CORS to approved origins: no `cors` middleware in `server.js` or `package.json` (grep finds none); the API currently sends no CORS headers.
- DONE — Add rate limiting: `express-rate-limit`, 600 req/15 min general (runs before auth, so token brute-force is throttled) + 10 uploads/hr; tested: request burst → 429, upload limit → 429. v1.0.2: `/health` is rate-limited too (120/min, tested → 429) and `trust proxy` is `1` only when `TRUST_PROXY=true`, so a direct client can no longer spoof `X-Forwarded-For` to defeat the limiters.
- DONE — Validate all API inputs: `mediaIds` must be an array of strings and must exist, extension allow-list + ffprobe content check, graphics PUT validates object/string types, RTMP URL format checked; all tested with 400 responses. v1.0.2: an empty playlist array is rejected with 400 at save time.
- DONE — Avoid exposing RTMP URLs and stream keys: `scrubSecrets()` redacts both API tokens, `RTMP_URL` and key segments from logs, `lastError` and error responses; hardening test grep found zero leaks; destinations return health objects only (no URLs). Caveats: the RTMP key is still visible in `ps` on the server itself (`DEPLOY.md` recommends `hidepid=2`); `recentLog` is GONE from `/status` responses (the old note saying it was still returned was stale — the server auditor confirmed no log leaves the server).

### Cloud Process Security
- PARTIAL — Use a process supervisor: systemd unit is documented in `DEPLOY.md` (restart on crash/reboot) but is not yet installed/running on a VPS. v1.0.2: the unit now has explicit `StartLimitIntervalSec=60` / `StartLimitBurst=5` (audit 1.74).
- PARTIAL — Restart safely after unexpected crashes: systemd restart is documented and FFmpeg is never auto-restarted in a tight loop by design; graceful shutdown was tested (SIGTERM → exit in 0s, FFmpeg PID gone). v1.0.2: `uncaughtException` / `unhandledRejection` handlers + `server.on('error')` log loudly and attempt a clean shutdown, and the engine auto-resumes a live broadcast after a crash (tested: SIGKILL → restart → live again). Crash-restart on a live VPS is still untested.
- DONE — Store playlist state persistently: playlist + media are stored as `data/playlist.json` and `data/media.json` on disk; tested: kill + restart → media and playlist identical. v1.0.2: `data/broadcast-state.json` additionally persists `wasLive` + playlist + current item + offset, and corrupt `media.json` / `playlist.json` now recovers from / preserves a `.bak` instead of silently resetting to empty (tested).
- DONE — Keep logs free of credentials: `scrubSecrets()` is applied to every stored FFmpeg log line, `lastError` and error response; tested: FFmpeg stderr showed `Error opening output [REDACTED]`; grep of the status response and server log found zero leaks.
- DONE — Implement controlled shutdown: SIGTERM/SIGINT handler stops FFmpeg (SIGTERM, then SIGKILL after 5s), closes the HTTP server and exits; tested: SIGTERM → server exited in 0s, FFmpeg PID gone.

### Recovery
- PARTIAL — Recover after network interruption: tee FIFO options `attempt_recovery=1:recovery_wait_time=5` plus `onfail=ignore` per destination ARE in `server.js` (the old note saying they were "not yet in server.js" was stale — the FIFO recovery is present in the code). v1.0.2 adds per-destination health on top: a destination that keeps failing is declared dead, detached (encode respawned without it so the healthy destination keeps full frame rate), and retried every 5 minutes; a stall still fails the broadcast honestly. Recovery against a real network failure is still untested live.
- DONE — Restore the last valid playlist state: playlist is loaded from `data/playlist.json` at startup; tested: restart restored the identical playlist. v1.0.2: the broadcast itself now auto-resumes after reboot/crash from `data/broadcast-state.json` at the exact item + offset (tested: SIGKILL → restart → live again; missing media → error + alert).
- DONE — Avoid duplicate FFmpeg processes: start returns 409 "Broadcast is already running" while a broadcast process exists; tested: double-start → 409. v1.0.2: the double-start race is closed with a `starting` flag (two concurrent starts → one broadcast, no orphan, tested), and the startup orphan sweep now matches BOTH the playlist and the breaking list files (tested: breaking orphan killed on restart).
- PARTIAL — Verify both streaming destinations independently: v1.0.2 implements per-destination health — `GET /api/broadcast/status` and `GET /api/broadcast/destinations` report each platform separately (`live` / `recovering` / `dead`, `bytesSent`, `lastFrameAt`, `lastError`) with detach + alert on death (tested: killing Facebook leaves YouTube live with growing `bytesSent`). What is still NOT verified is platform-side receipt: `live` here means frames flowing into the tee slave's FIFO path without FIFO errors, not a confirmation from YouTube Live Control Room / Facebook Live Producer.
