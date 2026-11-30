// Nigraan Broadcasting server — Phase 1 skeleton ONLY.
// No broadcast logic. Real engine code comes from ChatGPT (Phase 5).
import 'dotenv/config';
import cors from 'cors';
import express from 'express';
import helmet from 'helmet';

const app = express();
const PORT = Number(process.env.PORT ?? 3000);

app.use(helmet());
app.use(cors());
app.use(express.json());

// Skeleton health check — proves the server boots. Not broadcast logic.
app.get('/health', (_req, res) => {
  res.json({
    ok: true,
    service: 'nigraan-broadcasting-server',
    version: '0.1.0',
  });
});

app.listen(PORT, () => {
  // eslint-disable-next-line no-console
  console.log(`Nigraan Broadcasting server skeleton listening on :${PORT}`);
});
