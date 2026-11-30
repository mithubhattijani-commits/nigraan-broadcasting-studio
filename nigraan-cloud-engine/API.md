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
- Uploads: 10 uploads / hour / IP on `POST /api/media/upload`.
  Exceeding it returns `429 { "success": false, "message": "Too many uploads, please try again later" }`.
- `/health` is not rate-limited.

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
  "destinations": [
    { "name": "facebook", "configured": true, "status": "connection_unverified" },
    { "name": "youtube", "configured": true, "status": "connection_unverified" }
  ]
}
```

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
| `live` | FFmpeg is writing frames into the tee muxer (proven by FFmpeg progress output with a non-zero frame count). This means frames are flowing — it does NOT prove Facebook or YouTube received them. Per-destination delivery must be confirmed on the platforms. This is the only state that means "on air" as far as this API can tell. |
| `error` | FFmpeg failed or exited. `lastError` holds the real reason. `startedAt` is `null`. |
| `stopping` | Stop was requested, FFmpeg is shutting down. |

`startedAt` is cleared whenever the broadcast is not running (it is
never stale). The status response no longer includes FFmpeg's log
(`recentLog` was removed in Phase 6) — raw logs never leave the
server, because they can contain publishing URLs.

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
    "logoConfigured": true
  }
}
```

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
