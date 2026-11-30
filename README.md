# Nigraan Broadcasting Studio

**نگراان براڈکاسٹنگ اسٹوڈیو** — professional cloud-based automated news
broadcasting system (OBS / TV channel automation style).

- **App (Flutter, Android):** the control room on the phone.
- **Server (Node.js/TypeScript + FFmpeg):** the actual 24/7 broadcasting,
  runs independently of the phone.
- **Streaming:** RTMP/RTMPS to Facebook Page + YouTube Channel.
- **All free / open-source only** (user rule). Server target: Oracle Cloud
  Free Tier (Always Free VM, no monthly cost).

## Layout

| Path | What |
|---|---|
| `MASTER-PROMPT.md` | Full spec from the user (8 phases) |
| `app/` | Flutter control-room app (package `com.nigraantv.broadcasting`) |
| `server/` | Node.js/TypeScript cloud broadcasting engine |
| `SETUP-REPORT.md` | Phase 1 setup report (environment, structure, dependencies) |

## Status

- **Phase 1 setup: DONE** (structure + dependencies only, no feature code).
- **Waiting for ChatGPT Phase 1 code** (dashboard, navigation, screen layouts)
  — fast-track: user will bring ALL phases' code at once; implementation is
  split across parallel agents (app, server, streaming, graphics).
- **MVP first:** core broadcasting — playlists + RTMP streaming + breaking news.
  Roles, advanced graphics etc. come after the MVP works.

## Development arrangement (user rule)

ChatGPT provides ALL actual code. Apk/agents prepare structure, add ChatGPT
code to the right files, install dependencies, analyze, test, build — never
independently replace/rewrite ChatGPT code without permission, never delete
working features.
