# Nigraan Cloud Engine — API Reference

Base URL (production): `https://stream.nigraantv.xyz`
(local test: `http://127.0.0.1:3000`)

All `/api/*` endpoints require the `Authorization: Bearer <API_TOKEN>`
header. `GET /health` is public.

Every response is JSON with a `success` boolean. Errors also return a
`message` string. The API token and both publishing URLs (Facebook /
YouTube, including their stream keys) never appear in any response,
log line, or error message — the server scrubs them before storing or
returning FFmpeg output.

## Rate limits

- General: 600 requests / 15 min / IP on all `/api/*` routes.
  Exceeding it returns `429 { "success": false, "message": "Too many requests, please try again later" }`.
- Uploads: 10 uploads / hour / IP on `POST /api/media/upload` and
  `POST /api/graphics/reporter/photo` (shared bucket).
  Exceeding it returns `429 { "success": false, "message": "Too many uploads, please try again later" }`.
- `/health` is not rate-limited.
- Tunable with env vars (see DEPLOY.md): `RATE_LIMIT_GENERAL_MAX` /
  `RATE_LIMIT_GENERAL_WINDOW_MS` (defaults 600 / 15 min) and
  `RATE_LIMIT_UPLOAD_MAX` / `RATE_LIMIT_UPLOAD_WINDOW_MS` (defaults
  10 / 1 hour).

## Endpoints

### GET /health — public

```bash
curl https://stream.nigraantv.xyz/health
```

Response `200`:

```json
{ "success": true, "service": "Nigraan Cloud Engine", "status": "available" }
```

### GET /api/media — list uploaded videos

```bash
curl https://stream.nigraantv.xyz/api/media \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{
  "success": true,
  "media": [
    {
      "id": "b7c1e2a4-....",
      "title": "First News",
      "fileName": "9f3a....mp4",
      "size": 1234567,
      "uploadedAt": "2026-11-30T18:00:00.000Z"
    }
  ]
}
```

Media is addressed only by its server-generated `id`. There is no
endpoint that serves files by path — a path can never be supplied by
the client.

### POST /api/media/upload — upload a video

Multipart form, field name `video`. Optional form field `title`.
Allowed extensions: `.mp4`, `.mov`, `.mkv`, `.webm`. Max file size
2 GB. The file's actual content is verified with `ffprobe` — a
non-video file renamed to `.mp4` is rejected (`400`) and deleted.

```bash
curl -X POST https://stream.nigraantv.xyz/api/media/upload \
  -H "Authorization: Bearer <API_TOKEN>" \
  -F "title=First News" \
  -F "video=@news.mp4"
```

Response `201`:

```json
{
  "success": true,
  "message": "Video uploaded successfully",
  "media": { "id": "...", "title": "First News", "fileName": "...mp4", "size": 1234567, "uploadedAt": "..." }
}
```

Errors: `400` no file / unsupported extension / not a valid video,
`401` missing or wrong token, `429` upload rate limit.

### GET /api/playlist — get the saved playlist

```bash
curl https://stream.nigraantv.xyz/api/playlist \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{ "success": true, "playlist": [ { "id": "...", "title": "...", "fileName": "...", "size": 0, "uploadedAt": "..." } ] }
```

The playlist is an ordered array of media items, persisted in
`data/playlist.json` — it survives server restarts.

### PUT /api/playlist — replace the playlist

Body: `{ "mediaIds": ["<id>", "<id>", ...] }`. Order is exactly the
order of the supplied IDs (duplicates are removed). Every ID must
exist in the media library, otherwise `400`. Rejected with `409`
while a broadcast is running — stop the broadcast first.

```bash
curl -X PUT https://stream.nigraantv.xyz/api/playlist \
  -H "Authorization: Bearer <API_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"mediaIds":["MEDIA_ID_1","MEDIA_ID_2"]}'
```

Response `200`:

```json
{ "success": true, "message": "Playlist saved", "playlist": [ ... ] }
```

### POST /api/broadcast/start — start continuous playout

Streams the playlist in a loop (`-stream_loop -1`) to Facebook AND
YouTube simultaneously (FFmpeg `tee` muxer, RTMPS, FIFO recovery),
25 fps H.264 (`-b:v 3500k`) + AAC, with the news graphics burned in
(scrolling Urdu ticker, breaking banner, reporter lower-thirds, and
the Nigraan TV logo overlay when `assets/nigraan_logo.png` exists).
Requires a non-empty playlist, both `FACEBOOK_RTMPS_URL` and
`YOUTUBE_RTMPS_URL` configured on the server, and the graphics font
(`GRAPHICS_FONT_PATH`) installed — a missing font fails the start
with `400` instead of streaming without graphics.

```bash
curl -X POST https://stream.nigraantv.xyz/api/broadcast/start \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200` (note: this means the FFmpeg process started, not
that either platform is live — see the status table below):

```json
{
  "success": true,
  "message": "Broadcast process started.",
  "status": "starting",
  "privacyApplied": false,
  "privacyMessage": "YouTube privacy not configured — the stream is live with YouTube's default visibility. Set the YouTube OAuth tokens in the server .env to enable privacy control.",
  "privacyDetails": {
    "youtube": { "applied": false, "reason": "tokens_not_configured" },
    "facebook": { "applied": false, "reason": "not_supported_via_rtmp" }
  },
  "destinations": [
    { "name": "facebook", "configured": true, "status": "connection_unverified" },
    { "name": "youtube", "configured": true, "status": "connection_unverified" }
  ]
}
```

Optional body: `{ "privacy": "public" | "unlisted" | "private" }`
(default `"public"`; any other value → `400 { "success": false,
"message": "privacy must be one of: public, unlisted, private" }`).
When the three YouTube OAuth tokens are configured in the server
`.env`, the server creates the YouTube live broadcast with the
requested privacy via the YouTube Live Streaming API (find the live
stream by stream-name → `liveBroadcasts.insert` → `liveBroadcasts.bind`)
BEFORE FFmpeg spawns. `privacyApplied` is `true` ONLY when the
platform API confirms the privacy was set — never merely because the
stream started or because `"public"` is the default. If the tokens
are missing, the API call fails, or no matching live stream is
found, the RTMP stream still starts and `privacyApplied` is `false`
with a `privacyMessage` that says exactly what happened (see the
message table in `V101-CONTRACT.md` §4.4). Facebook privacy is NOT
applied in v1.0.1: an RTMP push cannot set it, so the Facebook
stream always uses the Page's default audience
(`facebook.reason: "not_supported_via_rtmp"`); the Facebook tokens
are stored, not used. `privacyDetails` is included in every start
response.

Per-destination delivery is NEVER confirmed by this API — a single
encoded frame does not prove both platforms received it. Confirm on
YouTube Live Control Room and Facebook Live Producer before calling
a stream live.

Errors: `400` empty playlist / missing video file / destinations not
configured / graphics font missing, `409` broadcast already running,
`500` FFmpeg could not start.

### GET /api/broadcast/status — broadcast status (honest)

```bash
curl https://stream.nigraantv.xyz/api/broadcast/status \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{
  "success": true,
  "status": "live",
  "startedAt": "2026-11-30T18:00:00.000Z",
  "lastError": null,
  "playlistCount": 2,
  "breakingActive": false,
  "destinations": [
    { "name": "facebook", "configured": true },
    { "name": "youtube", "configured": true }
  ]
}
```

`status` values:

| Value | Meaning |
|---|---|
| `offline` | No broadcast running. `startedAt` is `null`. |
| `starting` | FFmpeg process created, spawn not yet confirmed. |
| `sending` | FFmpeg spawned, frames not yet proven flowing. |
| `live` | FFmpeg has encoded at least 100 frames (4s of video) and frames are still advancing. This means video is actually flowing out of the encoder — it does NOT prove Facebook or YouTube received it. Per-destination delivery must be confirmed on the platforms. This is the only state that means "on air" as far as this API can tell. |
| `error` | FFmpeg failed or exited. `lastError` holds the real reason. `startedAt` is `null`. |
| `stopping` | Stop was requested, FFmpeg is shutting down. |

`startedAt` is cleared whenever the broadcast is not running (it is
never stale). `breakingActive` is `true` while the breaking child is
the current FFmpeg process (see Breaking news below); `startedAt` is
the ORIGINAL broadcast start time and is NOT reset by a breaking
interrupt. The status response no longer includes FFmpeg's log
(`recentLog` was removed in Phase 6) — raw logs never leave the
server, because they can contain publishing URLs.

### How "live" is decided (and how a dead stream fails honestly)

A `frame=` progress line alone does NOT prove a stream is live: with
the tee FIFO, FFmpeg keeps encoding — and keeps printing frame= lines
— while every destination is unreachable, because frames pile up in
the FIFOs. Measured: with both destinations unreachable, the encoder
stalls at **25 frames** (~1s of video) when the tee FIFOs fill. So:

- `live` requires **100 frames encoded** (4x margin over the 25-frame
  stall point) and still advancing. A stream to dead destinations
  never reaches it — it stays `sending`, never `live`.
- **Stall detector:** if no new frame is encoded for **30s** while a
  broadcast is running, the status becomes `error` and FFmpeg is
  killed. `lastError` names the failed destinations, e.g.
  `Stream stalled — no new frames for 30s; destinations failed:
  facebook (Connection refused), youtube (Connection refused)`.
  The 30s window (not 15s) is deliberate: when ONE destination dies,
  the tee's blocked FIFO throttles the encoder to ~1 frame per 13s,
  so a shorter window would false-positive on a stream that is still
  delivering to the other destination. FFmpeg progress lines are
  `\r`-separated, not `\n` — the server normalises them, so a
  stream that produces no `\n` output after startup (hanging
  destinations) still has its frames counted and still stalls out.
- **60s watchdog (backstop):** if the status is still `starting` /
  `sending` 60s after the start, the broadcast fails with a timeout
  error. A slow encoder legitimately needs up to ~30s to reach 100
  frames, so the watchdog is 60s, not 30s.
- **Crash recovery:** if the server process is killed (SIGKILL /
  power loss), its FFmpeg child survives as an orphan and keeps
  streaming. On startup the server kills any FFmpeg whose command
  line references this engine's playlist file, so a restart can never
  produce duplicate streams. A restart never auto-resumes a
  broadcast — the status after a reboot is always `offline`.

### GET /api/broadcast/destinations — configured destinations

```bash
curl https://stream.nigraantv.xyz/api/broadcast/destinations \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{
  "success": true,
  "destinations": [
    { "name": "facebook", "configured": true },
    { "name": "youtube", "configured": false }
  ]
}
```

Only the name and whether each destination is configured are
returned. Stream keys and publishing URLs are never returned.

### GET /api/graphics — graphics settings

```bash
curl https://stream.nigraantv.xyz/api/graphics \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{
  "success": true,
  "graphics": {
    "ticker": "نگراان TV عوام کی آواز",
    "breaking": "",
    "reporter": "",
    "location": "",
    "logoConfigured": true,
    "reporterSettings": {
      "name": "",
      "location": "",
      "photo": null,
      "bgRemoved": false,
      "bgMode": "none",
      "replaceColor": null,
      "keyColor": null,
      "keyTolerance": 0.30,
      "position": { "x": 0.014, "y": 0.125 },
      "scale": 1.0,
      "hidden": false,
      "fontId": "jameel_kasheeda",
      "showName": true
    },
    "photoConfigured": false
  }
}
```

`reporterSettings` is the full stored `reporter.json` object
(defaults filled in on a fresh server). `photoConfigured` is `true`
only when the photo file exists on disk AND `reporter.photo` is set.

### PUT /api/graphics — update graphics settings

Body: any of `{ "ticker", "breaking", "reporter", "location" }`
(strings only; ticker max 500 chars, others max 120). The values
are written to `data/graphics/*.txt`, which FFmpeg reads with
`textfile` + `reload=1` — so a change applies to the running stream
without restarting FFmpeg. (Mid-stream reload has not been verified
live yet — no real RTMP destination exists for testing.)

```bash
curl -X PUT https://stream.nigraantv.xyz/api/graphics \
  -H "Authorization: Bearer <API_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"ticker":"...","breaking":"...","reporter":"...","location":"..."}'
```

Response `200`:

```json
{ "success": true, "message": "Graphics settings saved.", "graphics": { ... } }
```

Errors: `400` invalid data (non-string / array body), `401` missing
or wrong token.

#### Reporter settings — the `reporter` object (v1.0.1)

`PUT /api/graphics` additionally accepts `reporter` as a JSON object
(same key as the legacy string field — a string means the legacy
reporter name, an object means the settings below). It is validated
as a whole (any invalid field → `400 { "success": false, "error":
"<field>: <reason>" }` and NOTHING is written) and stored in
`data/graphics/reporter.json`; `reporter.name` / `reporter.location`
are also written to `reporter.txt` / `location.txt` so the two write
paths can never disagree. A `PUT` that sends only legacy fields never
touches `reporter.json` except for the name/location sync; a `PUT`
that sends only `reporter` never touches `ticker.txt` /
`breaking.txt`. Missing fields keep their stored values (merge);
send `photo: null` to clear the stored photo metadata (this does NOT
delete the photo file — use the DELETE endpoint below).

| Field | Type | Range / allowed values | Default |
|---|---|---|---|
| `name` | string | max 120 chars | `""` |
| `location` | string | max 120 chars | `""` |
| `photo` | object \| null | exactly the §1.3 photo shape; `fileName` MUST be `"reporter_photo.png"` | `null` |
| `bgRemoved` | boolean | | `false` |
| `bgMode` | string enum | `"none"` \| `"remove"` \| `"replace"` \| `"chroma"` | `"none"` |
| `replaceColor` | string \| null | `"#RRGGBB"` | `null` |
| `keyColor` | integer \| null | ARGB int `0xFF000000`–`0xFFFFFFFF` | `null` |
| `keyTolerance` | number | `0.05`–`0.60` | `0.30` |
| `position` | object | `{ "x": 0.0–1.0, "y": 0.0–1.0 }` (both required when sent; absolute fractions, not offsets) | `{ "x": 0.014, "y": 0.125 }` |
| `scale` | number | `0.2`–`4.0` | `1.0` |
| `hidden` | boolean | | `false` |
| `fontId` | string | non-empty, max 64 chars (stored for the app UI; the server always renders with `GRAPHICS_FONT_PATH`) | `"jameel_kasheeda"` |
| `showName` | boolean | `false` = photo without the name plate | `true` |

Unknown fields inside `reporter` are ignored. A client-supplied
`photo` object is metadata only — the server never trusts a
client-sent `fileName` for the overlay path; the overlay always reads
`data/graphics/reporter_photo.png`.

When a photo is configured and shown, it is overlaid top-left with
alpha (`format=rgba`, `overlay=...:format=auto`) at pixel geometry
computed at broadcast start from the stored fractions × the playlist
frame size probed with `ffprobe` (fallback 1280×720): at 1280×720 the
photo is 232×251 px at (18, 90), the name plate sits directly below
it (height 42 px), and the legacy bottom reporter/location
lower-thirds are disabled so the name does not appear twice. When no
photo is configured the legacy lower-thirds are unchanged (v1.0.0
behaviour). If a photo is configured but its file is missing or
unreadable at broadcast start, the start fails with `400` instead of
streaming without the configured photo. The server never does
background removal — it stores the app's cutout byte-for-byte.

### POST /api/graphics/reporter/photo — upload a reporter photo

Multipart form, field name `photo` (exactly one file). Optional form
field `name` (reporter display name, max 120 chars; stored as
`reporter.name`). Allowed: PNG or JPEG only (extension AND magic
bytes checked — a non-image renamed to `.png`/`.jpg` is rejected
`400`). Max size 10 MB. The stored file is always
`data/graphics/reporter_photo.png` (one fixed file; a re-upload
replaces it atomically, no orphans). The server stores the received
bytes byte-for-byte — it does NOT matte, re-encode, or remove
backgrounds. The photo metadata is recorded in `reporter.json` in
the same request. A replace is allowed while a broadcast is running;
the running stream keeps the photo it started with. Upload rate
limit applies (10 / hour / IP, shared with video uploads).

```bash
curl -X POST https://stream.nigraantv.xyz/api/graphics/reporter/photo \
  -H "Authorization: Bearer <API_TOKEN>" \
  -F "photo=@reporter-cutout.png" \
  -F "name=Rai Ghulam Jillani Bhatti"
```

Response `201`:

```json
{
  "success": true,
  "message": "Reporter photo uploaded successfully",
  "photo": {
    "fileName": "reporter_photo.png",
    "width": 1024,
    "height": 1106,
    "size": 812340,
    "hasAlpha": true,
    "uploadedAt": "2026-12-01T08:30:00.000Z"
  }
}
```

`width`/`height` are read from the image header, not trusted from
the client; `hasAlpha` is `true` only when the stored PNG actually
contains an alpha channel (a JPEG upload: `false`).

Errors: `400` no `photo` part / unsupported extension / not a valid
image / over 10 MB, `401` missing or wrong token, `429` upload rate
limit.

### DELETE /api/graphics/reporter/photo — remove the reporter photo

Removes the stored file and sets `reporter.photo` to `null` in
`reporter.json`. Idempotent: `200` with the same body even when no
photo exists. Auth + general rate limiter apply.

```bash
curl -X DELETE https://stream.nigraantv.xyz/api/graphics/reporter/photo \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{ "success": true, "message": "Reporter photo removed." }
```

### POST /api/broadcast/stop — stop the broadcast

```bash
curl -X POST https://stream.nigraantv.xyz/api/broadcast/stop \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{ "success": true, "message": "Stop signal sent", "status": "stopping" }
```

If nothing is running: `200 { "success": true, "message": "No active broadcast", "status": "offline" }`.

### Breaking news — POST /api/breaking/start, POST /api/breaking/stop, GET /api/breaking/status

Breaking news INTERRUPTS the running playlist loop: the current
playlist FFmpeg is stopped, the breaking clip(s) play, then the
playlist loop RESUMES automatically from the top (the exact resume
position inside the playlist is NOT preserved). Breaking works ONLY
while a broadcast is running. While breaking is active,
`PUT /api/playlist` is rejected with `409`, `POST
/api/broadcast/start` returns `409`, and `POST /api/broadcast/stop`
stops breaking AND the broadcast (final status `offline`). The
honest-live rules apply to the breaking child too (100-frame gate,
30 s stall detector); if the breaking child stalls or exits with an
error, the status becomes `error` with `lastError` and the playlist
is NOT silently resumed — the operator restarts via the API. The
breaking clips play WITHOUT `-stream_loop -1` (a finite concat run:
intro once + breaking clip × `repeat`); its exit code `0` is the
"breaking finished" signal that triggers the playlist resume. The
normal graphics graph applies during breaking (ticker, breaking
banner from `breaking.txt`, reporter block) — the app sets the
breaking headline via `PUT /api/graphics` before or with the start
call; the server never invents headline text.

#### POST /api/breaking/start

Body: `{ "mediaIds": ["<id>", ...], "introMediaId": "<id>" | null, "repeat": 1 }`.
`mediaIds`: 1–10 existing media-library ids (duplicates removed,
order kept). `introMediaId`: an existing media id played ONCE before
the breaking clips (`null` / absent = no intro). `repeat`: integer
`1`–`10`, default `1`.

```bash
curl -X POST https://stream.nigraantv.xyz/api/breaking/start \
  -H "Authorization: Bearer <API_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{"mediaIds":["MEDIA_ID"],"introMediaId":"INTRO_ID","repeat":2}'
```

Response `200`:

```json
{
  "success": true,
  "message": "Breaking news started.",
  "breaking": {
    "status": "playing",
    "mediaIds": ["MEDIA_ID"],
    "introMediaId": "INTRO_ID",
    "repeat": 2,
    "currentRepeat": 1,
    "startedAt": "2026-12-01T08:30:00.000Z"
  }
}
```

Errors: `400` bad body (empty/unknown `mediaIds`, unknown
`introMediaId`, `repeat` out of range, wrong types), `409` no
broadcast running (`"No active broadcast — start the broadcast
first"`) or breaking already active, `500` breaking FFmpeg could
not start.

#### POST /api/breaking/stop

No body. Stops the breaking clips and resumes the playlist loop.
Idempotent: with nothing active it returns `200 { "success": true,
"message": "No active breaking news", "breaking": { "status": "idle"
} }` — including when no broadcast is running at all.

```json
{
  "success": true,
  "message": "Breaking news stopped, playlist resumed.",
  "breaking": { "status": "idle" }
}
```

#### GET /api/breaking/status

```json
{
  "success": true,
  "breaking": {
    "active": true,
    "status": "playing",
    "mediaIds": ["MEDIA_ID"],
    "introMediaId": "INTRO_ID",
    "repeat": 2,
    "currentRepeat": 1,
    "startedAt": "2026-12-01T08:30:00.000Z"
  }
}
```

When idle: `"active": false, "status": "idle"` and `mediaIds: []`,
`introMediaId: null`, `repeat: 1`, `currentRepeat: 0`,
`startedAt: null`. `status` values: `"idle"` | `"playing"` only.

## Common errors

| Code | Meaning |
|---|---|
| `400` | Bad request (validation message in `message`) |
| `401` | Missing or wrong Bearer token |
| `409` | Conflict (broadcast running / playlist change during broadcast) |
| `429` | Rate limit (see above) |
| `500` | Server misconfiguration (e.g. FFmpeg could not start) |

## Phase 6 + 7 — implemented (Facebook + YouTube + graphics)

- Simultaneous streaming to Facebook and YouTube via the FFmpeg
  `tee` muxer (RTMPS only, FIFO recovery, one destination failing
  does not stop the other).
- `FACEBOOK_RTMPS_URL` / `YOUTUBE_RTMPS_URL` replace the single
  `RTMP_URL` (removed) in the server environment.
- `GET /api/broadcast/destinations` — per-destination configuration.
- Status gains `starting` / `sending` values; `live` means frames
  flowing into the tee muxer only — per-destination delivery is NOT
  verified by this API. The start response reports each destination
  as `connection_unverified`.
- `GET` / `PUT /api/graphics` — ticker, breaking headline, reporter
  name/location; burned into the stream with FFmpeg drawtext/drawbox
  (Urdu shaping, Noto Naskh Arabic font) plus the Nigraan TV logo
  overlay when `assets/nigraan_logo.png` exists.
- The status response no longer includes FFmpeg's log.
- The Flutter app must NOT hardcode the `API_TOKEN` in the APK —
  production auth is individual login plus short-lived credentials
  (Phase 6 decision).

## v1.0.1 — implemented (reporter photo, breaking news, privacy)

- `POST /api/graphics/reporter/photo` + `DELETE
  /api/graphics/reporter/photo` — reporter photo upload (PNG/JPEG,
  10 MB, magic-byte checked, stored byte-for-byte at the single fixed
  path `data/graphics/reporter_photo.png`) and idempotent removal.
- `PUT` / `GET /api/graphics` gain the `reporter` settings object
  (`data/graphics/reporter.json`, synced to `reporter.txt` /
  `location.txt`); `GET` gains `reporterSettings` +
  `photoConfigured`. The photo is overlaid with alpha
  (`format=rgba`, `overlay=...:format=auto`) at geometry probed from
  the playlist frame size; the legacy bottom lower-thirds are
  disabled while the photo is shown.
- Breaking news: `POST /api/breaking/start`, `POST
  /api/breaking/stop` (idempotent), `GET /api/breaking/status`;
  `GET /api/broadcast/status` gains `breakingActive`. A breaking run
  interrupts the playlist loop and the playlist resumes from the top
  when it finishes; a failed breaking child reports `error` and does
  NOT silently resume.
- Broadcast start gains optional `privacy` (`public` / `unlisted` /
  `private`) and always returns `privacyApplied`, `privacyMessage`
  and per-destination `privacyDetails`. YouTube privacy is applied
  via the Live Streaming API when the three YouTube OAuth tokens are
  configured; Facebook privacy is NOT applied in v1.0.1 (RTMP cannot
  set it). `privacyApplied` is `true` only on platform-confirmed
  success — including the deliberate rule that `public` + no tokens
  is `false`.
- Secret scrubbing covers the five privacy tokens
  (`YOUTUBE_OAUTH_CLIENT_ID` / `YOUTUBE_OAUTH_CLIENT_SECRET` /
  `YOUTUBE_OAUTH_REFRESH_TOKEN` / `FACEBOOK_PAGE_ID` /
  `FACEBOOK_PAGE_ACCESS_TOKEN`) in addition to the API token and both
  publishing URLs.
- Server tests: `npm test` runs the plain-Node suites in `test/`
  (`reporter.test.js`, `breaking.test.js`, `privacy.test.js`) against
  disposable engine copies with a stub ffmpeg.
