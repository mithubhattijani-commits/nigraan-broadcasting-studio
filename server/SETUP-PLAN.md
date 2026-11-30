# Server Setup Plan — FFmpeg + RTMP broadcasting

**Status: PLAN ONLY (2026-11-30). No broadcasting engine code exists yet.**
The real engine code comes from ChatGPT (Phase 5). This document records the
design so Phase 5 code drops into the right places, and so the VM can be
prepared in advance.

## 1. Architecture (high level)

```
Flutter app (phone, control room)
   │  HTTPS REST API + WebSocket (port 443)
   ▼
Node.js/TypeScript server  ──►  SQLite (playback state, playlists, media)
   │  (Express + ws, systemd service)
   ▼  spawns / supervises
FFmpeg (system binary, Ubuntu apt)
   │  reads media from block volume, renders graphics, encodes once
   ▼  RTMP/RTMPS (tee muxer → 2 destinations, one encode)
Facebook Page Live  +  YouTube Channel Live
```

- The server runs **independently of the phone**: broadcasting continues when
  the phone is off (master prompt §1, §9).
- The app never holds stream keys — keys live only on the server, in `.env`
  / server-side secret storage (master prompt §8).
- Deploy target: Oracle Cloud Free Tier VM (Always Free Ampere A1, 2 OCPU /
  12 GB) — see `ORACLE-FREE-TIER.md`.

## 2. FFmpeg pipeline design

### 2.1 Playlist loop (24/7)

- The playlist is an ordered list of media files with durations, stored in
  the database.
- FFmpeg plays items **sequentially** and **restarts automatically after the
  last item** (continuous loop).
- Implementation approach (to be fixed by ChatGPT Phase 5 code): a playlist
  runner that feeds FFmpeg one item at a time (or a concat playlist file),
  tracks the current item + elapsed offset, and advances on item end.
- **State is persisted** (current playlist, current item, elapsed seconds)
  so a crash/restart resumes from the saved position instead of from the top.

### 2.2 Breaking-news interruption

State machine (server-side only, master prompt §5):

1. App sends `POST /api/breaking-news/start` with the breaking video + repeat
   count (1, 2, 3 or custom).
2. Engine **saves the exact playlist position** (item + elapsed offset),
   then stops the current FFmpeg process.
3. Engine plays the **Breaking News intro**, then the breaking video with
   breaking-news graphics, repeated N times.
4. On completion it **resumes the normal playlist from the exact saved
   position** (not from the start of the item — from the saved offset).
5. If a second breaking news arrives mid-break, it queues/replaces per the
   Phase 4 rules ChatGPT supplies.

### 2.3 Graphics rendering (into the broadcast output)

Rendered by FFmpeg filters on the server, not by the phone (master prompt §7):

| Graphic | FFmpeg mechanism |
|---|---|
| Logo overlay | `overlay` filter, PNG with transparency, top corner |
| Lower-third headline | `drawtext` + `drawbox` |
| Scrolling news ticker | `drawtext` with scrolling x-expression (or overlay video) |
| Date / time | `drawtext` with `%{localtime}` expansion |
| Reporter name / location / category | `drawtext` from the current item's metadata |
| Breaking-news banner | overlay image + `drawtext`, shown only in breaking mode |
| Intro / outro animations | short video clips played as playlist items |

Font note: `drawtext` needs a font file on the server (DejaVu Sans ships
with Ubuntu; an Urdu-capable font such as Noto Nastaliq/Naskh must be
installed via apt for Urdu text — free).

### 2.4 Audio

- Single audio track mixed from the current video's audio; normalize levels
  across items so volume does not jump between news clips.
- Breaking intro stingers mixed in during breaking mode.

### 2.5 Dual output — encode ONCE

One FFmpeg encode, split to both platforms with the **`tee` muxer** — two
separate encodes would double the CPU load on a 2-core VM:

```
... -f tee "[f=flv]rtmp://facebook-live-url/<key>|[f=flv]rtmp://youtube-url/<key>"
```

- **Output target: 720p30** (`libx264`, `veryfast` preset) — the realistic
  ceiling on 2 ARM cores with no GPU (see `ORACLE-FREE-TIER.md` §5).
  1080p would need `ultrafast`/lower fps and is a Phase 8 optimization, not
  an MVP goal.
- Inputs are expected to be H.264 already; re-encode is required anyway
  because graphics are burned into the output.
- **Reconnect:** FFmpeg must auto-reconnect on a dropped RTMP connection
  (`-reconnect` flags / process supervisor restart); the engine reports
  stream health to the app.

## 3. Ports and configuration

| Port | Direction | Purpose |
|---|---|---|
| 22 | In | SSH administration |
| 80 | In | HTTP → redirect to HTTPS |
| 443 | In | HTTPS: REST API + WebSocket (app control) |
| 1935 | Out | RTMP to Facebook/YouTube (RTMPS uses 443 instead) |

- Reverse proxy (Caddy or Nginx — both free) terminates HTTPS and forwards
  to the Node server on localhost. Caddy is the simpler choice (automatic
  Let's Encrypt certificates, free).
- Open ports in **both** the OCI security list **and** the on-server iptables
  (see `ORACLE-FREE-TIER.md` §8).

## 4. 24/7 operation and crash recovery

- **systemd service** for the Node server: auto-start on boot, auto-restart
  on crash (`Restart=always`), logs to journald.
- **Playback state persisted** to SQLite on every item change, so a restart
  resumes the playlist from the saved position.
- **FFmpeg supervised by the Node engine**: if the FFmpeg process dies, the
  engine restarts it and resumes from the saved state; the app shows stream
  health (LIVE / RECONNECTING / OFFLINE).
- **Health checks:** `/health` endpoint (exists in the skeleton) + a
  watchdog that restarts the broadcast if no output is produced.
- **Logs:** structured logs (winston, already a dependency) + broadcast
  history in the database (master prompt §10, §12 audit logs).

## 5. Media storage

- Media files live on the VM's **block volume** (200 GB total Always Free
  allowance, boot volume included). Uploads go through the API (multer,
  already a dependency) and are stored under a `media/` directory.
- At ~1 GB/hour for 720p news video, ~150 GB of media fits after the OS.
  The media library needs a storage quota + cleanup of old items (Phase 2
  concern).
- Object Storage (20 GB free) is too small for a video library — it is only
  a backup/overflow option, not the primary store.

## 6. API surface (planned — routes come with their phases)

| Area | Endpoints (planned) | Phase |
|---|---|---|
| Media | `POST/GET/DELETE /api/media` (upload, list, search, delete) | 2 |
| Playlists | `/api/playlists` (CRUD, reorder, play state) | 3 |
| Breaking news | `/api/breaking-news` (trigger, repeat, status) | 4 |
| Broadcast | `/api/broadcast` (start/stop/pause/resume, status) | 5 |
| Streaming | `/api/streaming` (Facebook/YouTube status, reconnect) | 6 |
| Graphics | `/api/graphics`, `/api/ticker` | 7 |
| Auth | `/api/auth` (login, roles Admin/Editor/Reporter) | 8 |
| System | `/health`, `/api/history`, `/api/logs` | 1 / 8 |

Real-time control/status goes over **WebSocket** (same server, `ws`
dependency already present).

## 7. Deploy checklist (when the VM is ready)

1. VM created per `ORACLE-FREE-TIER.md` §6–§8 (Ubuntu 24.04, A1 2/12,
   ports open in both firewalls).
2. `sudo apt install -y ffmpeg` (+ an Urdu font package for `drawtext`).
3. Install Node.js 22 LTS (arm64) + copy this `server/` folder to the VM.
4. `npm install` (production deps only: `npm ci --omit=dev`).
5. Copy `.env.example` → `.env`, set `JWT_SECRET` and (Phase 6) stream keys.
6. `npm run build` → systemd service file → `systemctl enable/start`.
7. Point Caddy/Nginx at localhost:3000 with a domain + HTTPS.
8. Smoke test: start a test playlist, verify the stream reaches Facebook +
   YouTube test destinations, verify resume-after-restart.

## 8. What is needed next (from ChatGPT Phase 5)

- Playlist service: sequential play, auto-repeat, resume position.
- FFmpeg orchestration: spawn/supervise/restart, concat or per-item input,
  tee muxer dual RTMP output, reconnect.
- Breaking-news service: interrupt, intro, repeat, resume at exact offset.
- Broadcast API routes + WebSocket events (start/stop/pause/resume/status).
- Database schema + state persistence (users, media, playlists,
  playlist_items, breaking_news, broadcasts, stream_configs, audit_logs).
- Graphics service (Phase 7) and streaming service (Phase 6) build on top of
  this engine — they do not replace it.

**Do NOT write any of the above here** — this is preparation only. The
engine code arrives with ChatGPT Phase 5 and is added to the skeleton
folders (`src/services/`, `src/ffmpeg/`, `src/routes/`, `src/db/`).
