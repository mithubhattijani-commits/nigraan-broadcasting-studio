# Broadcasting v1.0.2 — Contract (P0 fixes from the deep analysis)

**Date:** 2026-12-01 · **Version:** 1.0.1+2 → **1.0.2+3** · **Scope:** ALL P0 items EXCEPT P0-1 (server deploy needs the user's Oracle account — NOT part of this build) + the Code Audit Critical/High fixes listed in §9. **P1 items are OUT.**
**Sources:** `DEEP-ANALYSIS-CODE.md` (79 findings, file:line evidence), `DEEP-ANALYSIS-UPGRADES.md` (P0 list), `DEEP-ANALYSIS-COMPETITORS.md` (context only).
**Target:** free Oracle VM, 2 OCPU / 12 GB, 720p25 single encode + tee. Only free/open-source. No paid service, no paid VM assumption.
**Rules carried over:** honest-live gate (LIVE_MIN_FRAMES=100, 30 s stall detector, 60 s watchdog) stays; privacy failure never blocks going live (response must carry `privacyApplied:false` + reason); stream keys + OAuth tokens live ONLY in server `.env`, never in the app.

---

## 1. Version

- `app/pubspec.yaml`: `version: 1.0.2+3`.
- Server `nigraan-cloud-engine/package.json`: `version` field → `1.0.2` (it still says `1.0.0` — fix it).

## 2. Per-destination health (P0-3 + audit 1.16, 1.52)

**Server** — track each tee slave separately. Each destination gets:
`{id: "facebook"|"youtube", state: "live"|"dead"|"recovering"|"unknown", bytesSent: <number>, lastFrameAt: <ISO|null>, lastError: <string|null>}`.
- Detection is per-destination (FIFO write stall / no bytes for 30 s → `dead`), NOT global frame advance.
- A dead destination MUST NOT throttle the healthy one: when a slave dies, detach it (or drain its FIFO) so the encoder keeps full frame rate on the healthy destination. Re-attach on recovery (`recovering` → `live` when bytes flow again).
- `GET /api/broadcast/status` gains `destinations: [...]` (the objects above) and `allDestinationsLive: <bool>`. Top-level `live` = encoder running AND at least one destination receiving. The old `configured`-only shape is replaced.
- `GET /api/broadcast/destinations` returns the same per-destination objects.
- A rejected destination (bad/expired key) must give up after N failed recoveries (audit 1.43: stop hammering every 5 s forever; escalate to `dead` + `lastError` + an alert).

**App** — Dashboard shows FB ✓/✗ and YT ✓/✗ separately (with last-error text when dead). A dead destination shows a clear warning; the app must never show a platform as live when its state is not `live`.

## 3. Real live preview (P0-2 + audit 2.3, 1.47)

**Server** — `GET /api/broadcast/preview` (operator OR read-only token):
- Returns a fresh JPEG snapshot of the current program output. Implementation: grab one frame from the running encode (or from the current playlist item if not live). Cheap on 2 OCPU: one frame on demand, cached 5 s (do not run a second encode).
- Response: `image/jpeg` bytes + `X-Preview-At` timestamp header. If no broadcast is running, return the current playlist item's first frame with `X-Preview-State: idle`; if no frame can be produced, return 503 with a JSON `{error: ...}` — never a fake frame.
- The app fetches bytes via `ApiClient` (Bearer) and displays them, refreshing every ~5 s while the Dashboard is visible; refresh pauses when the app is backgrounded.

**App** — the Dashboard "BROADCAST PREVIEW" box (main.dart ~1043–1063) shows the live snapshot with a timestamp + `LIVE` / `NOT LIVE` label. On preview error it shows the honest error, never the old static picture. The Breaking News screen preview uses the same preview endpoint in cloud mode (audit 1.47: it is blank in cloud mode today).

## 4. Failure alerts (P0-4)

**Server** — free channel: **ntfy.sh** (no account, plain HTTP POST) as primary, plus an optional generic webhook URL.
- New env vars in `.env.example` (empty by default): `ALERT_NTFY_TOPIC`, `ALERT_WEBHOOK_URL`.
- Alert on: broadcast `error`, stall detected, destination `dead`, disk-full/quota refusal, auto-resume failure (after retries exhausted). Each alert: `{title, message, severity, at}`.
- Rate-limit: max 1 alert per 5 min per kind (no spam).
- No alert config lives in the app. `GET /api/broadcast/status` gains `alertsConfigured: <bool>` so the app can show whether alerts are on.

**App** — Settings shows alert status (read-only, from `alertsConfigured`).

## 5. Auto-resume after reboot/crash (P0-5 + audit 1.17, 1.42, 1.74)

**Server**
- Persist broadcast state in `data/broadcast-state.json`: `{wasLive, playlist, currentItemId, offsetSec, startedAt, updatedAt}`. Update it as the playlist advances (see §7).
- On process start, if `wasLive` is true, auto-resume the broadcast (bounded retries with backoff: max 5 attempts, then `error` + alert). systemd restarts the *process*; the engine resumes the *broadcast*.
- `/health` gains `broadcastState: "live"|"sending"|"error"|"offline"` and must NOT imply the broadcast is fine when it is `error`/`offline`. Keep `/health` unauthenticated but rate-limit it (audit 1.70).
- Add `uncaughtException` / `unhandledRejection` handlers + `server.on('error')` (audit 1.42): log loudly, attempt a clean shutdown, never die silently.
- systemd unit (DEPLOY.md §3): add explicit `StartLimitIntervalSec` / `StartLimitBurst` (audit 1.74) and document the auto-resume behaviour.

## 6. Media delete + storage quota + disk-full guard (P0-6 + audit 1.18, 1.53, 1.39, 1.66)

**Server**
- `DELETE /api/media/:id` (operator token only). Removes the file + the library entry. If the media is in the active playlist, return **409 `{error: "in_playlist"}`** — no silent mutation; the app removes it from the playlist first, then deletes.
- Quota: `MEDIA_QUOTA_MB` env (default **150000**, leaving headroom on the 200 GB disk). `GET /api/media` gains `storage: {usedBytes, quotaBytes, freeBytes}`.
- Refuse uploads with **413** when: used >= 90% of quota, disk free < 5 GB, or the single upload would exceed quota. Oversize uploads (multer limit) also return **413**, not 400 (audit 1.66).
- Corrupt `media.json` / `playlist.json`: log loudly on read failure and keep a `.bak` copy; never silently reset to empty (audit 1.39).

**App** — Media Library gets a real cloud delete (with confirmation dialog) that calls `DELETE /api/media/:id` (fix audit 1.46: delete today only removes the local record). Show a storage usage bar (used / quota) from `GET /api/media`. Handle the 409 `in_playlist` case honestly ("remove from playlist first").

## 7. Exact-position breaking resume (P0-7 + audit 1.75)

**Server**
- Track during broadcast: current item id + offset seconds (from elapsed time since the item started; update `data/broadcast-state.json` as the playlist advances).
- On breaking stop, resume the playlist at the **exact item + offset** (seek into the clip with `-ss`). This REPLACES the v1.0.1 deliberate "restart from the top" behaviour (V101-CONTRACT §3.1 is superseded by this section).
- `GET /api/breaking/status` gains `resumePosition: {mediaId, offsetSec} | null` after a stop.
- Fix `breaking.currentRepeat`: it is stuck at 1 forever (audit 1.64) — compute it from the actual repeat position, or remove the field from the response. Do not leave a meaningless field.

**App** — Breaking screen shows the resume point after stopping ("Resumes at <title> 1:23"). No other UI change.

## 8. HTTPS + individual auth (P0-8 + audit 1.3, 1.15, 1.33, 1.12)

**Server**
- Bind `127.0.0.1` by default (`HOST` env, default `127.0.0.1`) behind nginx. `trust proxy` is `1` ONLY when `TRUST_PROXY=true` in env, otherwise `false` (fixes X-Forwarded-For spoofing defeating the rate limiters).
- **Two tokens, clean break:** `API_TOKEN_OPERATOR` (full control) and `API_TOKEN_READONLY` (GET-only: status, destinations, media list, graphics read, preview, health). The old single `API_TOKEN` is **ignored** — document the migration in `API.md` + `DEPLOY.md`. The server refuses to start without both tokens set (fail fast).
- YouTube privacy calls get a **10 s timeout** (AbortSignal; audit 1.12). Privacy failure still never blocks going live — the response must carry `privacyApplied:false` + reason.

**App**
- Store tokens in `flutter_secure_storage` (new dependency), NOT plaintext SharedPreferences. Migration: on first launch, read the old token from SharedPreferences once, move it into secure storage, delete the plaintext copy.
- Settings distinguishes operator vs read-only (show the role; a read-only token gets 403 on start/stop — show the honest message, never pretend it worked).
- `GET /api/broadcast/status` 401/403 handling must map to the friendly "wrong token / read-only" messages (audit 1.34: match on status code, not on the string "Unauthorized").

## 9. Input normalisation (P0-9 + audit 1.36, 1.44, 1.37)

**Server**
- At upload validation, ffprobe every video and store in `media.json`: `durationSec`, `width`, `height`, `fps`, `codec`.
- At broadcast start, normalise every clip to the broadcast spec (1280×720, 25 fps, yuv420p, AAC stereo) with per-clip input-side filters (scale/pad + `fps=25` + `format=yuv420p` + `aresample=48000,aformat=channel_layouts=stereo`) inside the single encode — no second encode pass.
- Fix the overlay geometry bugs while here: `plateH` must use `frameH`, not `frameW` (audit 1.35); `probeFrameSize` must be async or cached per file (audit 1.37) — never block the event loop up to 15 s.
- `GET /api/media` exposes the new fields (`durationSec`, `width`, `height`, `fps`, `codec`) per item.

**App** — Media Library shows durations (from the new fields). No other UI change.

## 10. Critical/High fixes (from the code audit)

**Server**
- (a) **Double-start race** (audit 1.1): a `starting` flag set BEFORE the privacy await; a stop during starting returns **409 `{error: "starting"}`** (not "no active broadcast"); see §8 for the privacy timeout.
- (d) **Orphan sweep for the breaking child** (audit 1.11): the startup sweep must match BOTH `FFMPEG_LIST` and `FFMPEG_BREAKING_LIST`.
- `POST /api/broadcast/stop`: wrap `child.kill('SIGTERM')` in try/catch (audit 1.63).
- `PUT /api/playlist`: reject an empty array with 400 (audit 1.65).
- `stderrBuffer`: cap it (audit 1.72). Sweep stale `*.tmp` files on startup (audit 1.73).

**App**
- (b) **Breaking-pop strand** (audit 1.2): `BreakingNewsEngine.dispose()` must call `finishBreakingNews()` (POST `/api/breaking/stop`) and restore the playlist. **Dashboard gains a STOP BREAKING button** whenever `breakingActive` is true (backstop — today there is no on-screen way to stop a stranded breaking session). The cloud breaking poll gets an attempt cap + backoff and surfaces an error instead of polling forever (audit 1.14).
- (c) **Upload timeout** (audit 1.4 + 1.48): remove the 30 s cap on multipart sends (cloud media + reporter photo). Use a per-upload timeout (10 min) + show bytes/percent + a cancel button in News Upload. `reporter_service.dart` photo upload gets the same treatment.
- (e) **App crash cluster:**
  - Settings race (audit 1.5): load settings async BEFORE building the settings fields; never persist blank values over a stored token.
  - Graphics reporter-object crash (audit 1.6): type-check `data['reporter']` (object vs string) before assigning to the text controller.
  - Corrupt library (audit 1.7, 1.8): try/catch around `jsonDecode` + `NewsVideo.fromJson`; skip bad entries, never kill the screen. `NewsVideo.fromJson` gets null/type/default handling for every field.
  - Unknown fontId crash (audit 1.9): validate `fontId` against the known fonts, fall back to the default font.
  - Position loss (audit 1.10): fix the clamping round-trip — clamp consistently in one place; never silently re-save a clamped value the user did not set.
  - Settings "Saved — connected" must actually test the connection (audit 1.19): call `/health` after save and report the real result.
  - Reporter save over-claim (audit 1.20): message must say what was proven ("saved to server"), never "the live stream uses it now".
  - Dashboard 10 s poll: pause when the app is backgrounded; back off after repeated failures (audit 1.13).
  - Base URL: trim a trailing slash (audit 1.27).
  - Dashboard unknown/`connecting` states: map `connecting` honestly instead of OFFLINE (audit 1.22).
  - Privacy badge: clear `_privacyMessage`/`_privacyApplied` on stop and on a new start; show the privacy that was actually sent, not the current picker value (audit 1.23).

## 11. What is NOT in this build

- P0-1 (server deploy — needs the user's Oracle account). P1 items (scheduling, recording, WebSocket, roles beyond the two tokens, title control, etc.). Facebook privacy (still not supported via RTMP — keep the honest `not_supported_via_rtmp` response). 1080p / multi-bitrate / live captions / failover (need a bigger paid VM).

## 12. Dependencies / versions

- App: add `flutter_secure_storage` (token storage). No other new dependencies unless a fix genuinely needs one — say so in the report if so.
- Server: no new runtime dependencies (ntfy.sh + webhook are plain HTTP POSTs). Remove the dead `zod` dependency if it is still unused (audit 1.76) — only if the removal is trivially safe.

## 13. Docs to update (both halves, with the code)

- `nigraan-cloud-engine/API.md` — every new/changed endpoint + the two-token auth + the 409/413 cases + preview + alerts + resume position.
- `nigraan-cloud-engine/DEPLOY.md` — HOST/TRUST_PROXY, the two tokens + migration from the old single token, MEDIA_QUOTA_MB, ALERT_NTFY_TOPIC/ALERT_WEBHOOK_URL, auto-resume + systemd limits, disk-full guard.
- `nigraan-cloud-engine/.env.example` — the new vars (empty values, no real secrets).
- `SECURITY-CHECKLIST.md` — update the items this build fixes (auth, HTTPS, per-destination verification, auto-resume, media delete, disk quota) and correct the two stale entries the audit found (FIFO recovery IS in server.js; `recentLog` IS gone from status).

## 14. Tests (required — add tests for every fix/feature)

- Flutter: breaking dispose stops the cloud session + restores the playlist; Dashboard STOP BREAKING appears when breakingActive; Settings race (no blank overwrite); reporter-object graphics load; corrupt library entry skipped; unknown fontId falls back; upload timeout is per-upload (10 min) with progress; preview shows snapshot / honest error; per-destination FB/YT display; read-only token gets an honest 403 message; token stored in secure storage (not SharedPreferences).
- Server: double-start race (two concurrent starts → one broadcast, no orphan); per-destination dead does not freeze the healthy one; media delete + 409 in_playlist + quota + 413 disk-full; exact-position breaking resume; operator vs read-only auth (401/403 matrix); orphan sweep covers the breaking child; normalisation fields stored + applied; auto-resume from `broadcast-state.json`; alerts fire (mock the ntfy/webhook endpoint) with rate-limiting; `/health` reports broadcastState honestly.
- All existing tests must stay green.

## 15. File lists (halves do not touch each other's files)

- **Flutter** (`app/` only): `app/pubspec.yaml` (+ lockfile), `app/lib/main.dart`, `app/lib/services/*`, `app/lib/screens/*`, `app/lib/engines/*`, `app/lib/models/*`, `app/lib/config/*`, `app/test/*`.
- **Server** (`nigraan-cloud-engine/` only): `server.js`, `graphics_engine.js`, `stream_targets.js`, `youtube_privacy.js`, `package.json` (+ lockfile if deps change), `API.md`, `DEPLOY.md`, `.env.example`, `test/*`.
- **Shared (coordinator only):** `V102-CONTRACT.md` (this file), `SECURITY-CHECKLIST.md` (updated by whichever half touches the items it covers — coordinate so it is edited once).
- Do NOT touch: `server/` (the TS skeleton), the website, the Jaani repo, any other app.
