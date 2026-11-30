# src/state — placeholder (no logic yet)

Playback-state persistence comes from ChatGPT (Phase 5):

- Current playlist, current item, elapsed offset — saved on every change
- Restored on server restart so broadcasting resumes, not restarts

Backed by SQLite (`data/broadcasting.db`). No files here yet.
