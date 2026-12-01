// Failure alerts (v1.0.2 contract §4). Free channels only:
// ntfy.sh (no account, plain HTTP POST) as primary, plus an optional
// generic webhook URL. Nothing here ever throws or blocks a request —
// a failed alert is logged and dropped.
//
// Env:
//   ALERT_NTFY_TOPIC    — ntfy.sh topic (empty = ntfy disabled)
//   ALERT_WEBHOOK_URL   — generic webhook URL (empty = disabled)
//   ALERT_NTFY_BASE_URL — override for tests (default https://ntfy.sh)
//   ALERT_RATE_LIMIT_MS — per-kind rate limit (default 300000 = 5 min)
//
// Alert kinds: broadcast_error | stall | destination_dead |
// disk_full | quota_refusal | auto_resume_failed.
// Each alert is { title, message, severity, at }.
'use strict';

const ALERT_RATE_LIMIT_MS = Number(
  process.env.ALERT_RATE_LIMIT_MS || 5 * 60 * 1000
);

const lastSentByKind = new Map();

function alertsConfigured() {
  return Boolean(
    (process.env.ALERT_NTFY_TOPIC || '').trim() ||
    (process.env.ALERT_WEBHOOK_URL || '').trim()
  );
}

function shouldSend(kind) {
  const now = Date.now();
  const last = lastSentByKind.get(kind) || 0;
  if (now - last < ALERT_RATE_LIMIT_MS) return false;
  lastSentByKind.set(kind, now);
  return true;
}

function severityToPriority(severity) {
  // ntfy priorities: 5 = urgent, 4 = high, 3 = default.
  if (severity === 'critical') return '5';
  if (severity === 'warning') return '4';
  return '3';
}

async function sendAlert(kind, title, message, severity = 'warning') {
  if (!alertsConfigured()) return false;
  if (!shouldSend(kind)) return false;

  const alert = {
    title,
    message,
    severity,
    at: new Date().toISOString()
  };

  const topic = (process.env.ALERT_NTFY_TOPIC || '').trim();
  const webhook = (process.env.ALERT_WEBHOOK_URL || '').trim();
  const jobs = [];

  if (topic) {
    const base = (
      process.env.ALERT_NTFY_BASE_URL || 'https://ntfy.sh'
    ).replace(/\/$/, '');
    // ntfy Title is an HTTP header: it must be ASCII (a title with
    // an em-dash would make the fetch throw). The JSON body keeps
    // the full title.
    const asciiTitle = title.replace(/[^\x20-\x7E]/g, '-');
    jobs.push(
      fetch(`${base}/${encodeURIComponent(topic)}`, {
        method: 'POST',
        headers: {
          Title: asciiTitle,
          Priority: severityToPriority(severity),
          'Content-Type': 'application/json'
        },
        body: JSON.stringify(alert),
        signal: AbortSignal.timeout(5000)
      }).catch((error) => {
        console.error(`[alert] ntfy.sh post failed: ${error.message}`);
      })
    );
  }

  if (webhook) {
    jobs.push(
      fetch(webhook, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(alert),
        signal: AbortSignal.timeout(5000)
      }).catch((error) => {
        console.error(`[alert] webhook post failed: ${error.message}`);
      })
    );
  }

  await Promise.allSettled(jobs);
  return true;
}

module.exports = { sendAlert, alertsConfigured };
