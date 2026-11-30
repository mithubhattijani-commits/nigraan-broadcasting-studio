# Nigraan Broadcasting Server

Cloud broadcasting engine for Nigraan Broadcasting Studio.

- **Stack:** Node.js 24 + TypeScript + Express + FFmpeg + RTMP (all free/open-source)
- **Status:** Phase 1 skeleton only — `/health` endpoint, no broadcast logic.
  Real engine code comes from ChatGPT (Phase 5).

## Run (dev)

```bash
npm install
cp .env.example .env   # then set JWT_SECRET
npm run dev            # tsx watch src/index.ts
```

## Build / start

```bash
npm run build
npm start
```

## Deploy target (later, free)

Oracle Cloud Free Tier VM (Always Free ARM instance) — 24/7, no monthly cost.
Card verification is needed once at account setup.

## Rules

- Stream keys live ONLY on this server, never in the app (master prompt §8).
- No paid services. SQLite (better-sqlite3) for MVP; PostgreSQL is the
  production target when the user asks for it.
