// R2 shared-media sync (v1.0.3 contract §3).
//
// R2 is OPTIONAL: if R2_ACCOUNT_ID / R2_ACCESS_KEY_ID /
// R2_SECRET_ACCESS_KEY are not all set, every function here degrades
// to local-only (`configured === false`) and the engine runs exactly
// as before. Nothing in this module ever throws on a missing config
// or a failed R2 call — failures are logged and reported as
// `r2Synced: false` so the caller can retry later via the sync job.
//
// Bucket layout:
//   videos/<mediaId>.<ext>          media files
//   graphics/<name>                 graphics files (ticker.txt etc.)
//   snapshots/broadcast-state.json  latest broadcast-state snapshot
//   manifest.json                   [{ key, size, sha256, updatedAt }]
//
// Checksum gate: a file is NEVER treated as playable until its
// SHA-256 matches the manifest/media record. `verifyFile()` is the
// gate; `syncFromManifest()` re-fetches a corrupt local file.
'use strict';

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const DEFAULT_BUCKET = 'nigraan-broadcasting-media';

function r2ConfigFromEnv(env = process.env) {
  const accountId = (env.R2_ACCOUNT_ID || '').trim();
  const accessKeyId = (env.R2_ACCESS_KEY_ID || '').trim();
  const secretAccessKey = (env.R2_SECRET_ACCESS_KEY || '').trim();
  const bucket = (env.R2_BUCKET || DEFAULT_BUCKET).trim() || DEFAULT_BUCKET;
  const configured = Boolean(accountId && accessKeyId && secretAccessKey);
  return {
    configured,
    accountId,
    accessKeyId,
    secretAccessKey,
    bucket,
    endpoint: accountId
      ? `https://${accountId}.r2.cloudflarestorage.com`
      : null
  };
}

function r2KeyForMedia(item) {
  const ext = path.extname(item.fileName || '').toLowerCase() || '.mp4';
  return `videos/${item.id}${ext}`;
}

function computeSha256(filePath) {
  const hash = crypto.createHash('sha256');
  const fd = fs.openSync(filePath, 'r');
  try {
    const buf = Buffer.alloc(1024 * 1024);
    let n;
    while ((n = fs.readSync(fd, buf, 0, buf.length, null)) > 0) {
      hash.update(buf.subarray(0, n));
    }
  } finally {
    fs.closeSync(fd);
  }
  return hash.digest('hex');
}

function sha256OfBuffer(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

// Checksum gate: true only when the file exists, has the expected
// size (when given) and its SHA-256 matches. A record with no
// expected hash cannot be verified — callers treat that as
// unverified (not as verified).
function verifyFile(filePath, { sha256, size } = {}) {
  try {
    const stat = fs.statSync(filePath);
    if (size != null && stat.size !== size) return false;
    if (!sha256) return false;
    return computeSha256(filePath) === sha256;
  } catch {
    return false;
  }
}

// Build the manifest entries for a media list (only items whose
// local file exists and whose hash is known).
function buildManifest(media, videoDir) {
  const entries = [];
  for (const item of media) {
    if (!item || !item.fileName) continue;
    const filePath = path.join(videoDir, item.fileName);
    if (!fs.existsSync(filePath)) continue;
    let sha256 = item.sha256;
    if (!sha256) {
      try { sha256 = computeSha256(filePath); } catch { continue; }
    }
    entries.push({
      key: item.r2Key || r2KeyForMedia(item),
      mediaId: item.id,
      size: item.size != null ? item.size : fs.statSync(filePath).size,
      sha256,
      updatedAt: item.uploadedAt || new Date().toISOString()
    });
  }
  return entries;
}

function createR2Sync({ env = process.env, client = null } = {}) {
  const config = r2ConfigFromEnv(env);
  let s3 = client;
  let sdkError = null;

  function getClient() {
    if (s3) return s3;
    if (!config.configured) return null;
    try {
      // Lazy require: local-only mode must work even if the SDK is
      // absent (and the require cost is paid only when R2 is used).
      const { S3Client } = require('@aws-sdk/client-s3');
      s3 = new S3Client({
        region: 'auto',
        endpoint: config.endpoint,
        credentials: {
          accessKeyId: config.accessKeyId,
          secretAccessKey: config.secretAccessKey
        }
      });
      return s3;
    } catch (error) {
      sdkError = error;
      return null;
    }
  }

  async function putObject(key, body, contentType) {
    const c = getClient();
    if (!c) return { ok: false, error: sdkError ? sdkError.message : 'R2 not configured' };
    try {
      const { PutObjectCommand } = require('@aws-sdk/client-s3');
      await c.send(new PutObjectCommand({
        Bucket: config.bucket,
        Key: key,
        Body: body,
        ContentType: contentType
      }));
      return { ok: true };
    } catch (error) {
      return { ok: false, error: error.message };
    }
  }

  async function getObject(key) {
    const c = getClient();
    if (!c) return { ok: false, error: 'R2 not configured' };
    try {
      const { GetObjectCommand } = require('@aws-sdk/client-s3');
      const res = await c.send(new GetObjectCommand({
        Bucket: config.bucket,
        Key: key
      }));
      const buf = Buffer.from(await res.Body.transformToByteArray());
      return { ok: true, body: buf };
    } catch (error) {
      return { ok: false, error: error.message, code: error.name };
    }
  }

  async function deleteObject(key) {
    const c = getClient();
    if (!c) return { ok: false, error: 'R2 not configured' };
    try {
      const { DeleteObjectCommand } = require('@aws-sdk/client-s3');
      await c.send(new DeleteObjectCommand({
        Bucket: config.bucket,
        Key: key
      }));
      return { ok: true };
    } catch (error) {
      return { ok: false, error: error.message };
    }
  }

  // Upload one media file to R2 (key videos/<id>.<ext>).
  async function uploadMedia(item, filePath) {
    if (!config.configured) return { ok: false, error: 'R2 not configured' };
    const key = r2KeyForMedia(item);
    const body = fs.createReadStream(filePath);
    const res = await putObject(key, body, 'video/mp4');
    return res.ok ? { ok: true, key } : { ok: false, error: res.error, key };
  }

  async function uploadGraphics(name, filePath) {
    if (!config.configured) return { ok: false, error: 'R2 not configured' };
    return putObject(`graphics/${name}`, fs.createReadStream(filePath), 'text/plain');
  }

  async function fetchManifest() {
    const res = await getObject('manifest.json');
    if (!res.ok) {
      if (res.code === 'NoSuchKey' || /NoSuchKey|404/.test(res.error || '')) {
        return { ok: true, manifest: [] };
      }
      return { ok: false, error: res.error, manifest: [] };
    }
    try {
      const manifest = JSON.parse(res.body.toString('utf8'));
      return { ok: true, manifest: Array.isArray(manifest) ? manifest : [] };
    } catch (error) {
      return { ok: false, error: `manifest.json is not valid JSON: ${error.message}`, manifest: [] };
    }
  }

  async function putManifest(manifest) {
    return putObject(
      'manifest.json',
      Buffer.from(JSON.stringify(manifest, null, 2), 'utf8'),
      'application/json'
    );
  }

  async function putBroadcastStateSnapshot(state) {
    return putObject(
      'snapshots/broadcast-state.json',
      Buffer.from(JSON.stringify(state, null, 2), 'utf8'),
      'application/json'
    );
  }

  // Download only files the local cache lacks or whose checksum
  // fails. Returns { downloaded, skipped, failed } with mediaIds.
  // `onFile` (optional) is called after each verified download with
  // (entry, filePath) so the caller can update its media record.
  async function syncFromManifest(manifest, { videoDir, onFile } = {}) {
    const result = { downloaded: [], skipped: [], failed: [] };
    if (!config.configured) return result;
    for (const entry of manifest) {
      if (!entry || !entry.key || !entry.mediaId) continue;
      const ext = path.extname(entry.key);
      const fileName = `${entry.mediaId}${ext}`;
      const filePath = path.join(videoDir, fileName);
      if (verifyFile(filePath, entry)) {
        result.skipped.push(entry.mediaId);
        continue;
      }
      const res = await getObject(entry.key);
      if (!res.ok) {
        result.failed.push({ mediaId: entry.mediaId, error: res.error });
        continue;
      }
      if (entry.sha256 && sha256OfBuffer(res.body) !== entry.sha256) {
        result.failed.push({ mediaId: entry.mediaId, error: 'checksum mismatch on download' });
        continue;
      }
      // Atomic-ish local write: .tmp + rename, never a half file
      // where the player expects a complete one.
      const tmp = `${filePath}.tmp`;
      fs.writeFileSync(tmp, res.body);
      fs.renameSync(tmp, filePath);
      if (onFile) {
        try { await onFile(entry, filePath); } catch {}
      }
      result.downloaded.push(entry.mediaId);
    }
    return result;
  }

  return {
    config,
    get configured() { return config.configured; },
    r2KeyForMedia,
    computeSha256,
    sha256OfBuffer,
    verifyFile,
    buildManifest,
    putObject,
    getObject,
    deleteObject,
    uploadMedia,
    uploadGraphics,
    fetchManifest,
    putManifest,
    putBroadcastStateSnapshot,
    syncFromManifest
  };
}

module.exports = {
  createR2Sync,
  r2ConfigFromEnv,
  r2KeyForMedia,
  computeSha256,
  sha256OfBuffer,
  verifyFile,
  buildManifest,
  DEFAULT_BUCKET
};
