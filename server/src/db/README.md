# src/db — Phase 1 placeholder

Database layer comes from ChatGPT (Phase 2/5):

- MVP: Node's built-in `node:sqlite` (Node 24, no npm package, no native
  build). Verified working on this VM. Single file — `data/broadcasting.db`.
  NOTE: `better-sqlite3` was tried first but its native build fails on this
  VM (node-gyp headers extract hits EPERM/fchown in the sandbox) — it is NOT
  in package.json. It remains an option on the Oracle Free Tier VM or when
  ChatGPT supplies DB code that needs it.
- Production target (master prompt §2): PostgreSQL on the same free VM
  (or Firebase free tier) — switch when the user asks for it.

Tables (planned): users, roles, media, playlists, playlist_items,
breaking_news, broadcasts, stream_configs, audit_logs.

No DB files yet — do not invent them here.
