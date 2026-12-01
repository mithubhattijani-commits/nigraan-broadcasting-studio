# Nigraan Cloud Engine — Deployment Guide

Backend for Nigraan Broadcasting Studio. Node.js + Express + FFmpeg.
Plays a playlist of uploaded videos in a continuous loop and streams
it simultaneously to Facebook and YouTube (FFmpeg tee muxer, RTMPS),
with professional news graphics burned in (Urdu ticker, breaking
banner, reporter lower-thirds, Nigraan TV logo overlay).

## 1. VPS requirements

- **Oracle Cloud Free Tier Ampere A1** (or any Ubuntu VPS):
  Ubuntu 24.04, 2 OCPU / 12 GB RAM, 200 GB block storage.
- **Node.js 20+** (LTS) and **FFmpeg 6+** with `ffprobe`:
  `sudo apt update && sudo apt install -y nodejs npm ffmpeg`
  Verify: `node --version`, `ffmpeg -version`, `ffprobe -version`.
- **Urdu font** (required for the graphics — the broadcast will not
  start without it):
  `sudo apt install -y fonts-noto-core`
  Verify: `ls /usr/share/fonts/truetype/noto/NotoNaskhArabic-Regular.ttf`
  and `fc-list | grep -i naskh`. FFmpeg must have drawtext with
  FreeType + HarfBuzz + FriBidi (verify: `ffmpeg -filters | grep
  drawtext` and `ffmpeg -buildconf | grep -E 'freetype|harfbuzz|fribidi'`).
- **Ports**: inbound 22 (SSH), 80 (HTTP), 443 (HTTPS).
  Outbound 1935 (RTMP) / 443 (RTMPS) must be open.
- **Persistent disk**: all media and state live under `data/` inside the
  project folder. Never put `data/` on `/tmp` — `/tmp` is wiped on reboot.

## 2. Install

```bash
git clone https://github.com/mithubhattijani-commits/nigraan-broadcasting-studio.git
cd nigraan-broadcasting-studio/nigraan-cloud-engine
npm install
cp .env.example .env
```

Edit `.env` (never commit it, never share it):

```bash
# Generate two strong tokens (at least 32 characters each):
#   node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"
PORT=3000
# Bind localhost only (v1.0.2 default) — nginx is the only way in.
HOST=127.0.0.1
# Trust X-Forwarded-For from the nginx proxy only when true.
TRUST_PROXY=false
API_TOKEN_OPERATOR=<paste the generated operator token here>
API_TOKEN_READONLY=<paste the generated read-only token here>
FFMPEG_PATH=ffmpeg
FFPROBE_PATH=ffprobe

# Full publishing URLs from the respective platform dashboards.
# Keep both values private — they contain the stream keys.
FACEBOOK_RTMPS_URL=rtmps://<facebook-server>/<facebook-stream-key>
YOUTUBE_RTMPS_URL=rtmps://<youtube-server>/<youtube-stream-key>

# Urdu-capable font installed on the cloud server
GRAPHICS_FONT_PATH=/usr/share/fonts/truetype/noto/NotoNaskhArabic-Regular.ttf

# Media storage quota in MB (v1.0.2, default 150000 ≈ 150 GB).
# Uploads are refused with 413 at ≥90% of quota, under 5 GB disk
# free, or when a single upload would exceed the quota.
MEDIA_QUOTA_MB=150000

# Failure alerts (v1.0.2, optional — empty = alerts off). ntfy.sh
# needs no account: pick a topic name and subscribe to it in the
# ntfy app (or at https://ntfy.sh/<topic>). The webhook receives the
# same alert as JSON { title, message, severity, at }.
ALERT_NTFY_TOPIC=
ALERT_WEBHOOK_URL=

# YouTube privacy (v1.0.1, optional). All three enable privacy
# control via the YouTube Live Streaming API; without them the stream
# still starts with YouTube's default visibility.
YOUTUBE_OAUTH_CLIENT_ID=
YOUTUBE_OAUTH_CLIENT_SECRET=
YOUTUBE_OAUTH_REFRESH_TOKEN=

# Facebook privacy tokens (v1.0.1: STORED, NOT USED — RTMP cannot set
# Facebook live privacy; reserved for a future Graph API version).
FACEBOOK_PAGE_ID=
FACEBOOK_PAGE_ACCESS_TOKEN=
```

`FACEBOOK_RTMPS_URL`, `YOUTUBE_RTMPS_URL`, `API_TOKEN_OPERATOR`,
`API_TOKEN_READONLY` and the five privacy tokens above are secrets.
They never appear in any API response or log — the server scrubs them
(full URL, hostname, and stream-key segment for the publishing URLs;
the token values themselves for the two API tokens and the five
privacy tokens) before storing or returning FFmpeg output. Keep them
out of screenshots, chat, and git.

**Migrating from v1.0.1:** the old single `API_TOKEN` is IGNORED in
v1.0.2 — it grants nothing and the server will not start without the
two new tokens. Generate two fresh tokens, set
`API_TOKEN_OPERATOR` (full control) and `API_TOKEN_READONLY`
(GET-only) in `.env`, and update the app's Settings with the right
token for its role. There is no migration path for the old token —
it must be replaced.

**Logo:** copy the Nigraan TV logo to `assets/nigraan_logo.png`
before the first broadcast (it is overlaid top-right). If the file
is missing, the broadcast runs without the logo overlay — the
`GET /api/graphics` response reports `"logoConfigured": false`.

## 3. systemd — restart on crash and on reboot

Create `/etc/systemd/system/nigraan-cloud-engine.service`:

```ini
[Unit]
Description=Nigraan Broadcasting Studio Cloud Engine
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nigraan
WorkingDirectory=/home/nigraan/nigraan-broadcasting-studio/nigraan-cloud-engine
EnvironmentFile=/home/nigraan/nigraan-broadcasting-studio/nigraan-cloud-engine/.env
ExecStart=/usr/bin/node server.js
Restart=always
RestartSec=5
# Rate-limit restarts: a persistent startup failure (e.g. bad .env)
# must not loop forever. systemd stops trying after 5 restarts in
# 60 s (audit 1.74); the failure is then visible in
# `systemctl status` instead of churning the log.
StartLimitIntervalSec=60
StartLimitBurst=5
# Never restart FFmpeg in a tight loop from inside the app; systemd
# restarts the whole backend if it crashes (see server.js notes).
# Crash recovery: if the server was SIGKILLed, its FFmpeg child can
# survive as an orphan and keep streaming. On startup the server
# kills any FFmpeg referencing its own playlist file — BOTH the
# playlist list and the breaking list — so a systemd restart can
# never produce duplicate streams.
# Auto-resume (v1.0.2): a broadcast that was running when the VPS
# reboots or the process crashes IS resumed automatically on the
# next start (from data/broadcast-state.json, at the exact item +
# offset; max 5 attempts with backoff, then error + alert). Only an
# explicit API stop prevents the resume.

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable nigraan-cloud-engine
sudo systemctl start nigraan-cloud-engine
sudo systemctl status nigraan-cloud-engine
sudo journalctl -u nigraan-cloud-engine -f   # live logs
```

Note: a broadcast that was running when the VPS reboots IS
auto-resumed (v1.0.2) — the engine restarts it from
`data/broadcast-state.json` at the exact item + offset. Media and
playlist survive the reboot — they are stored in `data/` on
persistent disk. Only an explicit `POST /api/broadcast/stop`
prevents the resume.

## 4. nginx reverse proxy + HTTPS

The app itself serves plain HTTP on `PORT` (localhost only in
production — see below). nginx terminates HTTPS.

`/etc/nginx/sites-available/nigraan-cloud-engine`:

```nginx
server {
    listen 80;
    server_name stream.nigraantv.xyz;   # your subdomain
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    server_name stream.nigraantv.xyz;

    ssl_certificate     /etc/letsencrypt/live/stream.nigraantv.xyz/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/stream.nigraantv.xyz/privkey.pem;

    # Large video uploads (default client body limit is 1 MB).
    client_max_body_size 2048m;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        # Uploads can take minutes — do not time out early.
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
```

```bash
sudo ln -s /etc/nginx/sites-available/nigraan-cloud-engine /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
sudo certbot --nginx -d stream.nigraantv.xyz   # free Let's Encrypt cert
```

The app trusts one proxy (`app.set('trust proxy', 1)`) only when
`TRUST_PROXY=true` is set in `.env` — otherwise a direct client
could spoof `X-Forwarded-For` and defeat the rate limiters. Do not
expose the app port directly to the internet: the app binds
`127.0.0.1` by default (`HOST` env) and is reachable only through
nginx. The old `ufw deny 3000` step is no longer the thing the
security depends on, but keep the firewall closed anyway (`ufw`
allows only 22/80/443).

## 5. Persistent disk layout

```
nigraan-cloud-engine/
├── server.js
├── package.json
├── .env            # secrets — never in git
├── data/
│   ├── media.json          # media library (survives restarts)
│   ├── playlist.json       # playlist (survives restarts)
│   ├── broadcast-state.json # wasLive + playlist + item + offset (v1.0.2 auto-resume)
│   ├── ffmpeg-playlist.txt # generated at broadcast start
│   ├── ffmpeg-breaking.txt # generated at breaking start
│   ├── graphics/
│   │   ├── ticker.txt / breaking.txt / reporter.txt / location.txt
│   │   ├── reporter.json       # reporter settings (v1.0.1)
│   │   └── reporter_photo.png  # reporter photo (v1.0.1)
│   └── videos/             # uploaded videos (persistent disk)
└── node_modules/
```

- `data/` is the only state. Back it up before upgrades:
  `tar -czf backup-$(date +%F).tar.gz data/ .env`
- Uploads go straight to `data/videos/` — never to `/tmp`.
- Graphics text lives in `data/graphics/` (`ticker.txt`,
  `breaking.txt`, `reporter.txt`, `location.txt`) — also persistent,
  also covered by the backup above. So are the reporter photo
  (`data/graphics/reporter_photo.png`) and the reporter settings
  (`data/graphics/reporter.json`) — both live inside `data/` and are
  backed up with it.
- The `data/videos/` folder grows with uploads; check disk usage
  regularly (`df -h`, `du -sh data/videos`). The server enforces a
  quota (`MEDIA_QUOTA_MB`, default 150000) and refuses uploads with
  413 at ≥90% of quota or under 5 GB disk free — but delete
  unneeded videos through the API (`DELETE /api/media/:id`, 409
  while in the playlist) instead of hand-editing `data/media.json`
  while the server is stopped. A corrupt `media.json` /
  `playlist.json` is now recovered from its `.bak` (or preserved as
  `.bak`) instead of silently resetting to empty.

## 6. Environment variables

| Variable | Required | Default | Notes |
|---|---|---|---|
| `PORT` | no | `3000` | HTTP port the app listens on |
| `HOST` | no | `127.0.0.1` | Bind address — localhost by default, behind nginx |
| `TRUST_PROXY` | no | `false` | Set `true` only behind the nginx proxy; otherwise `X-Forwarded-For` is not trusted |
| `API_TOKEN_OPERATOR` | yes | — | Min 32 chars. Full control. Server refuses to start without it |
| `API_TOKEN_READONLY` | yes | — | Min 32 chars. GET-only. Server refuses to start without it |
| `MEDIA_QUOTA_MB` | no | `150000` | Media storage quota in MB; uploads refused with 413 at ≥90% or over-quota |
| `DISK_FREE_MIN_MB` | no | `5120` | Minimum disk free space in MB; uploads refused with 413 below it |
| `MEDIA_MAX_UPLOAD_BYTES` | no | `2147483648` (2 GB) | Single-upload cap; oversize uploads return 413 |
| `ALERT_NTFY_TOPIC` | no | — (off) | ntfy.sh topic for failure alerts (no account needed) |
| `ALERT_WEBHOOK_URL` | no | — (off) | Generic webhook URL for the same failure alerts (JSON) |
| `DEST_MAX_FAILURES` | no | `6` | Failed FIFO recoveries before a destination is declared dead + detached |
| `DEST_REATTACH_MS` | no | `300000` (5 min) | How often a dead destination is retried |
| `AUTO_RESUME_MAX_ATTEMPTS` | no | `5` | Auto-resume attempts after a crash before giving up + alerting |
| `AUTO_RESUME_BACKOFF_MS` | no | `5000` | Base backoff between auto-resume attempts (doubles each time, capped at 60 s) |
| `FACEBOOK_RTMPS_URL` | yes (for broadcast) | — | Full RTMPS publish URL incl. stream key |
| `YOUTUBE_RTMPS_URL` | yes (for broadcast) | — | Full RTMPS publish URL incl. stream key |
| `FFMPEG_PATH` | no | `ffmpeg` | Path to the ffmpeg binary |
| `FFPROBE_PATH` | no | `ffprobe` | Path to the ffprobe binary (upload validation) |
| `GRAPHICS_FONT_PATH` | yes (for broadcast) | — | Urdu-capable font, e.g. Noto Naskh Arabic |
| `YOUTUBE_OAUTH_CLIENT_ID` | no (privacy off without it) | — | OAuth2 client id for the YouTube Live Streaming API (Data API v3) |
| `YOUTUBE_OAUTH_CLIENT_SECRET` | no (privacy off without it) | — | OAuth2 client secret, same flow |
| `YOUTUBE_OAUTH_REFRESH_TOKEN` | no (privacy off without it) | — | Long-lived refresh token for the channel that owns the YouTube stream; minted ONCE by the operator via the Google OAuth consent flow (offline access, scope `https://www.googleapis.com/auth/youtube`) |
| `FACEBOOK_PAGE_ID` | no (stored, unused in v1.0.1) | — | Facebook Page that receives the stream; reserved for a future Graph API version |
| `FACEBOOK_PAGE_ACCESS_TOKEN` | no (stored, unused in v1.0.1) | — | Long-lived Page access token; reserved for the same future Graph API use |
| `RATE_LIMIT_GENERAL_MAX` | no | `600` | Requests per 15 min per IP on `/api/*` |
| `RATE_LIMIT_GENERAL_WINDOW_MS` | no | `900000` (15 min) | General rate-limit window in ms |
| `RATE_LIMIT_UPLOAD_MAX` | no | `10` | Uploads per hour per IP |
| `RATE_LIMIT_UPLOAD_WINDOW_MS` | no | `3600000` (1 hour) | Upload rate-limit window in ms |

## 7. Updating

```bash
cd nigraan-broadcasting-studio/nigraan-cloud-engine
git pull
npm install
sudo systemctl restart nigraan-cloud-engine
curl http://127.0.0.1:3000/health
```

## 8. Monitoring

- Health: `curl https://stream.nigraantv.xyz/health`
  → `{"success":true,"service":"Nigraan Cloud Engine","status":"available","broadcastState":"live"}`
  (`broadcastState` is `"live"` | `"sending"` | `"error"` |
  `"offline"` — `"error"` / `"offline"` means the broadcast is
  down even though the service is up).
- Broadcast: `GET /api/broadcast/status` with the Bearer token.
  Status is honest: `starting` → `sending` → `live` only when
  FFmpeg is writing frames into the tee muxer, `error` with the real
  reason on failure. `live` does NOT prove Facebook or YouTube
  received anything — confirm on YouTube Live Control Room and
  Facebook Live Producer before calling a stream live.
- Logs: `sudo journalctl -u nigraan-cloud-engine -f`
  (both publishing URLs and the API token are scrubbed from all log lines.)

## 9. Security checklist (production)

- [ ] `.env` exists, strong random `API_TOKEN_OPERATOR` and
  `API_TOKEN_READONLY` (64 hex chars each), never in git
- [ ] Port 3000 not reachable from the internet (nginx only; the
  app binds `127.0.0.1` by default)
- [ ] HTTPS via certbot, cert auto-renewal enabled
- [ ] `data/` on persistent disk, backed up
- [ ] `ufw` allows only 22/80/443
- [ ] `/proc` mounted with `hidepid=2` so other users on the VPS cannot
  see the FFmpeg command line in `ps` (it contains both RTMPS stream
  keys as arguments — this cannot be hidden from the process list itself)
- [ ] `sudo systemctl status nigraan-cloud-engine` shows active

## 10. Phase 6 + 7 — implemented (Facebook + YouTube + graphics)

- Simultaneous streaming to Facebook and YouTube via the FFmpeg
  `tee` muxer (RTMPS only, FIFO recovery, one destination failing
  does not stop the other). `FACEBOOK_RTMPS_URL` /
  `YOUTUBE_RTMPS_URL` replace the old single `RTMP_URL`.
- `GET /api/broadcast/destinations` — per-destination configuration.
- Status values `starting` / `sending` / `live` (frames into the tee
  muxer only — per-destination delivery is NOT verified by the API).
- News graphics burned in: Urdu ticker, breaking banner, reporter
  lower-thirds (Noto Naskh Arabic font, `GRAPHICS_FONT_PATH`), logo
  overlay from `assets/nigraan_logo.png`.
- `GET` / `PUT /api/graphics` — update graphics text live (FFmpeg
  `reload=1`); no restart needed. Mid-stream reload is not yet
  verified live (needs a real destination).
- Secret scrubbing covers both publishing URLs (full URL, hostname,
  stream-key segment) in addition to the API token.

## 11. v1.0.1 — implemented (reporter photo, breaking news, privacy)

- Reporter photo upload (`POST /api/graphics/reporter/photo`, 10 MB,
  PNG/JPEG, magic-byte checked) stored at the single fixed path
  `data/graphics/reporter_photo.png`; reporter settings in
  `data/graphics/reporter.json`. Both are inside `data/` and covered
  by the backup in §5.
- Breaking news interrupts the playlist loop and resumes it from the
  top when the breaking run finishes (exit 0) or is stopped. (v1.0.2
  supersedes this: the resume is now at the exact interrupted item +
  offset.)
- Broadcast start accepts optional `privacy`; YouTube privacy is
  applied via the Live Streaming API when the three
  `YOUTUBE_OAUTH_*` tokens are set, before FFmpeg spawns. Facebook
  privacy is NOT applied in v1.0.1 — the `FACEBOOK_PAGE_*` tokens are
  stored, not used. All five are secrets and are scrubbed from logs
  and responses.
- No VM exists yet, so none of these values can be saved yet: the
  user gives the RTMP URLs and the OAuth/Page tokens to Apk, who
  writes them into the server `.env` on the VM when the VM is
  created. Until then every start returns the "not configured"
  privacy message and the stream still starts.

## 12. v1.0.2 — implemented (P0 fixes)

- **Two tokens:** `API_TOKEN_OPERATOR` + `API_TOKEN_READONLY`
  (each ≥32 chars, both required). The old single `API_TOKEN` is
  ignored — generate two fresh tokens when upgrading.
- **Bind + proxy:** `HOST` defaults to `127.0.0.1`; `TRUST_PROXY`
  is `1` only when `TRUST_PROXY=true`.
- **Per-destination health:** status/destinations report each
  platform separately; a dead destination is detached (encode
  respawned without it) and retried every 5 minutes.
- **Live preview:** `GET /api/broadcast/preview` (one JPEG, cached
  5 s; `503` when no frame can be produced).
- **Failure alerts:** `ALERT_NTFY_TOPIC` (ntfy.sh) and/or
  `ALERT_WEBHOOK_URL`; 1 alert per 5 min per kind.
- **Auto-resume:** `data/broadcast-state.json` persists the live
  state; a crash/reboot resumes the broadcast at the exact item +
  offset (max 5 attempts, then `error` + alert). Only an explicit
  API stop prevents the resume. systemd unit has explicit
  `StartLimitIntervalSec=60` / `StartLimitBurst=5`.
- **Media delete + quota:** `DELETE /api/media/:id` (409 while in
  the playlist); `MEDIA_QUOTA_MB` (default 150000); 413 refusals at
  ≥90% quota, < 5 GB disk free, or over-quota; oversize uploads are
  413. Corrupt `media.json` / `playlist.json` recovers from `.bak`.
- **Exact breaking resume:** resume at the exact item + offset
  (`-ss`); `resumePosition` in the breaking status.
- **Normalisation:** ffprobe metadata stored at upload; every clip
  normalised to 1280×720 / 25 fps / yuv420p / AAC stereo in the
  single encode.
- **YouTube privacy calls** time out after 10 s each; the
  double-start race is closed (stop during starting → 409
  `{error:"starting"}`); the orphan sweep covers the breaking child.

## 13. v1.0.3 — implemented (free multi-server foundation)

- **Persisted breaking state, clock-skew guard, state export/import,
  R2 sync, retention, conductor heartbeat** — see API.md §v1.0.3.
  No behaviour change when R2 / conductor are unconfigured.
- **R2 bucket:** `nigraan-broadcasting-media` (Cloudflare free 10 GB
  tier). The engine's R2 API token is read/write on that bucket ONLY.

## 14. Secrets runbook — per-server `.env` provisioning (v1.0.3 §2.4)

Every server (primary AND backup) gets the SAME `.env` values for the
shared secrets, provisioned by hand on each machine — never copied
through R2, the conductor (Durable Object), or the app:

1. On the operator's machine, generate the shared values ONCE:
   `node -e "console.log(require('crypto').randomBytes(32).toString('hex'))"`
   (twice — `API_TOKEN_OPERATOR`, `API_TOKEN_READONLY`).
2. Copy the SAME `API_TOKEN_OPERATOR`, `API_TOKEN_READONLY`,
   `FACEBOOK_RTMPS_URL`, `YOUTUBE_RTMPS_URL`, YouTube OAuth tokens,
   Facebook Page tokens, `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`,
   `R2_SECRET_ACCESS_KEY`, `CONDUCTOR_REGISTER_SECRET` into each
   server's `.env`. The two servers differ ONLY in `SERVER_ID`,
   `SERVER_ROLE` (`primary` / `backup`), `SERVER_BASE_URL`, and
   `HOST`/`PORT` if the machine differs.
3. `chmod 600 .env`, never commit it, never paste it into chat,
   screenshots, R2 objects, conductor state, or the app. The app
   holds ONLY its own API token (secure storage) and the conductor
   URL — never stream keys, never R2 keys, never the register secret.
4. **Rotation:** generate a new value, put it in BOTH servers' `.env`
   (and, for the conductor secrets, update the Worker secret with
   `wrangler secret put`), restart both engines, THEN revoke the old
   value (R2 token / API token). Rotating one server at a time leaves
   the other server on the old value — do both before revoking.
   The R2 token secret is shown ONCE at creation; if it is lost,
   revoke the token and mint a new one (same procedure).
5. **Conductor secrets** (`CONDUCTOR_OPERATOR_TOKEN`,
   `CONDUCTOR_REGISTER_SECRET`) live ONLY as Worker secrets
   (`wrangler secret put ...`) and in the engines' `.env`
   (register secret only). They are never in `wrangler.toml`, never
   in git, never in the Durable Object state.
