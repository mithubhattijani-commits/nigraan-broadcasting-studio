# Nigraan Broadcasting Studio v1.0.1 — API Contract

**Status:** CONTRACT ONLY. No source file was modified to produce this document.
**Version bump:** `1.0.0+1` → `1.0.1+2` (see §6).
**Date:** 2026-12-01.
**Rule for both halves:** build ONLY against this document. If the two halves
disagree, this document wins; do not "fix" a mismatch by changing the other
half's code — flag it to the parent agent.

**Non-negotiables (carried from v1.0.0):**

- Honest-live rules are unchanged: `LIVE_MIN_FRAMES = 100`, stall detection
  `STALL_MS = 30000`, 60 s connect watchdog. `live` still means "frames
  flowing into the tee muxer" only — per-destination delivery is NEVER proven
  by this API.
- Additive only. No existing endpoint changes its path, method, auth, or
  existing response fields. New fields are added; old fields keep their
  meaning. A v1.0.0 client must keep working against a v1.0.1 server.
- The RTMP stream keys (`FACEBOOK_RTMPS_URL`, `YOUTUBE_RTMPS_URL`) stay in
  the server `.env` ONLY. They are never in the app, never in any API
  response, never in a log. The user gives them to Apk; they are stored in
  the server `.env` on the VM at deploy time. **No VM exists yet, so nothing
  can be saved yet** — the server half must NOT invent, hardcode, or commit
  any stream key, and the app half must NOT add any field that accepts one.
- The privacy flow must never claim privacy was applied when it was not
  (§4). `privacyApplied: true` only after a platform API confirms it.
- The reporter photo must be overlaid with alpha (transparent PNG). A
  cutout that loses its alpha channel is a defect, not a fallback.

**Base URL / auth (unchanged):** `https://stream.nigraantv.xyz`
(local: `http://127.0.0.1:3000`). All `/api/*` require
`Authorization: Bearer <API_TOKEN>`. `GET /health` is public. Every
response is JSON with a `success` boolean. Error shape is unchanged:
`{ "success": false, "message": "<human reason>" }` (PUT /api/graphics
errors use `error` instead of `message` — pre-existing, keep it).

**Rate limits (unchanged, extended):** general 600 req / 15 min / IP on
all `/api/*`; uploads 10 / hour / IP. The new photo upload (§1) and the
new breaking endpoints (§3) sit under these same limiters:
`POST /api/graphics/reporter/photo` uses the **upload** limiter;
`POST /api/breaking/*` and `GET /api/breaking/status` use the **general**
limiter. `429` shape is unchanged.

---

## 1. Photo upload — `POST /api/graphics/reporter/photo`

### 1.1 Endpoint

| Item | Value |
|---|---|
| Method + path | `POST /api/graphics/reporter/photo` |
| Auth | `Authorization: Bearer <API_TOKEN>` (same as all `/api/*`) |
| Rate limit | Upload limiter: 10 / hour / IP (shared with `POST /api/media/upload`) |
| Content-Type | `multipart/form-data` |
| Multipart field | `photo` (exactly one file; field name `photo`, NOT `video`) |
| Optional form field | `name` — reporter display name, string, max 120 chars; when present it is stored as `reporter.name` (same validation as §2) |

### 1.2 Limits (server MUST enforce all of them)

- **Formats:** PNG or JPEG only. Extension check (`.png`, `.jpg`, `.jpeg`,
  case-insensitive) AND magic-byte check: PNG `89 50 4E 47`, JPEG `FF D8 FF`.
  A non-image file renamed to `.png`/`.jpg` is rejected and deleted.
- **Max size:** 10 MB (`10 * 1024 * 1024` bytes). Multer `limits.fileSize`
  enforces it; oversize returns `400` via the existing multer error
  handler (`{ "success": false, "message": "<multer message>" }`, scrubbed).
- **Max pixels:** none server-side. The APP caps the photo at 2048 px long
  edge at pick time (Jaani rule, §7/§9) before uploading, so the server
  never sees a 12 MP camera photo.
- **Alpha:** PNG input may carry alpha. The server MUST preserve the alpha
  channel end to end: the stored file is a PNG, and the FFmpeg overlay
  uses `format=rgba` (§1.5). A JPEG upload has no alpha; the server records
  `hasAlpha: false` and overlays it opaquely (a JPEG is a valid reporter
  photo, just without cutout transparency).

### 1.3 Success response — `201`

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

Field meanings: `fileName` is always the server-generated name (see §1.4);
`width`/`height` are the stored image's pixel dimensions (read from the
image header, not trusted from the client); `size` is bytes on disk;
`hasAlpha` is `true` only when the stored PNG actually contains an alpha
channel (for a JPEG upload: `false`); `uploadedAt` is an ISO-8601 UTC
timestamp.

### 1.4 Error responses

| Status | Condition | Body |
|---|---|---|
| `400` | No `photo` part | `{ "success": false, "message": "Photo file is required" }` |
| `400` | Unsupported extension | `{ "success": false, "message": "Unsupported photo extension" }` |
| `400` | Magic bytes are not PNG/JPEG | `{ "success": false, "message": "Uploaded file is not a valid image" }` (file deleted) |
| `400` | Multer size limit (10 MB) | `{ "success": false, "message": "<multer message>" }` |
| `401` | Missing / wrong token | `{ "success": false, "message": "Unauthorized" }` |
| `429` | Upload rate limit | `{ "success": false, "message": "Too many uploads, please try again later" }` |

### 1.5 Server storage

- **Path:** `data/graphics/reporter_photo.png` — one fixed file, next to
  the existing `data/graphics/*.txt` files. The user's original filename
  is NEVER used on disk (same rule as video uploads).
- The file is written atomically: write to `reporter_photo.png.tmp`, then
  `rename` over the old file. A failed/partial upload must never leave a
  half-written photo in place.
- The stored file is **the cutout the app produced** (BiRefNet matte,
  transparent PNG) when the app did background removal, or the plain picked
  photo otherwise. The server does NOT do background removal, matting, or
  re-encoding — it stores the bytes it received, byte for byte.
- The photo's metadata (dimensions, `hasAlpha`, `uploadedAt`) is stored in
  `data/graphics/reporter.json` (§2), updated in the same request.
  `data/graphics/` is already on persistent disk and covered by the DEPLOY.md
  backup (`tar -czf backup-*.tar.gz data/ .env`) — the photo and
  `reporter.json` are inside `data/`, so they are backed up with it.
- **Re-upload / replace semantics:** uploading a new photo REPLACES the
  stored file in place (same fixed path, atomic rename). There is no
  versioning and no orphan accumulation. The previous photo is gone
  immediately; `reporter.json` is updated to the new photo's metadata in
  the same request. A replace is allowed while a broadcast is running —
  the photo input is read fresh at each FFmpeg start, and the running
  stream keeps using the photo it started with (see §1.6). Replacing the
  photo does NOT restart a running broadcast.
- **Clear:** `DELETE /api/graphics/reporter/photo` removes the stored file
  and sets `reporter.photo` to `null` in `reporter.json`.
  Success `200`: `{ "success": true, "message": "Reporter photo removed." }`.
  When no photo exists it is still `200` with the same body (idempotent).
  Auth + general rate limiter apply. This is the ONLY delete endpoint in
  v1.0.1.

### 1.6 Server overlay — how the photo gets into the stream

The photo is an **extra FFmpeg input** (same pattern as the existing
`assets/nigraan_logo.png` input in `graphics_engine.js`), added to the
`-filter_complex` graph built by `getGraphicsArgs()` and passed as an
additional `-i` in the broadcast-start args in `server.js`.

Rules the server half MUST follow:

1. The photo input is added ONLY when `data/graphics/reporter_photo.png`
   exists AND `reporter.json` has `photo != null` AND `hidden == false`
   (§2). Otherwise the graph is byte-identical to v1.0.0.
2. Geometry is computed server-side in **pixels at broadcast start** from
   the stored fractions (§2) × the playlist frame size. The frame size is
   probed with `ffprobe` from the FIRST playlist item at start time
   (`ffprobe` is already a server dependency); if the probe fails, fall
   back to the 1280×720 reference frame. The computed pixel values are
   literal numbers baked into the filter string — no FFmpeg expression
   variables for the reporter rect.
3. Reference geometry at 1280×720 (Jaani Final-template reporter block,
   `parity_template.dart` lines 387–473, adapted to the 720p landscape
   frame): photo width `232` px (`1280 × 232/1280`), photo height
   `232 × 1.08 = 251` px, photo left `18` px (`1280 × 10/720`), photo top
   `90` px (below the breaking-banner zone at the top-left). Name plate:
   same width as the photo, flush with its left edge, directly BELOW the
   photo (plate top = photo bottom — the Jaani "Bug 8" rule: the ribbon
   never straddles the photo's bottom edge), height `42` px
   (`1280 × 28/720 × 0.85`). `scale` (§2) multiplies photo width/height
   and plate height; `position.x`/`position.y` are fractions of frame
   width/height and REPLACE the default left/top (they are absolute
   fractions, not deltas — unlike Jaani's `ElementOverride.dx/dy`, which
   are offsets from the designed position; see §2 note).
4. Filter chain (input index `N` is the photo input; it comes AFTER the
   logo input if the logo exists — the server half assigns indices in
   order, logo first, reporter second):
   - `[N:v]scale=<photoW>:<photoH>,format=rgba[reporter]` — `format=rgba`
     is MANDATORY: it preserves the PNG alpha channel through the overlay.
     Without it the cutout renders on a black box.
   - `[base][reporter]overlay=<photoX>:<photoY>:format=auto[vout]` —
     `format=auto` lets the output stay `yuv420p` while the overlay input
     keeps its alpha.
   - The name plate is drawn with `drawtext` (same font as the other
     graphics, `GRAPHICS_FONT_PATH`) at the plate rect: `x=<plateX>`,
     `y=<plateY>`, `box=1`, `boxcolor=0x0A0A14@0.95`, `boxborderw=10`,
     `fontcolor=white`, `fontsize=<plateH × 0.52 rounded>`, `textfile`
     pointing at the existing `reporter.txt` (so a name change applies
     live via `reload=1` like the other text graphics). The plate is
     drawn ONLY when `reporter.name` is non-empty AND the photo is shown
     (a name WITHOUT a photo still renders its ribbon — Jaani Bug 8 —
     via the legacy bottom lower-third, see rule 5).
   - The location line is drawn with `drawtext` directly below the plate
     (`y=<plateY + plateH + 6>`, `fontcolor=0xFFD166`, `fontsize=21`,
     same box style), reading the existing `location.txt`. Only when
     `reporter.location` is non-empty AND the photo is shown.
5. **When the photo is shown, the legacy bottom reporter/location
   lower-thirds (the `drawtext` filters at `y=h-155` / `y=h-108`) are
   DISABLED** — otherwise the name appears twice (once under the photo,
   once at the bottom). When NO photo is configured, the legacy bottom
   lower-thirds are unchanged (v1.0.0 behaviour, name + location at the
   bottom-left).
6. The photo file is read at FFmpeg start. If the file is missing or
   unreadable at start, the broadcast start FAILS with `400` and a clear
   message (same discipline as the missing-font rule) — never start a
   stream silently without the configured reporter photo.
7. `getGraphicsArgs()` MUST keep returning `{ inputArgs, filterGraph,
   videoMap }` with the same shape; the photo input is appended to
   `inputArgs` and its filters are appended to the graph. The existing
   logo behaviour is untouched.

### 1.7 App upload — reuse the `cloud_media_service.dart` pattern

The app half MUST NOT invent a new upload mechanism. It reuses the exact
pattern of `CloudMediaService.uploadVideo` (`app/lib/services/
cloud_media_service.dart`):

- Raw `http.MultipartRequest('POST', uri)` — NOT `ApiClient` (which has no
  multipart method, and must not be modified for this).
- `request.headers.addAll(await settings.authHeaders())` — the same
  `CloudSettings.authHeaders()` the video upload uses.
- `request.files.add(await http.MultipartFile.fromPath('photo', file.path))`
  — field name `photo`.
- Optional field `request.fields['name'] = <reporter name>` when a name is
  set (see §1.1).
- Same timeout: `.timeout(AppConfig.requestTimeout)` (30 s — a 10 MB photo
  on a slow connection may need longer; the app half MUST surface a
  timeout as the friendly message in §5, not retry silently).
- Same response handling: `http.Response.fromStream`, JSON-decode, throw
  with the server's `message`/`error` on non-2xx, read `decoded['photo']`
  and require its `fileName` to be non-empty (same "no id → throw" rule
  as the video upload's media-id check).
- The new method lives in the reporter service (§9, `ReporterService.
  uploadPhoto(File)`), NOT in `CloudMediaService` (which stays video-only).
- **Pick-time cap (app, mandatory):** before upload, the picked photo is
  downscaled so its long edge is at most **2048 px** (Jaani
  `kReporterBgMaxLongEdge`, `reporter_overlay.dart`), re-encoded PNG when
  the source was PNG (transparency survives), else JPG quality 92. This
  is the `copyReporterPhoto` / `reporterPreparePhotoBytes` behaviour being
  ported (§7). A photo already within the cap is re-encoded unchanged in
  size.

---

## 2. Reporter settings shape — `PUT /api/graphics` (extended)

### 2.1 What changes

`PUT /api/graphics` keeps accepting the four legacy string fields
(`ticker`, `breaking`, `reporter`, `location`) with their existing
validation and file storage (`data/graphics/*.txt`) — a v1.0.0 client
sending only those fields gets exactly the v1.0.0 behaviour.

It additionally accepts ONE new field, `reporter`, a JSON object. When
`reporter` is present it is validated as a whole (any invalid field →
`400`, nothing is written — same all-or-nothing rule as the existing
handler) and stored in a NEW file, `data/graphics/reporter.json`.
`reporter.json` is the server's source of truth for the reporter block;
`reporter.txt` / `location.txt` remain the live text sources FFmpeg reads
(`textfile` + `reload=1`), and the server keeps them in sync: whenever
`reporter.name` / `reporter.location` is written via the `reporter`
object, the server also writes `reporter.txt` / `location.txt` with the
same values (so the two write paths can never disagree).

### 2.2 The `reporter` object — exact schema

```json
{
  "name": "Rai Ghulam Jillani Bhatti",
  "location": "Lahore",
  "photo": {
    "fileName": "reporter_photo.png",
    "width": 1024,
    "height": 1106,
    "size": 812340,
    "hasAlpha": true,
    "uploadedAt": "2026-12-01T08:30:00.000Z"
  },
  "bgRemoved": true,
  "bgMode": "remove",
  "replaceColor": null,
  "keyColor": null,
  "keyTolerance": 0.30,
  "position": { "x": 0.014, "y": 0.125 },
  "scale": 1.0,
  "hidden": false,
  "fontId": "jameel_kasheeda",
  "showName": true
}
```

| Field | Type | Range / allowed values | Default | Notes |
|---|---|---|---|---|
| `name` | string | max 120 chars | `""` | Reporter display name. Written to `reporter.txt` too. Empty = no plate (photo still shows). |
| `location` | string | max 120 chars | `""` | Written to `location.txt` too. Empty = no location line. |
| `photo` | object \| null | object shape exactly as §1.3 (`fileName`, `width`, `height`, `size`, `hasAlpha`, `uploadedAt`); `fileName` MUST be `"reporter_photo.png"` | `null` | **Client-supplied `photo` is metadata only.** The server NEVER trusts a client-sent `fileName` for the overlay path — the overlay always reads `data/graphics/reporter_photo.png`. A `photo` object whose `fileName` is anything else is rejected with `400`. Sending `photo: null` clears the stored metadata but does NOT delete the file (use `DELETE /api/graphics/reporter/photo` for that). The app MUST NOT send a `photo` object except by echoing the one the server returned from the upload (§1.3). |
| `bgRemoved` | boolean | `true` \| `false` | `false` | Whether the stored photo is a BiRefNet cutout (background removed on-device). Informational for the UI (shows "Background removed" state); the server does not re-derive it. |
| `bgMode` | string enum | `"none"` \| `"remove"` \| `"replace"` \| `"chroma"` | `"none"` | How the stored photo's background was treated on-device: `"remove"` = BiRefNet cutout (transparent PNG); `"replace"` = cutout composited over a solid colour / photo on-device (opaque JPG); `"chroma"` = manual colour key (`keyColor`/`keyTolerance`); `"none"` = untouched photo. |
| `replaceColor` | string \| null | `"#RRGGBB"` (case-insensitive hex, 6 digits) | `null` | Only meaningful when `bgMode == "replace"` and the replacement was a solid colour. `null` otherwise. |
| `keyColor` | integer \| null | ARGB int, `0xFF000000`–`0xFFFFFFFF` | `null` | Only meaningful when `bgMode == "chroma"`: the keyed-out colour (Jaani `NewsProject.reporterKeyColor`). `null` otherwise. |
| `keyTolerance` | number | `0.05`–`0.60` | `0.30` | Manual chroma-key tolerance (Jaani `NewsProject.reporterKeyTolerance`, default `0.30`). Clamped to range on write; out-of-range → `400`. |
| `position` | object | `{ "x": number 0.0–1.0, "y": number 0.0–1.0 }` | `{ "x": 0.014, "y": 0.125 }` | Photo block position as FRACTIONS of frame width/height (top-left corner of the photo). NOTE: these are ABSOLUTE fractions, not Jaani `ElementOverride.dx/dy` offsets. Default = the §1.6 reference geometry (18/1280, 90/720). Both `x` and `y` must be present when `position` is sent; partial `position` → `400`. |
| `scale` | number | `0.2`–`4.0` | `1.0` | Size multiplier on the designed photo/plate size (Jaani `ElementOverride.scale`, clamped `0.2`–`4`). Out-of-range → `400`. |
| `hidden` | boolean | `true` \| `false` | `false` | `true` = the whole reporter block (photo + plate + location) is not rendered, even when a photo exists. |
| `fontId` | string | any non-empty string, max 64 chars | `"jameel_kasheeda"` | Reporter name-plate font id (Jaani `NewsProject.reporterFontId`). The server renders the plate with `GRAPHICS_FONT_PATH` regardless; `fontId` is stored for the app UI and future font support. Unknown ids are stored, not rejected. |
| `showName` | boolean | `true` \| `false` | `true` | `false` = photo without the name plate (Jaani Bug 8 inverse: a photo with no name shows no ribbon). |

**Validation rules (server):** unknown fields inside `reporter` are
IGNORED (forward-compatible); wrong types, out-of-range numbers, or a
`bgMode` outside the enum → `400 { "success": false, "error": "<field>:
<reason>" }` and NOTHING is written (neither `reporter.json` nor the
`.txt` files). `name`/`location` inside `reporter` use the same cleaning
as the legacy fields (`cleanText`: strip `\r\n\t`, NUL bytes, trim, max
120). A `PUT` that sends ONLY legacy fields never touches `reporter.json`;
a `PUT` that sends ONLY `reporter` never touches `ticker.txt` /
`breaking.txt`.

**Partial update:** `reporter` is merged field-by-field onto the stored
object (missing fields keep their stored values). There is no way to
reset a single field to default except by sending its default value
explicitly — except `photo`, which is cleared by sending `photo: null`.

### 2.3 `GET /api/graphics` — extended response (additive)

```json
{
  "success": true,
  "graphics": {
    "ticker": "…",
    "breaking": "",
    "reporter": "Rai Ghulam Jillani Bhatti",
    "location": "Lahore",
    "logoConfigured": true,
    "reporterSettings": {
      "name": "Rai Ghulam Jillani Bhatti",
      "location": "Lahore",
      "photo": { "fileName": "reporter_photo.png", "width": 1024, "height": 1106, "size": 812340, "hasAlpha": true, "uploadedAt": "…" },
      "bgRemoved": true,
      "bgMode": "remove",
      "replaceColor": null,
      "keyColor": null,
      "keyTolerance": 0.30,
      "position": { "x": 0.014, "y": 0.125 },
      "scale": 1.0,
      "hidden": false,
      "fontId": "jameel_kasheeda",
      "showName": true
    },
    "photoConfigured": true
  }
}
```

- `reporterSettings` is the full stored `reporter.json` object (defaults
  filled in when the file does not exist yet — a fresh server returns the
  §2.2 defaults with `photo: null`).
- `photoConfigured` is `true` only when the photo file exists on disk AND
  `reporter.photo != null`. (File present but metadata missing, or vice
  versa, is `false` — the server half must treat that as "not configured"
  and the overlay is not added.)
- The legacy `reporter` / `location` string fields keep their exact
  v1.0.0 meaning and are always the same values as
  `reporterSettings.name` / `reporterSettings.location`.

### 2.4 Jaani field mapping (for the app half — what the port carries over)

| Jaani (`NewsProject` / `reporter_overlay.dart`) | v1.0.1 contract field |
|---|---|
| `reporterPhotoPath` (local path) | Uploaded via §1; server stores as `reporter.photo` |
| `reporterName` | `reporter.name` |
| `reporterKeySourcePath` | NOT synced — on-device only (the un-keyed source photo the key is computed from; the server only ever sees the finished photo) |
| `reporterKeyColor` | `reporter.keyColor` |
| `reporterKeyTolerance` (default `0.30`) | `reporter.keyTolerance` |
| `reporterFontId` (default `jameel_kasheeda`) | `reporter.fontId` |
| `elementOverrides['reporter']` (`ElementOverride`: `dx`, `dy`, `scale`, `hidden`) | `reporter.scale` and `reporter.hidden` map directly; `dx`/`dy` do NOT map — Jaani's are offsets from the designed position, the contract's `position.x`/`y` are absolute fractions. The app half converts: `x = defaultX + dx`, `y = defaultY + dy`, clamped to `0.0–1.0` (defaultX `0.014`, defaultY `0.125`). |
| BG remove / replace state (screen state in `news_maker_screen.dart`) | `reporter.bgRemoved`, `reporter.bgMode`, `reporter.replaceColor` |
| `kReporterGold` (`0xFFF5C542`), plate style | Server plate uses the same dark plate (`0x0A0A14@0.95`) and white bold name; the gold border is NOT reproducible with `drawtext` box — the server half does not fake it. |

---

## 3. Breaking news — `POST /api/breaking/start`, `POST /api/breaking/stop`, `GET /api/breaking/status`

### 3.1 Semantics (fixed by this contract; the server half implements the mechanism)

- Breaking news INTERRUPTS the running playlist loop: the current
  playlist FFmpeg is stopped, the breaking clip(s) play, then the
  playlist loop RESUMES automatically (same playlist, from the start —
  the concat loop restarts; exact resume position inside the playlist is
  NOT preserved, and the app MUST NOT claim it is).
- Breaking works ONLY while a broadcast is running. It is an interrupt,
  not a standalone broadcast: starting breaking with no broadcast running
  is an error (§3.2).
- While breaking is active: `PUT /api/playlist` is rejected with `409`
  (same as while a broadcast is running); `POST /api/broadcast/start`
  returns `409` (broadcast already running); `POST /api/broadcast/stop`
  stops breaking AND the broadcast (final status `offline`).
- The breaking clips are played from the server media library (uploaded
  videos, addressed by server-generated media id — same addressing rule as
  the playlist; no paths from the client, ever).
- The honest-live rules apply to the breaking child too: the breaking
  FFmpeg must pass the same `LIVE_MIN_FRAMES = 100` gate and the same
  30 s stall detector while it is the current child. If the breaking
  child stalls or exits with an error, the server reports `error` with
  `lastError` and does NOT silently resume the playlist — the operator
  restarts via the API (same "no auto-restart" rule as the main loop).
- When breaking finishes normally (all repeats played), the server
  restarts the playlist loop automatically and the broadcast status
  returns through `sending` → `live` under the normal frame gate.
- The breaking clips play WITHOUT `-stream_loop -1`: the breaking FFmpeg
  is a finite concat run (intro once + breaking clip × `repeat`). Its
  exit code `0` is the "breaking finished" signal that triggers the
  playlist resume.
- Graphics during breaking: the normal graphics graph applies (ticker,
  breaking banner from `breaking.txt`, reporter block). The app sets the
  breaking headline via `PUT /api/graphics` (`breaking` field) before or
  with the start call — the server does NOT set it from the breaking
  request. (The app half SHOULD set it; the server half MUST NOT invent
  headline text.)

### 3.2 `POST /api/breaking/start`

Request body:

```json
{
  "mediaIds": ["<media-id>", "<media-id>"],
  "introMediaId": "<media-id>",
  "repeat": 1
}
```

| Field | Type | Required | Rules |
|---|---|---|---|
| `mediaIds` | array of strings | yes | 1–10 items, each an existing media-library id (duplicates removed, order kept — same rule as `PUT /api/playlist`). Empty array → `400`. Unknown id → `400`. |
| `introMediaId` | string \| null | no | An existing media id played ONCE before the breaking clips (the Jaani intro). `null` / absent = no intro. Unknown id → `400`. |
| `repeat` | integer | no | `1`–`10`, default `1`. How many times the breaking clips play in sequence (Jaani `BreakingNewsEngine` repeat, same range). Out of range / non-integer → `400`. |

Success `200`:

```json
{
  "success": true,
  "message": "Breaking news started.",
  "breaking": {
    "status": "playing",
    "mediaIds": ["<media-id>"],
    "introMediaId": "<media-id>",
    "repeat": 1,
    "currentRepeat": 1,
    "startedAt": "2026-12-01T08:30:00.000Z"
  }
}
```

`status` here is `"playing"` (the intro, when present, is part of the same
playing phase — the API does not expose a separate `playingIntro` state;
the app's local engine keeps its own intro/news distinction for on-device
playback only). `currentRepeat` is `1` at start.

Errors:

| Status | Condition | Body |
|---|---|---|
| `400` | Bad body (empty/unknown `mediaIds`, unknown `introMediaId`, `repeat` out of range, wrong types) | `{ "success": false, "message": "<specific reason>" }` |
| `401` | Missing / wrong token | `{ "success": false, "message": "Unauthorized" }` |
| `409` | No broadcast running | `{ "success": false, "message": "No active broadcast — start the broadcast first" }` |
| `409` | Breaking already active | `{ "success": false, "message": "Breaking news is already playing" }` |
| `500` | Breaking FFmpeg could not start | `{ "success": false, "message": "Unable to start breaking news", "error": "<scrubbed reason>" }` |

### 3.3 `POST /api/breaking/stop`

No body. Stops the breaking clips (if any) and resumes the playlist loop.

Success `200`:

```json
{
  "success": true,
  "message": "Breaking news stopped, playlist resumed.",
  "breaking": { "status": "idle" }
}
```

If no breaking is active: `200` with
`{ "success": true, "message": "No active breaking news", "breaking": { "status": "idle" } }`
(idempotent — the app may call it unconditionally on screen exit).
If no broadcast is running at all: same `200` idle response (breaking
cannot be active without a broadcast).

### 3.4 `GET /api/breaking/status`

Success `200`:

```json
{
  "success": true,
  "breaking": {
    "active": true,
    "status": "playing",
    "mediaIds": ["<media-id>"],
    "introMediaId": "<media-id>",
    "repeat": 2,
    "currentRepeat": 1,
    "startedAt": "2026-12-01T08:30:00.000Z"
  }
}
```

When idle: `"active": false, "status": "idle"` and `mediaIds: []`,
`introMediaId: null`, `repeat: 1`, `currentRepeat: 0`, `startedAt: null`.
`status` values: `"idle"` | `"playing"` only. (The app's local
`BreakingStatus` enum — `idle` / `playingIntro` / `playingNews` /
`completed` / `error` — is an on-device concept and is NOT exposed by
this API.)

### 3.5 `GET /api/broadcast/status` — additive change

The existing response gains ONE field:

```json
{
  "success": true,
  "status": "live",
  "startedAt": "…",
  "lastError": null,
  "playlistCount": 2,
  "breakingActive": true,
  "destinations": [ … ]
}
```

- `breakingActive` (boolean): `true` while the breaking child is the
  current FFmpeg process, `false` otherwise. All other fields keep their
  v1.0.0 meaning. During breaking, `status` still follows the honest-live
  frame gate for the CURRENT child (`sending` → `live`, `error` on
  stall/exit). `startedAt` is the ORIGINAL broadcast start time and is
  NOT reset by a breaking interrupt (the broadcast never stopped).
- The start response of `POST /api/broadcast/start` does NOT gain a
  breaking field (nothing is breaking at start time).

### 3.6 What the app's `breaking_news_engine.dart` calls

`BreakingNewsEngine` (app) gains a cloud mode; the local on-device
engine is untouched and keeps working exactly as today when no cloud
server is configured.

- Cloud mode is used when `AppConfig.isConfigured` is true AND the
  selected breaking video has a non-empty `cloudMediaId` (the video was
  uploaded to the cloud library). If the video has no `cloudMediaId`,
  the app MUST refuse with the friendly error: "Upload this video to the
  cloud first — breaking news on the live stream needs a cloud video."
  (exact string, §5 mapping) — it must NOT fall back to local playback
  and pretend the stream is showing breaking news.
- `startBreakingNews({video, introVideoPath, repeat})` in cloud mode:
  1. `PUT /api/graphics` with `breaking` = the video title (or the
     headline the user typed on the Breaking screen, when the screen has
     one — the app half decides which string; the server stores whatever
     it receives).
  2. `POST /api/breaking/start` with `mediaIds: [video.cloudMediaId]`,
     `introMediaId: <intro video's cloudMediaId or null>` (the intro is
     the local intro file from SharedPreferences key
     `nigraan_intro_video_path`; it has a cloud id only if that video was
     uploaded — otherwise `null`, no intro on the stream), `repeat`.
  3. On success the engine reports `playingNews` locally and polls
     `GET /api/breaking/status` every 10 s (the existing status-refresh
     interval) until `active == false`, then reports `completed` and
     restores the local playlist state exactly as the local path does
     today (saved index/position/resume — the local playlist was paused
     for the breaking session).
- `finishBreakingNews()` in cloud mode: `POST /api/breaking/stop`, then
  the same local restore. A failed stop call still restores the local
  playlist (never leave the local playlist paused because the server
  call failed) and surfaces the error.
- The local engine's guards are kept in cloud mode: repeat `1`–`10`,
  "another breaking session is already active" guard, and the
  `_isProcessing` / `_isRestoring` guards. The server's `409` on a
  second start is the backstop, not the primary guard.
- New app service method (in `BroadcastService`, §9):
  `startBreaking({required List<String> mediaIds, String? introMediaId,
  int repeat = 1})`, `stopBreaking()`, `getBreakingStatus()` — thin
  wrappers over `ApiClient.post/get`, same as the existing
  `start()`/`stop()`/`getStatus()`.

---

## 4. Privacy — `POST /api/broadcast/start` gains `privacy`

### 4.1 Request

```json
{ "privacy": "unlisted" }
```

| Field | Type | Required | Rules |
|---|---|---|---|
| `privacy` | string enum | no | `"public"` \| `"unlisted"` \| `"private"`. Default `"public"` when absent. Any other value → `400 { "success": false, "message": "privacy must be one of: public, unlisted, private" }`. The body may be empty (`{}`) — unchanged from v1.0.0. |

### 4.2 Response — new fields (additive)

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
  "destinations": [ … ]
}
```

- `privacyApplied` (boolean): `true` ONLY when the requested privacy was
  confirmed applied on YouTube (the one destination where v1.0.1 can
  apply it — see §4.3). It is NEVER `true` merely because the stream
  started, because `"public"` is the default, or because no tokens are
  configured. **If the server cannot confirm it, it is `false`.**
- `privacyMessage` (string): a plain-language sentence the app shows
  under the GO LIVE result. It MUST describe what actually happened
  (see the exact message table in §4.4). It never says privacy was
  applied when it was not.
- `privacyDetails` (object, additive): per-destination outcome so the
  app (and the operator reading the API) can tell YouTube from Facebook
  apart. `reason` is one of: `"applied"`, `"tokens_not_configured"`,
  `"api_error"`, `"not_supported_via_rtmp"`, `"broadcast_not_found"`.
  The server half MUST include this object whenever `privacy` is sent
  OR whenever the tokens are absent — i.e. in every start response in
  v1.0.1 (it is cheap and removes all ambiguity).

### 4.3 What each platform does in v1.0.1

**YouTube — applied via the YouTube Live Streaming API (Data API v3).**
Server-side flow (server half implements it; this contract fixes the
observable behaviour):

1. Only when ALL THREE YouTube OAuth env vars are set (§4.5). If any is
   missing → skip, `youtube.applied = false`,
   `reason = "tokens_not_configured"`.
2. Mint an access token from the refresh token (OAuth2
   `grant_type=refresh_token`).
3. Find the live stream whose ingest stream-name equals the last path
   segment of `YOUTUBE_RTMPS_URL` (`liveStreams.list(mine=true)`), then
   create the broadcast with the requested privacy
   (`liveBroadcasts.insert`, `status.privacyStatus = <privacy>`) and bind
   it to that stream (`liveBroadcasts.bind`). Do this BEFORE spawning
   FFmpeg, so the broadcast exists with the right privacy when the RTMP
   push arrives.
4. If step 2 or 3 fails for any reason → the RTMP stream STILL STARTS
   (privacy must never block going live), `privacyApplied = false`,
   `youtube = { "applied": false, "reason": "api_error" }`, and the
   message says YouTube privacy could not be set (exact text §4.4).
   The API error itself is logged server-side (scrubbed) and NEVER put in
   the response body beyond the generic reason.
5. If step 3 succeeds AND the returned broadcast's `status.privacyStatus`
   equals the requested value → `youtube.applied = true`,
   `reason = "applied"`, `privacyApplied = true` (YouTube is the only
   destination that can set privacy in v1.0.1, so its success IS the
   top-level result).

**Facebook — NOT applied in v1.0.1 (honest limitation, fixed by this
contract).** A Facebook live video's privacy is set when its `live_video`
object is created via the Graph API; an RTMP push to a preconfigured
stream key cannot change it afterwards, and creating a new `live_video`
object would produce a DIFFERENT stream URL from the configured
`FACEBOOK_RTMPS_URL`. So in v1.0.1 the Facebook stream always inherits
the Page's default audience, `facebook = { "applied": false, "reason":
"not_supported_via_rtmp" }`, and `privacyMessage` says so. The Facebook
tokens in §4.5 are therefore **stored, not used, in v1.0.1** — they are
named now so the deploy-time `.env` is complete and a later version can
use them without a rename. The app MUST NOT show Facebook as
privacy-controlled anywhere in v1.0.1.

### 4.4 Exact `privacyMessage` strings

The server MUST use these exact strings (the app displays them verbatim):

| Situation | `privacyApplied` | `privacyMessage` |
|---|---|---|
| YouTube applied, privacy = requested | `true` | `"Privacy set to <privacy> on YouTube. Facebook streams use the Page's default audience."` |
| YouTube tokens missing (any of the three) | `false` | `"YouTube privacy not configured — the stream is live with YouTube's default visibility. Set the YouTube OAuth tokens in the server .env to enable privacy control."` |
| YouTube API call failed | `false` | `"YouTube privacy could not be set — the stream is live with YouTube's default visibility. Check the server logs."` |
| YouTube broadcast not found (stream-name match failed) | `false` | `"YouTube privacy could not be set — no matching live stream found. The stream is live with YouTube's default visibility."` |
| Requested `"public"` and YouTube applied | `true` | `"Privacy set to public on YouTube. Facebook streams use the Page's default audience."` |
| Requested `"public"`, tokens missing | `false` | Same "not configured" message as above (the stream IS public by YouTube default, but the server did NOT verify or set it, so it must not claim it did). |

Note the deliberate asymmetry in the last two rows: `"public"` + applied
= `true`; `"public"` + no tokens = `false`. The rule is "confirmed by the
platform API", not "happens to be the default".

### 4.5 `.env` token names (exact — server half adds them to `.env.example`)

| Variable | Required in v1.0.1? | Used for |
|---|---|---|
| `YOUTUBE_OAUTH_CLIENT_ID` | No (privacy off without it) | OAuth2 client id for the YouTube Live Streaming API (Data API v3). Used to mint access tokens from the refresh token. |
| `YOUTUBE_OAUTH_CLIENT_SECRET` | No (privacy off without it) | OAuth2 client secret, same flow. |
| `YOUTUBE_OAUTH_REFRESH_TOKEN` | No (privacy off without it) | Long-lived refresh token for the channel that owns the YouTube stream. Minted ONCE by the operator via the Google OAuth consent flow (offline access, scope `https://www.googleapis.com/auth/youtube`); the server uses it to mint short-lived access tokens at broadcast start. |
| `FACEBOOK_PAGE_ID` | No (stored, unused in v1.0.1) | The Facebook Page that receives the stream. Reserved for a future version that creates the `live_video` object via the Graph API. |
| `FACEBOOK_PAGE_ACCESS_TOKEN` | No (stored, unused in v1.0.1) | Long-lived Page access token (`pages_manage_posts` / `publish_video` scope family). Reserved for the same future Graph API use. NOT used for privacy in v1.0.1. |

All five are secrets: they go in the server `.env` only, are covered by
the existing `scrubSecrets()` discipline (the server half MUST extend the
scrubber to these five values — a refresh token or Page token in an FFmpeg
log or error response is a leak), and are never returned by any endpoint.
**No VM exists yet, so none of these can be saved yet.** The deploy-time
steps are: the user gives the RTMP URLs and the OAuth/Page tokens to Apk;
Apk writes them into the server `.env` on the VM when the VM is created.
Until then, every start returns the "not configured" message and the
stream still starts — that is the specified behaviour, not an error.

### 4.6 App side

- The Dashboard GO LIVE flow gains a privacy picker (default `"public"`).
  `BroadcastService.start()` gains an optional named parameter
  `start({String privacy = 'public'})` and sends `{ "privacy": privacy }`.
  The old zero-argument call keeps working (default `"public"`).
- After start, the Dashboard shows `privacyMessage` verbatim under the
  state badge (same place as `_stateDetail`) whenever it is non-empty.
  It MUST NOT show a "Private" / "Unlisted" badge unless
  `privacyApplied == true`.
- `GET /api/broadcast/status` does NOT gain privacy fields in v1.0.1
  (privacy is a start-time outcome; the status poll does not re-derive
  it). The app keeps the last start response's `privacyMessage` for the
  session.

---

## 5. Friendly offline — app-side only, no API change

When the server is not reachable (it is not deployed yet — today every
cloud call fails with `Failed host lookup: stream.nigraantv.xyz`), the
app must show a friendly message, not a raw exception. This is purely
app-side: a new pure helper plus call-site wiring. No endpoint changes,
no new fields, no server work.

**New file:** `app/lib/services/cloud_error.dart` — pure function:

```dart
String friendlyCloudError(Object error)
```

Mapping (exact strings — the UI shows them verbatim):

| Underlying error | Friendly message |
|---|---|
| `SocketException` / `ClientException` / message contains `Failed host lookup` / `Connection refused` / `Network is unreachable` | `"Server not connected — check the server URL and token in Settings."` |
| `TimeoutException` / message contains `Timeout` | `"Server did not respond — check the server is running and try again."` |
| HTTP `401` (message contains `Unauthorized`) | `"Wrong API token — check the token in Settings."` |
| HTTP `409` (message contains `already running` / `Stop broadcast before`) | Pass the server message through unchanged (it is already a real reason, e.g. "Broadcast is already running"). |
| `Cloud server URL is not configured` (AppConfig) | `"Cloud server not configured — set the server URL and token in Settings."` (already used today — keep it) |
| Anything else | `"Something went wrong: <server message>"` — the server's `message`/`error` text when one exists, else `"Something went wrong — try again."` Never show a raw `Exception: …` prefix, a URI, or a stack trace. |

**Call sites (app half wires the helper in — behaviour change is the
message text only):**

- `GraphicsControlScreen` (`loadSettings` / `saveSettings` error paths):
  `errorMessage = friendlyCloudError(error)`.
- Dashboard `_startBroadcast` / `_stopBroadcast` catch blocks and the
  `_refreshHealth` / `_refreshStatus` error paths: snackbar + `_stateDetail`
  use `friendlyCloudError(error)`.
- Reporter screen + Breaking screen cloud calls (new in v1.0.1): same
  helper, same strings.
- The helper MUST be unit-tested with synthetic exceptions (no network):
  one test per row of the table above.

**What is NOT in scope:** no retry logic, no offline queue, no "server
not connected" banner redesign. The Dashboard's existing
"Not Connected" cloud tile stays as it is.

---

## 6. Version bump

- `app/pubspec.yaml`: `version: 1.0.0+1` → **`version: 1.0.1+2`**.
- The Settings "About" dialog reads `PackageInfo` (version + build
  number) at runtime, so it shows `1.0.1 (2)` automatically — no code
  change there. The hardcoded footer text `'Version 1.0.0'` in
  `SettingsScreen` (main.dart, bottom of the Settings build) MUST be
  updated to `'Version 1.0.1'` by the app half (it is the one place the
  version is hardcoded).
- The release workflow (`release-workflow.yml`) and the app-update
  manifest flow read the version from `pubspec.yaml` at build time
  (established v1.0.0 practice) — no workflow change in v1.0.1.

---

## 7. Dependencies to add to `app/pubspec.yaml`

Verified by a dry-run resolve on 2026-12-01
(`flutter pub get --dry-run` against the v1.0.1 pubspec in `/tmp`):
the resolve SUCCEEDS with all of the following. Resolved versions in
that run: `image 4.13.1`, `onnxruntime 1.4.1`, `crypto 3.0.8`,
`path_provider 2.1.6`, `path 1.9.1`, `win32 5.15.0` (unchanged —
no conflict with `package_info_plus ^9.0.1` / `file_picker ^8.1.7`).

```yaml
dependencies:
  # … existing …
  path: ^1.9.1            # was ^1.9.0 — widened, same line, no conflict
  image: ^4.12.0          # NEW — Jaani uses ^4.12.0 (reporter photo
                          #   decode / downscale / PNG+JPG encode)
  onnxruntime: ^1.4.1     # NEW — Jaani uses ^1.4.1 (BiRefNet inference)
  path_provider: ^2.1.6   # NEW — Jaani uses ^2.1.6 (app documents dir
                          #   for news_reporter/ + model packs)
  crypto: ^3.0.0          # NEW — Jaani uses ^3.0.0 (SHA-256 pin for the
                          #   BiRefNet model file)
  # http: ^1.2.2 — ALREADY PRESENT (model-pack download uses it)
```

**Do NOT add / do NOT change:**

- `package_info_plus` stays `^9.0.1`. Jaani uses `^10.2.2`, but `10.x`
  needs `win32 ^6`, which conflicts with this app's `file_picker ^8.1.7`
  (`win32 ^5`) — the existing pubspec comment already records this, and
  the dry-run confirms `win32` stays `5.15.0` with `^9.0.1`.
- `video_player` stays `^2.9.2` (resolves to `2.14.1` in the dry run;
  Jaani's `^2.14.1` is inside that range — no change needed).
- `unity_ads_plugin` stays `^0.6.0` (Jaani uses `^0.5.0`; the v1.0.0
  comment records `^0.6.0` as the same public API — no change).
- No `flutter_secure_storage`, no `supabase_flutter`, no
  `google_mlkit_*`, no `sherpa_onnx`, no `ffmpeg_kit_flutter_new`.
  The reporter port needs none of them.
- **APK size note (for the release notes, not a blocker):** `onnxruntime`
  adds native `.so` libraries (Jaani ships the same dependency). The app
  half must record the release APK size in its delivery report so the
  size cost is visible; no size budget is set by this contract.

**BiRefNet model pack (app-side download, NOT bundled):**

- Pack id: `birefnet_fp16`. File: `model_fp16.onnx`.
- Download URL (Jaani `AppConfig.modelPackUrls`, same file):
  `https://huggingface.co/onnx-community/BiRefNet_lite-ONNX/resolve/main/onnx/model_fp16.onnx`
- Expected size: **114,538,221 bytes**. Expected SHA-256:
  `d39b897ceb16ae654c1731f3dba0cf9b368d9cae74b5a57459b455cc8bfec402`
  (pinned 2026-11-30 in Jaani — a right-size-but-corrupt copy aborts the
  app inside `OrtSession.fromFile`, so the port MUST verify both size
  AND SHA-256 before first use, exactly as Jaani's `ModelPackService`
  does for this pack).
- Licence: MIT (`BiRefNet_lite`). Model runs at fixed 1024×1024 input.
- Storage: app support directory (NOT documents — re-downloadable cache,
  Jaani `ModelPackService` rule), `<support>/model_packs/birefnet_fp16/
  model_fp16.onnx`. Download-then-rename via `<name>.part`; a download
  that stalls with no chunk for 60 s is abandoned and its `.part`
  deleted (Jaani `downloadStallTimeout`, v1.33.0).

---

## 8. What gets ported from Jaani (read-only source) — exact file list

Source root: `~/workspace/tj-pro-build/src/` — **READ ONLY, never modify.**
Target root: `~/workspace/nigraan-broadcasting-studio/app/lib/`.

### 8.1 Port (adapt — do not copy blindly)

| Jaani file | Port to (Broadcasting) | What is ported | What is NOT ported / must change |
|---|---|---|---|
| `lib/news/widgets/reporter_overlay.dart` | `lib/news/reporter_overlay.dart` | `reporterRemoveBackground`, `reporterReplaceBackground`, `_reporterBgRun`, `reporterBgIsolateJob`, `reporterReplaceComposite`, `reporterDownscaleForMatte`, `reporterPreparePhotoBytes`, `copyReporterPhoto`, `reporterDir`, `ReporterBgException`, `kReporterBgMaxLongEdge` (= 2048). The matte + composite runs in ONE background isolate via `compute` with a 5-minute timeout (Jaani v1.17.0 rule — never on the UI isolate). | `ReporterOverlay` widget and `renderReporterOverlayPng` are ported WITHOUT the `parity_template.dart` import: they take explicit `Rect photoRect, Rect plateRect, Size frameSize` parameters instead of a `ParityGeometry`. `parity_template.dart` itself is NEVER ported (Jaani Final-template geometry, ~1900 lines, out of scope). The `ModelPackService` import is replaced by the minimal pack service in §8.3 (the ported file takes a resolved model `File`, as `alphaMatteWithModelSync` already does). |
| `lib/services/onnx_image_service.dart` (PARTIAL) | `lib/services/onnx_image_service.dart` (new file, same name) | ONLY: `alphaMatteWithModelSync`, `reporterDespillCutout`, `_toChwFloat`, `_runSingleInputSync`, `_erode3x3`, `_imagenetMean` / `_imagenetStd`. The 1 px erode + blue-fringe despill are MANDATORY parts of the port (they are the edge-cleanup that prevents the "run"/streak artifact at the top edge the user reported in Jaani — the port must include them, plus the regression test in §10). | Everything else in the file (ESRGAN, MODNet entry points, other model helpers) is NOT ported. The `model_pack_service.dart` import is dropped — the ported file takes the model `File` as a parameter and never downloads anything. |
| `lib/services/logo_key_service.dart` (PARTIAL) | `lib/services/logo_key_service.dart` (new file, same name) | ONLY the pure-Dart still-image keying: `sampleBorderColor` (median border colour + solidity, tolerance default `28`), `keyOutColor` (Chebyshev distance, `keySoftBand = 0.10`), `keySoftBand`. | Everything that touches FFmpeg or video (`chromakey` filter-string builder, `FfmpegService.run` frame extraction, `VideoExportService.probeVideoSize`) is NOT ported, and `ffmpeg_service.dart` / `video_export_service.dart` are NEVER ported. |
| `lib/news/element_override.dart` | `lib/news/element_override.dart` | The WHOLE file, as-is (pure data, no imports): `ElementOverride` (`dx`, `dy`, `scale` clamped `0.2`–`4`, `hidden`), `NewsElement` ids (only `reporter` is used in v1.0.1), `overrideFor()`. | Nothing to change. `dx`/`dy` are offsets — the app converts them to absolute `position.x`/`y` per §2.4 when syncing to the server. |
| `lib/services/model_pack_service.dart` (MINIMAL, not a port) | `lib/services/reporter_model_pack.dart` (new file) | A NEW minimal single-pack downloader implementing the Jaani pack discipline for `birefnet_fp16` ONLY: registry entry (file name, expected bytes, expected SHA-256 — §7), `isReady` / `ensurePack` (with progress, `.part` download + rename, byte-count verification, SHA-256 verification, 60 s no-chunk stall timeout), `packFile`, typed failure reason (network vs hosting vs incomplete — never blame the user's internet for a hosting problem). | Do NOT port the whole `ModelPackService` (multi-pack registry, Engine Vault rules, and Jaani-only packs). The URL lives in a Broadcasting constant (`lib/config/model_packs.dart`: `reporterBirefnetUrl`, expected bytes, expected SHA-256), mirroring Jaani's `AppConfig.modelPackUrls` pattern without importing Jaani's `AppConfig`. |

### 8.2 Do NOT port (reference only — read to understand, never copy)

- `lib/news/news_project.dart` — the whole project model is Jaani-only.
  Only the reporter fields listed in the §2.4 mapping table are carried
  over, re-expressed in the §2.2 schema. No `NewsProject`,
  `NewsProjectStore`, clip/trim/subtitle/SEO code comes across.
- `lib/live/parity_template.dart` — Jaani Final-template geometry. Only
  the reporter rect RULES (lines 387–473, summarised in §1.6 rule 3)
  are carried over as numbers. The file itself is never ported.
- `lib/services/ffmpeg_service.dart`, `lib/services/video_export_service.dart`
  — Jaani's FFmpeg layer. Broadcasting's server does FFmpeg; the app
  never shells out to FFmpeg.

### 8.3 Jaani-specific helper files the ported code imports (and what happens to each)

| Imported by the ported Jaani code | Verdict |
|---|---|
| `package:image/image.dart` | Add `image: ^4.12.0` (§7). |
| `package:onnxruntime/onnxruntime.dart` | Add `onnxruntime: ^1.4.1` (§7). |
| `package:path/path.dart` | Already present; widen to `^1.9.1` (§7). |
| `package:path_provider/path_provider.dart` | Add `path_provider: ^2.1.6` (§7). |
| `package:crypto/crypto.dart` (via `ModelPackService` SHA-256 check) | Add `crypto: ^3.0.0` (§7). |
| `package:http/http.dart` (via `ModelPackService` download) | Already present (`^1.2.2`). |
| `../../live/parity_template.dart` | REMOVED in the port — replaced by explicit rect/size parameters (§8.1). |
| `../../services/model_pack_service.dart` | REPLACED by the minimal `reporter_model_pack.dart` (§8.1). |
| `../../services/onnx_image_service.dart` | Ported partially per §8.1 (same-file dependency inside the port). |
| `ffmpeg_service.dart`, `video_export_service.dart` | NEVER ported (§8.1/§8.2). |

---

## 9. File lists per half (for the push manifest)

### 9.1 Flutter half — create / modify

**Create:**

- `app/lib/news/reporter_overlay.dart` — ported BG helpers + preview
  widget (§8.1).
- `app/lib/news/element_override.dart` — ported as-is (§8.1).
- `app/lib/services/onnx_image_service.dart` — ported matting core only
  (§8.1).
- `app/lib/services/logo_key_service.dart` — ported pure keying only
  (§8.1).
- `app/lib/services/reporter_model_pack.dart` — minimal BiRefNet pack
  downloader (§8.1).
- `app/lib/config/model_packs.dart` — pack URL + expected size/SHA-256
  constants (§7/§8.1).
- `app/lib/services/reporter_service.dart` — NEW: photo pick (2048 px
  cap) → BG remove/replace/chroma → `uploadPhoto` (§1.7) →
  `saveReporterSettings` (PUT /api/graphics `reporter` object, §2) →
  `loadReporterSettings` (GET /api/graphics). Owns the
  `ReporterSettings` Dart model (field-for-field §2.2, with
  `fromJson`/`toJson`).
- `app/lib/models/reporter_settings.dart` — the `ReporterSettings` Dart
  model (or inside `reporter_service.dart` if the app half prefers one
  file — the contract fixes the JSON, not the file split; the manifest
  must list whichever file holds it).
- `app/lib/services/cloud_error.dart` — `friendlyCloudError` (§5).
- `app/lib/screens/reporter_screen.dart` — NEW: Reporter panel UI
  (name, location, photo attach/change/remove, BG remove, BG replace
  with the 5 Jaani colours black/white/navy/green/dark-red + replace
  with photo, manual chroma key with tolerance slider `0.05`–`0.60`
  default `0.30`, position/scale controls, show-name toggle, hide
  toggle). Reached from Graphics Control (a "Reporter" section/button —
  the app half decides the exact navigation; the Graphics screen must
  NOT grow a second copy of the reporter fields).
- `app/test/reporter_service_test.dart` — §10 app tests.
- `app/test/reporter_overlay_test.dart` — §10 app tests (pure
  functions + matte regression test).
- `app/test/cloud_error_test.dart` — §10 app tests.
- `app/test/breaking_cloud_test.dart` — §10 app tests.

**Modify:**

- `app/pubspec.yaml` — version `1.0.1+2` + §7 dependencies.
- `app/lib/services/graphics_service.dart` — `saveGraphics` gains an
  optional `reporter` map parameter (sent as the `reporter` object in
  the PUT body); `getGraphics` unchanged (it already returns the whole
  `graphics` map, which now includes `reporterSettings` /
  `photoConfigured`). Add `uploadReporterPhoto`? NO — upload lives in
  `ReporterService` (§1.7). Add `deleteReporterPhoto()` (DELETE
  §1.5) — or put it in `ReporterService`; the app half decides, but
  exactly one of them owns it.
- `app/lib/services/broadcast_service.dart` — `start({String privacy =
  'public'})` (§4.6); add `startBreaking` / `stopBreaking` /
  `getBreakingStatus` (§3.6).
- `app/lib/engines/breaking_news_engine.dart` — cloud mode (§3.6).
  Local path untouched.
- `app/lib/screens/graphics_control_screen.dart` — wire
  `friendlyCloudError` (§5); add entry point to the Reporter screen;
  NO new reporter fields on this screen itself.
- `app/lib/main.dart` — Dashboard: GO LIVE privacy picker + show
  `privacyMessage` (§4.6); wire `friendlyCloudError` in the start/stop
  catch blocks (§5); Settings footer `'Version 1.0.0'` →
  `'Version 1.0.1'` (§6); pass the reporter/breaking services into the
  screens that need them. Nothing else in `main.dart` changes.
- `app/test/graphics_service_test.dart` — extend (see §10); existing
  tests stay green.
- `app/test/cloud_services_test.dart` — extend (see §10); existing
  tests stay green.

### 9.2 Server half — create / modify

**Create:**

- `nigraan-cloud-engine/data/graphics/reporter.json` — created at
  runtime by the server (defaults when absent), NOT committed. The
  server half must NOT commit a `reporter.json` with real user data.
- `nigraan-cloud-engine/test/breaking.test.js` — §10 server tests
  (or the repo's existing test layout if one exists — the server half
  checks; if there is no test harness yet, the tests are plain Node
  scripts under `test/` runnable with `node test/*.js`).
- `nigraan-cloud-engine/test/reporter.test.js` — §10 server tests.
- `nigraan-cloud-engine/test/privacy.test.js` — §10 server tests.

**Modify:**

- `nigraan-cloud-engine/server.js` — new routes (§1.5, §3.2–§3.4);
  `POST /api/broadcast/start` privacy handling (§4); `GET
  /api/broadcast/status` gains `breakingActive` (§3.5); breaking
  child lifecycle (stop current FFmpeg, run breaking FFmpeg, resume
  playlist loop) with the honest-live gate applied to the breaking
  child (§3.1); upload limiter applied to the photo route; `PUT
  /api/playlist` 409 while breaking active; scrubber extended to the
  five §4.5 tokens.
- `nigraan-cloud-engine/graphics_engine.js` — `reporter.json` read/
  write + validation (§2.2); `getGraphicsStatus()` gains
  `reporterSettings` + `photoConfigured` (§2.3); `updateGraphics()`
  accepts + validates the `reporter` object and syncs `reporter.txt` /
  `location.txt` (§2.1); `getGraphicsArgs()` adds the reporter photo
  input + overlay + plate/location drawtext and disables the legacy
  bottom lower-thirds when the photo is shown (§1.6); photo-file
  existence check at start (missing photo = `400`, §1.6 rule 6).
- `nigraan-cloud-engine/API.md` — document every new/changed endpoint
  and field in this contract (§1–§4), same format as the existing
  sections.
- `nigraan-cloud-engine/DEPLOY.md` — env-var table gains the five §4.5
  variables (marked "privacy only, optional"); backup note gains
  `reporter.json` + `reporter_photo.png` (already inside `data/`, state
  it explicitly); `.env.example` gains the five variables with empty
  values and a comment that Facebook's are stored-not-used in v1.0.1.
- `nigraan-cloud-engine/.env.example` — the five §4.5 variables.
- `nigraan-cloud-engine/package.json` — ONLY if the server half needs
  a new dependency for the YouTube OAuth call (plain `https`/`fetch`
  is preferred — Node 20 has global `fetch`; do not add a dependency
  unless the server half can justify it in its report).

**Do NOT touch (either half):** any file under `~/workspace/tj-pro-build/`
(Jaani source — read-only); `app/lib/services/api_client.dart` (no
multipart method is added to it — the upload uses the raw
`MultipartRequest` pattern, §1.7); `app/lib/services/cloud_media_service.dart`
(stays video-only); `app/lib/services/cloud_settings.dart` (auth unchanged);
the release workflow (no change in v1.0.1, §6).

---

## 10. Test plan

### 10.1 Flutter half — new tests

- `test/reporter_service_test.dart` (new, uses the existing
  `test_server.dart` harness + a fake `http` client for the pack
  download where needed):
  - `uploadPhoto` sends multipart field `photo` (not `video`), Bearer
    header, optional `name` field; returns the server's `photo.fileName`;
    throws the server's message on non-2xx; throws when the response has
    no `photo.fileName`.
  - `saveReporterSettings` PUTs the `reporter` object field-for-field
    (§2.2) and merges defaults on load (`getGraphics` →
    `reporterSettings`).
  - `deleteReporterPhoto` calls DELETE and tolerates "no photo" `200`.
  - Position conversion: Jaani `dx`/`dy` offsets → absolute
    `position.x`/`y` (§2.4), clamped to `0.0`–`1.0`.
  - `ReporterSettings.fromJson` tolerates a missing `reporter` key
    (defaults) and an unknown `bgMode` (rejected — throws/returns an
    error, never silently stored).
- `test/reporter_overlay_test.dart` (new, pure Dart, no network/model):
  - `reporterDownscaleForMatte`: a 4000×3000 image downscales to long
    edge 2048; a 1024×768 image is unchanged.
  - `reporterPreparePhotoBytes`: PNG in → PNG out (transparency
    preserved); JPG in → JPG out.
  - `reporterReplaceComposite`: cutout over solid colour keeps the
    cutout's alpha where the subject is and the colour where it is not.
  - `keyOutColor`: a uniform-colour image keys to fully transparent at
    tolerance `0.30`; a two-colour image keeps the non-key colour
    byte-identical; larger tolerance keys more pixels (monotonic).
  - **Matte edge regression test (the Jaani "run" bug):** run the
    ported matte composite path (`reporterDespillCutout` over a synthetic
    uniform-background image with a centred subject) and assert the top
    row(s) of the result have alpha `0` where the background is uniform
    — no non-zero alpha streak/band along the top edge. This test MUST
    exist and pass; it is the regression guard for the reported artifact.
  - `sampleBorderColor`: uniform image → solidity `1.0`, median = the
    image colour.
- `test/cloud_error_test.dart` (new, no network): one test per row of
  the §5 table, using synthetic `SocketException`, `TimeoutException`,
  and `Exception` instances carrying the mapped messages.
- `test/breaking_cloud_test.dart` (new, `test_server.dart` harness):
  - `startBreaking` POSTs the exact §3.2 body (mediaIds, introMediaId,
    repeat) with Bearer auth; `stopBreaking` POSTs with no body;
    `getBreakingStatus` parses the §3.4 shape.
  - Engine cloud-mode guard: a video with no `cloudMediaId` is refused
    with the exact §3.6 string; repeat outside `1`–`10` is refused
    locally before any HTTP call.
- `test/graphics_service_test.dart` (EXTEND, do not rewrite): add a test
  that `saveGraphics` with a `reporter` map sends the `reporter` object
  in the PUT body alongside the four legacy fields; add a test that
  `getGraphics` returns `reporterSettings` / `photoConfigured` when the
  server sends them. All existing tests in the file stay green.
- `test/cloud_services_test.dart` (EXTEND): add a test that
  `BroadcastService.start(privacy: 'unlisted')` sends
  `{ "privacy": "unlisted" }` and surfaces `privacyApplied` /
  `privacyMessage` from the response; add a test that the zero-argument
  `start()` still sends `{ "privacy": "public" }`. All existing tests
  stay green.
- Existing tests that MUST stay green (run the full suite, not just the
  new files): `test/widget_test.dart`, `test/breaking_news_engine_test.dart`,
  `test/playlist_engine_test.dart`, `test/cloud_settings_test.dart`,
  `test/unity_ads_service_test.dart`, `test/graphics_service_test.dart`,
  `test/cloud_services_test.dart`. Run: `flutter analyze` (0 issues) +
  `flutter test` (all pass) before the push.

### 10.2 Server half — new tests

Run with the repo's existing harness if one exists; otherwise plain
Node scripts under `nigraan-cloud-engine/test/` runnable with
`node test/<file>.js`, each exiting non-zero on failure.

- `test/reporter.test.js` (new):
  - Photo upload: rejects a non-image (text file renamed `.png`) with
    `400` and deletes it; rejects >10 MB with `400`; accepts a small
    PNG, stores it at `data/graphics/reporter_photo.png`, returns the
    §1.3 shape with correct `width`/`height`/`hasAlpha`; a second
    upload replaces the file (same path, new `uploadedAt`, no orphan).
  - `PUT /api/graphics` with a valid `reporter` object stores
    `reporter.json` and syncs `reporter.txt`/`location.txt`; with an
    invalid `reporter` (`scale: 9`, `bgMode: "sparkle"`, partial
    `position`) returns `400` and writes NOTHING.
  - `GET /api/graphics` returns `reporterSettings` (defaults on a fresh
    server) and `photoConfigured: false` when no photo exists.
  - `DELETE /api/graphics/reporter/photo` is idempotent (`200` with no
    photo present).
  - `getGraphicsArgs()`: with no photo, the filter graph is identical
    to v1.0.0 (no reporter input, legacy lower-thirds present); with a
    photo, the graph contains `format=rgba` + `overlay=` with the §1.6
    pixel geometry and the legacy bottom reporter/location drawtext is
    absent; with `hidden: true`, no reporter input at all.
- `test/breaking.test.js` (new):
  - `POST /api/breaking/start` with no broadcast running → `409`;
    with a broadcast running and an unknown media id → `400`; with a
    valid id → `200` with the §3.2 shape; a second start while active
    → `409`.
  - `POST /api/breaking/stop` with nothing active → `200` idle
    (idempotent).
  - `GET /api/breaking/status` returns the §3.4 shape in both states.
  - `PUT /api/playlist` while breaking is active → `409`.
  - `GET /api/broadcast/status` gains `breakingActive` and keeps all
    v1.0.0 fields.
  - (Live FFmpeg resume test — optional, only if the server half has a
    real FFmpeg + a test RTMP sink: breaking start → breaking FFmpeg
    exits `0` → playlist loop restarts. If no sink exists, the server
    half MUST say so in its report and NOT claim the resume was tested.)
- `test/privacy.test.js` (new):
  - Start with no YouTube tokens → `200`, stream starts,
    `privacyApplied: false`, `privacyMessage` is the exact §4.4
    "not configured" string, `privacyDetails.youtube.reason ==
    "tokens_not_configured"`, `facebook.reason ==
    "not_supported_via_rtmp"`.
  - Start with `privacy: "bogus"` → `400`.
  - Start with `privacy: "private"` and mocked YouTube API success →
    `privacyApplied: true`, message is the exact §4.4 applied string.
  - Start with `privacy: "private"` and mocked YouTube API failure →
    stream still starts (`200`), `privacyApplied: false`, message is
    the exact §4.4 api-error string.
  - The scrubber redacts all five §4.5 token values from a sample
    FFmpeg stderr line and from an error response body.
- Existing server behaviour that MUST stay green: all v1.0.0 routes
  (`/health`, media upload/list, playlist get/put, graphics get/put
  with legacy fields only, broadcast start/stop/status/destinations),
  the honest-live gate (a stream to dead destinations never reaches
  `live`), and the stall detector. The server half re-runs whatever
  verification it ran for v1.0.0 and reports the result; if no
  automated suite exists, it runs the manual curl checks from API.md
  against a local instance and records the outputs.

### 10.3 Joint acceptance (done by the push/delivery agent, not either half)

- `flutter analyze`: 0 issues. `flutter test`: all green.
- The app builds (`flutter build apk --release`) and the version in
  Settings → About reads `1.0.1 (2)`.
- Against a local server instance: upload a reporter cutout PNG →
  `GET /api/graphics` shows `photoConfigured: true` → start a broadcast
  with a 2-item playlist → `GET /api/broadcast/status` reaches `live`
  (honest-live gate still works) → start breaking with a cloud video id
  → `breakingActive: true` → stop breaking → playlist resumes →
  stop broadcast. Start with `privacy: "unlisted"` and no tokens →
  stream starts, `privacyApplied: false`, exact "not configured" message.
- No VM exists yet, so the live `stream.nigraantv.xyz` checks are NOT
  part of v1.0.1 acceptance — the contract is verified locally, and the
  deploy-time checks happen when the VM exists.

---

## 11. Open points (decided here, so neither half re-decides them)

1. **Facebook privacy is NOT applied in v1.0.1** (§4.3). Any half that
   finds a way to apply it must NOT ship it silently — it changes the
   `privacyApplied` semantics and needs a contract amendment.
2. **Breaking resume restarts the playlist from the top.** Exact resume
   position is NOT preserved (§3.1). Do not implement position save/
   restore for the cloud loop in v1.0.1.
3. **The server never does background removal.** All matting happens
   on-device in the app (§1.5). If the server ever receives a JPEG with
   no alpha, it overlays it opaquely — it does not fail the upload.
4. **The reporter photo is NOT part of the playlist and NOT a media
   library item.** It has its own endpoint, its own storage path, and
   its own rate-limit bucket (shared with uploads). Do not route it
   through `/api/media/upload`.
5. **No new auth system in v1.0.1.** The shared `API_TOKEN` Bearer
   scheme is unchanged; individual login + short-lived credentials
   remain a TODO (as recorded in v1.0.0 API.md / main.dart).
6. **YouTube privacy needs a refresh token minted by the operator.**
   The server half must NOT implement an OAuth consent flow, a callback
   server, or any UI for minting it in v1.0.1 — the token arrives in the
   `.env` at deploy time (§4.5).
