# Nigraan Cloud Engine — API Reference

Base URL (production): `https://stream.nigraantv.xyz`
(local test: `http://127.0.0.1:3000`)

All `/api/*` endpoints require an `Authorization: Bearer <token>`
header. There are **two tokens** (v1.0.2, clean break from the old
single token — see "Authentication" below):

- `API_TOKEN_OPERATOR` — full control (start/stop, uploads, playlist,
  graphics, deletes).
- `API_TOKEN_READONLY` — GET-only: status, destinations, media list,
  graphics read, preview, health. A read-only token on a mutating
  route gets `403 { "success": false, "message": "Read-only token
  cannot perform this action" }`.

The old single `API_TOKEN` is **ignored** — it grants nothing. If
you are migrating from v1.0.1, generate two new tokens and put them
in the server `.env` as `API_TOKEN_OPERATOR` /
`API_TOKEN_READONLY`; the app's Settings must be updated with the
right token for its role (operator for control, read-only for
monitoring). The server refuses to start without both tokens set.
(The curl examples below write `<API_TOKEN>` as shorthand for
whichever token the call needs — operator for mutations, either for
GETs.)

`GET /health` is public.

Every response is JSON with a `success` boolean. Errors also return a
`message` string. The API tokens and both publishing URLs (Facebook /
YouTube, including their stream keys) never appear in any response,
log line, or error message — the server scrubs them before storing or
returning FFmpeg output.

## Rate limits

- General: 600 requests / 15 min / IP on all `/api/*` routes.
  Exceeding it returns `429 { "success": false, "message": "Too many requests, please try again later" }`.
- Uploads: 10 uploads / hour / IP on `POST /api/media/upload` and
  `POST /api/graphics/reporter/photo` (shared bucket).
  Exceeding it returns `429 { "success": false, "message": "Too many uploads, please try again later" }`.
- `/health` is rate-limited too (v1.0.2): 120 requests / min / IP.
  Exceeding it returns `429` with the same body.
- Tunable with env vars (see DEPLOY.md): `RATE_LIMIT_GENERAL_MAX` /
  `RATE_LIMIT_GENERAL_WINDOW_MS` (defaults 600 / 15 min),
  `RATE_LIMIT_UPLOAD_MAX` / `RATE_LIMIT_UPLOAD_WINDOW_MS` (defaults
  10 / 1 hour), and `RATE_LIMIT_HEALTH_MAX` /
  `RATE_LIMIT_HEALTH_WINDOW_MS` (defaults 120 / 1 min).

## Endpoints

### GET /health — public

```bash
curl https://stream.nigraantv.xyz/health
```

Response `200`:

```json
{ "success": true, "service": "Nigraan Cloud Engine", "status": "available", "broadcastState": "live" }
```

`broadcastState` is honest: `"live"` | `"sending"` | `"error"` |
`"offline"`. It is `"error"` / `"offline"` when the broadcast is
down even though the HTTP service itself is up — do not read
`"status": "available"` as "the broadcast is fine".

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
      "uploadedAt": "2026-11-30T18:00:00.000Z",
      "durationSec": 120.5,
      "width": 1280,
      "height": 720,
      "fps": 25,
      "codec": "h264",
      "hasAudio": true
    }
  ],
  "storage": {
    "usedBytes": 1234567,
    "quotaBytes": 157286400000,
    "freeBytes": 157285165433
  }
}
```

`durationSec`, `width`, `height`, `fps`, `codec`, `hasAudio` are
the ffprobe metadata stored at upload (v1.0.2); they are absent on
media uploaded before v1.0.2. `storage` is the quota picture:
`usedBytes` is the sum of the library sizes, `quotaBytes` is
`MEDIA_QUOTA_MB` in bytes (default 150000 MB), `freeBytes` is the
remaining quota headroom (quota − used, never negative).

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
`401` missing or wrong token, `403` read-only token, `413` quota or
disk-full refusal (`{ "error": "quota_exceeded" | "disk_full" }`) or
oversize upload (`{ "error": "upload_too_large" }`), `429` upload
rate limit.

Uploads are refused with `413` when: used storage is at or over 90%
of the quota, the disk has under 5 GB free (`DISK_FREE_MIN_MB`,
default 5120), or the single upload would exceed the quota. A
refusal also fires a failure alert when alerts are configured (see
Failure alerts below).

### DELETE /api/media/:id — delete a video (operator only)

Removes the file AND the library entry.

```bash
curl -X DELETE https://stream.nigraantv.xyz/api/media/<MEDIA_ID> \
  -H "Authorization: Bearer <API_TOKEN_OPERATOR>"
```

Response `200`:

```json
{ "success": true, "message": "Media deleted.", "media": { "id": "..." } }
```

Errors: `404` unknown id, `409 { "success": false, "error":
"in_playlist", "message": "Remove this video from the playlist
before deleting it." }` when the media is in the active playlist
(remove it from the playlist first, then delete), `401` missing or
wrong token, `403` read-only token.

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
exist in the media library, otherwise `400`. An empty array is
rejected with `400` (`mediaIds must not be empty`). Rejected with `409`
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
    { "id": "facebook", "state": "unknown", "bytesSent": 0, "lastFrameAt": null, "lastError": null, "configured": true },
    { "id": "youtube", "state": "unknown", "bytesSent": 0, "lastFrameAt": null, "lastError": null, "configured": true }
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
configured / graphics font missing, `403` read-only token, `409`
broadcast already running, or broadcast already starting (`{
"error": "starting" }` — a second concurrent start), `500` FFmpeg
could not start. YouTube privacy calls time out after 10 s each;
a privacy failure never blocks going live.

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
    { "id": "facebook", "state": "live", "bytesSent": 12345678, "lastFrameAt": "2026-11-30T18:00:05.000Z", "lastError": null, "configured": true },
    { "id": "youtube", "state": "live", "bytesSent": 12345678, "lastFrameAt": "2026-11-30T18:00:05.000Z", "lastError": null, "configured": true }
  ],
  "allDestinationsLive": true,
  "alertsConfigured": false
}
```

Per-destination health (v1.0.2): each destination reports
`{ id, state, bytesSent, lastFrameAt, lastError }` (`configured` is
an extra). `state` is `"unknown"` (not yet proven) | `"live"`
(bytes flowing) | `"recovering"` (FIFO errors, FFmpeg is retrying)
| `"dead"` (gave up after 6 failed recoveries — detached, and an
alert fired). `bytesSent` is the encoder's total muxed bytes while
that destination was live (the tee sends the same bytes to each
slave; there is no per-socket byte counter in FFmpeg's progress
output), cumulative across detach/respawn. `allDestinationsLive`
is true only when every configured destination is `"live"`.
`alertsConfigured` is true when `ALERT_NTFY_TOPIC` or
`ALERT_WEBHOOK_URL` is set.

Top-level `live` means the encoder is running AND at least one
destination is receiving. If every destination is dead the status
reports `"error"` even while the encoder is still running — the
stream is reaching nobody.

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
- **Per-destination health (v1.0.2):** each tee slave is tracked
  separately from FFmpeg's FIFO lines. A destination whose FIFO
  reports open failures is `recovering`; after 6 failed recoveries
  it is `dead`, an alert fires, and the encode is **respawned
  without it** so its blocked FIFO stops throttling the healthy
  destination — the healthy one keeps full frame rate and its
  `bytesSent` keeps growing. A dead destination is retried every 5
  minutes (respawn with all destinations); if it fails again it is
  detached again. A `recovering` destination with no FIFO error for
  30 s while frames advance is `live` again.
- **60s watchdog (backstop):** if the status is still `starting` /
  `sending` 60s after the start, the broadcast fails with a timeout
  error. A slow encoder legitimately needs up to ~30s to reach 100
  frames, so the watchdog is 60s, not 30s.
- **Crash recovery:** if the server process is killed (SIGKILL /
  power loss), its FFmpeg child survives as an orphan and keeps
  streaming. On startup the server kills any FFmpeg whose command
  line references this engine's playlist file — BOTH the playlist
  list and the breaking list — so a restart can never produce
  duplicate streams. A restart **auto-resumes** a broadcast that was
  live (v1.0.2): `data/broadcast-state.json` records `wasLive` +
  playlist + current item + offset, and the engine resumes it at
  that exact position (bounded retries with backoff, max 5, then
  `error` + alert). An explicit API stop clears `wasLive`, so a
  deliberate stop never auto-resumes.

### GET /api/broadcast/destinations — per-destination health

```bash
curl https://stream.nigraantv.xyz/api/broadcast/destinations \
  -H "Authorization: Bearer <API_TOKEN>"
```

Response `200`:

```json
{
  "success": true,
  "destinations": [
    { "id": "facebook", "state": "live", "bytesSent": 12345678, "lastFrameAt": "...", "lastError": null, "configured": true },
    { "id": "youtube", "state": "dead", "bytesSent": 12345678, "lastFrameAt": "...", "lastError": "Connection refused", "configured": true }
  ]
}
```

The same per-destination objects as in the status response (see
above). Only the name, state, byte count, last-frame time and last
error are returned. Stream keys and publishing URLs are never
returned.

### GET /api/broadcast/preview — live preview snapshot (v1.0.2)

Returns a fresh JPEG snapshot of the current program. Operator OR
read-only token.

```bash
curl https://stream.nigraantv.xyz/api/broadcast/preview \
  -H "Authorization: Bearer <API_TOKEN>" \
  --output preview.jpg
```

Response `200`: `image/jpeg` bytes, with `X-Preview-At` (ISO
timestamp of the capture) and `X-Preview-State: live | idle`
headers. While a broadcast is running the frame is taken at the
current playlist/breaking position; while idle it is the first
frame of the current playlist item. One frame on demand, cached
5 s — no second encode runs. The frame is extracted from the
source clip; the burned-in graphics (ticker, reporter plate, logo)
are NOT composited into the preview.

Response `503` when no frame can be produced (no playlist item):
`{ "success": false, "error": "No preview frame available" }` —
never a fake frame.

### Failure alerts (v1.0.2)

When `ALERT_NTFY_TOPIC` (ntfy.sh, no account) and/or
`ALERT_WEBHOOK_URL` is set in the server `.env`, the server sends
an alert `{ title, message, severity, at }` (JSON to the webhook;
JSON body + `Title`/`Priority` headers to ntfy.sh) on:

- broadcast `error` (FFmpeg exit, connect timeout, resume failure
  after breaking),
- stall detected (no new frames for 30 s),
- destination `dead` (gave up after 6 failed recoveries),
- disk-full / quota refusal (upload refused with 413),
- auto-resume failure (retries exhausted).

Rate-limited: max 1 alert per 5 min per kind (no spam).
`GET /api/broadcast/status` reports `alertsConfigured` so the app
can show whether alerts are on. No alert configuration lives in
the app.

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

If the broadcast is still starting (the YouTube privacy call is
pending): `409 { "success": false, "error": "starting", "message":
"Broadcast is starting — stop will be available once it is running"
}` — the start is not cancelled; stop again once it is running.

### Breaking news — POST /api/breaking/start, POST /api/breaking/stop, GET /api/breaking/status

Breaking news INTERRUPTS the running playlist loop: the current
playlist FFmpeg is stopped, the breaking clip(s) play, then the
playlist loop RESUMES automatically **at the exact interrupted
position** (v1.0.2 — the v1.0.1 restart-from-the-top behaviour is
superseded; the resume seeks into the clip with `-ss`). Breaking
works ONLY while a broadcast is running. While breaking is active,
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
    "startedAt": "2026-12-01T08:30:00.000Z",
    "resumePosition": { "mediaId": "PLAYLIST_ID", "offsetSec": 12.5 }
  }
}
```

`currentRepeat` is computed from the actual repeat position (intro
+ clip durations vs elapsed time), not stuck at 1.
`resumePosition` is the exact playlist item + offset the broadcast
will resume at when breaking ends (null before any breaking run).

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
    "startedAt": "2026-12-01T08:30:00.000Z",
    "resumePosition": { "mediaId": "PLAYLIST_ID", "offsetSec": 12.5 }
  }
}
```

When idle: `"active": false, "status": "idle"` and `mediaIds: []`,
`introMediaId: null`, `repeat: 1`, `currentRepeat: 0`,
`startedAt: null`, `resumePosition` is the last interruption point
(or `null` when no breaking run has happened yet). `status`
values: `"idle"` | `"playing"` only.

## Common errors

| Code | Meaning |
|---|---|
| `400` | Bad request (validation message in `message`) |
| `401` | Missing or wrong Bearer token |
| `403` | Read-only token on a mutating route |
| `409` | Conflict (broadcast running / playlist change during broadcast / media in playlist / broadcast starting) |
| `413` | Quota or disk-full refusal, or oversize upload (see `error` field) |
| `429` | Rate limit (see above) |
| `500` | Server misconfiguration (e.g. FFmpeg could not start) |
| `503` | Preview unavailable (no frame can be produced) |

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

## v1.0.2 — implemented (P0 fixes)

- **Two tokens, clean break:** `API_TOKEN_OPERATOR` (full) +
  `API_TOKEN_READONLY` (GET-only). The old single `API_TOKEN` is
  ignored; the server refuses to start without both. Read-only
  mutations get `403`. The server binds `127.0.0.1` by default
  (`HOST` env) and `trust proxy` is `1` only when
  `TRUST_PROXY=true`.
- **Per-destination health:** `GET /api/broadcast/status` and `GET
  /api/broadcast/destinations` return `{ id, state, bytesSent,
  lastFrameAt, lastError }` per destination plus
  `allDestinationsLive`; a dead destination is detached (encode
  respawned without it) so the healthy one keeps full frame rate,
  and retried every 5 minutes. Top-level `live` requires at least
  one destination receiving.
- **Live preview:** `GET /api/broadcast/preview` returns one fresh
  JPEG (`image/jpeg`, `X-Preview-At`, `X-Preview-State: live |
  idle`), cached 5 s; `503` JSON when no frame can be produced.
- **Failure alerts:** ntfy.sh + optional generic webhook
  (`ALERT_NTFY_TOPIC`, `ALERT_WEBHOOK_URL`), rate-limited to 1 per
  5 min per kind; `alertsConfigured` in the status response.
- **Auto-resume:** `data/broadcast-state.json` persists `wasLive` +
  playlist + item + offset; a crash/reboot resumes the broadcast
  at that exact position (max 5 attempts with backoff, then `error`
  + alert). `/health` gains honest `broadcastState` and is
  rate-limited. `uncaughtException` / `unhandledRejection` handlers
  + `server.on('error')` added.
- **Media delete + quota:** `DELETE /api/media/:id` (operator only,
  `409 {error:"in_playlist"}`); `MEDIA_QUOTA_MB` (default 150000);
  `GET /api/media` gains `storage: { usedBytes, quotaBytes,
  freeBytes }`; uploads refused with `413` at ≥90% quota, < 5 GB
  disk free, or over-quota; oversize uploads are `413`, not `400`.
  Corrupt `media.json` / `playlist.json` logs loudly and recovers
  from / preserves a `.bak`, never silently resets to empty.
- **Exact breaking resume:** the playlist resumes at the exact item
  + offset (`-ss` seek) after breaking; `GET /api/breaking/status`
  gains `resumePosition`; `currentRepeat` is computed from the
  actual repeat position.
- **Normalisation:** ffprobe metadata (`durationSec`, `width`,
  `height`, `fps`, `codec`, `hasAudio`) stored at upload and exposed
  by `GET /api/media`; every clip is normalised to 1280×720 / 25 fps
  / yuv420p / AAC stereo inside the single encode. Reporter plate
  height uses the frame height (42/720 of `frameH`); the frame-size
  probe is cached per file.
- **Race / hygiene fixes:** double-start race closed with a
  `starting` flag (stop during starting → `409
  {error:"starting"}`); the orphan sweep matches BOTH the playlist
  and breaking list files; `PUT /api/playlist` rejects an empty
  array; `stderrBuffer` is capped; stale `*.tmp` files are swept on
  startup; the dead `zod` dependency is removed.
- Server tests: `npm test` now also runs `test/v102.test.js`
  (double-start race, per-destination detach, media delete + quota
  + 413, exact resume, auth matrix, orphan sweep, normalisation,
  auto-resume, alerts, honest `/health`, preview, corrupt JSON
  recovery).

## v1.0.3 — implemented (free multi-server foundation: Phase 0 + Phase 1)

- **Persisted breaking state (§2.1):** `data/broadcast-state.json`
  gains `breaking: { active, headline, mediaIds, introMediaId, repeat,
  startedAt, resumePosition: { mediaId, offsetSec } }`, written on
  EVERY breaking transition (start / stop / finish). On process start
  a breaking run that was active at crash/shutdown is resumed by the
  auto-resume path: the playlist resumes at its stored position and
  the breaking run restarts from its first clip (a finite run has no
  mid-clip resume position — the playlist resume point is preserved
  underneath and the playlist resumes there when breaking
  finishes/stops). If the breaking media is missing, the breaking run
  is dropped and the playlist keeps playing. `breaking.txt` is still
  written as before. `GET /api/breaking/status` gains `headline`.
- **Clock-skew guard (§2.2):** at startup the engine checks the system
  clock against a trusted HTTPS time source (timeapi.io, fallback
  worldtimeapi.org, then Cloudflare trace; override with
  `CLOCK_TIME_URL`). Skew > 2 s → broadcast start and auto-resume are
  REFUSED with `503 { "error": "clock_skew" }` and `/health` reports
  `clockSkew: { status: "blocked", skewSec, source }`. While the check
  is still pending a start gets `503 { "error":
  "clock_check_pending" }`. If the time source is unreachable the
  skew is UNKNOWN and the engine starts anyway (fail-open on an
  unprovable check, fail-closed on a proven skew).
- **State export / import (§2.3, operator only):**
  `GET /api/state/export` returns `{ version: 1, exportedAt, media,
  playlist, broadcastState, graphics }` (never secrets).
  `POST /api/state/import` validates `version` + shape and restores
  media + playlist + broadcast state + graphics (`.tmp` + rename,
  `.bak` kept); refused with `409` while a broadcast is live. Media
  FILES are not in the export — records are restored and files come
  back via the R2 sync job (or a re-upload); a record whose file is
  missing fails honestly at broadcast start.
- **R2 shared media (§3, OPTIONAL):** when `R2_ACCOUNT_ID` /
  `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY` are set, uploads go to
  R2 first (`videos/<mediaId>.<ext>`), then the local cache; media
  records store `sha256`, `size`, `r2Key`, `r2Synced`. A background
  job (default every 5 min, `R2_SYNC_INTERVAL_MS`) downloads only
  missing/corrupt files from `manifest.json` (size + SHA-256
  verified). A file with a recorded SHA-256 is NEVER played until its
  checksum matches — a corrupt cache file makes the start fail with
  `400` (checksum mismatch) and is re-fetched by the sync job, never
  played. Graphics sync via `graphics/<name>` keys; bucket layout is
  `videos/`, `graphics/`, `snapshots/broadcast-state.json`,
  `manifest.json`. When R2 is unconfigured the engine runs exactly as
  before (local-only, `r2Synced: false`, `GET /api/r2/status`
  reports `configured: false`).
- **Retention (§3.3):** `POST /api/media/retention` (operator only),
  body `{ "days": N }` or `RETENTION_DAYS` env, deletes media older
  than N days from R2 + local cache. NEVER deletes a file in the
  current playlist or currently playing — those are reported in
  `skipped: [{ id, reason: "in_playlist" }]` and kept.
- **Conductor heartbeat:** when `CONDUCTOR_URL` +
  `CONDUCTOR_REGISTER_SECRET` are set, the engine registers and
  heartbeats the conductor every 10 s (leader lease, cursor, breaking
  state, quota). `/health` reports `conductor: { configured,
  registered, serverId, leader }` and `GET /api/broadcast/status`
  reports `r2` + `clockSkewBlocked`.
- `GET /api/r2/status` (any token): R2 config, bucket, synced/total
  counts, last sync result.
- Server tests: `npm test` now also runs `test/v103.test.js`
  (breaking persistence round-trip, export/import round-trip,
  checksum gate, clock-skew guard unit + integration, R2 sync with a
  mock S3 client, heartbeat client, retention).
