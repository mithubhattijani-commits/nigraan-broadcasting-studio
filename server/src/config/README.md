# src/config — placeholder (no logic yet)

Server configuration comes from ChatGPT (Phase 5):

- Environment loading + validation (PORT, JWT_SECRET, stream URLs/keys)
- Stream destination config (Facebook / YouTube RTMP URLs)
- FFmpeg defaults (720p30, veryfast — see server/SETUP-PLAN.md §2.5)

Secrets live in `.env` (never committed). No files here yet.
