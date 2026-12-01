const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const DATA_DIR = path.join(__dirname, 'data', 'graphics');
const LOGO_PATH = path.join(__dirname, 'assets', 'nigraan_logo.png');
const REPORTER_FILE = path.join(DATA_DIR, 'reporter.json');
const PHOTO_PATH = path.join(DATA_DIR, 'reporter_photo.png');
const PHOTO_FILE_NAME = 'reporter_photo.png';

const FILES = {
  ticker: path.join(DATA_DIR, 'ticker.txt'),
  breaking: path.join(DATA_DIR, 'breaking.txt'),
  reporter: path.join(DATA_DIR, 'reporter.txt'),
  location: path.join(DATA_DIR, 'location.txt')
};

const DEFAULTS = {
  ticker: 'نگراان TV عوام کی آواز',
  breaking: '',
  reporter: '',
  location: ''
};

// Reporter settings (§2.2 of the v1.0.1 contract). reporter.json is the
// source of truth for the reporter block; reporter.txt / location.txt
// remain the live text sources FFmpeg reads (textfile + reload=1).
const REPORTER_DEFAULTS = {
  name: '',
  location: '',
  photo: null,
  bgRemoved: false,
  bgMode: 'none',
  replaceColor: null,
  keyColor: null,
  keyTolerance: 0.30,
  position: { x: 0.014, y: 0.125 },
  scale: 1.0,
  hidden: false,
  fontId: 'jameel_kasheeda',
  showName: true
};

const BG_MODES = ['none', 'remove', 'replace', 'chroma'];

function cleanText(value, maxLength = 500) {
  if (typeof value !== 'string') {
    throw new Error('Graphics text must be a string.');
  }

  return value
    .replace(/[\r\n\t]/g, ' ')
    .replace(/\0/g, '')
    .trim()
    .slice(0, maxLength);
}

function ensureGraphicsFiles() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  fs.mkdirSync(path.dirname(LOGO_PATH), { recursive: true });

  for (const [key, filePath] of Object.entries(FILES)) {
    if (!fs.existsSync(filePath)) {
      fs.writeFileSync(filePath, DEFAULTS[key], 'utf8');
    }
  }
}

function writeJsonAtomic(file, data) {
  const tempFile = `${file}.tmp`;
  fs.writeFileSync(tempFile, JSON.stringify(data, null, 2), 'utf8');
  fs.renameSync(tempFile, file);
}

// Read reporter.json merged over defaults. A missing or corrupt file
// yields the defaults; a stored field with the wrong type falls back
// to its default (never crashes the graphics path).
function getReporterSettings() {
  const settings = {
    ...REPORTER_DEFAULTS,
    position: { ...REPORTER_DEFAULTS.position }
  };

  let stored = null;
  try {
    stored = JSON.parse(fs.readFileSync(REPORTER_FILE, 'utf8'));
  } catch {
    return settings;
  }

  if (!stored || typeof stored !== 'object' || Array.isArray(stored)) {
    return settings;
  }

  if (typeof stored.name === 'string') settings.name = stored.name;
  if (typeof stored.location === 'string') settings.location = stored.location;
  if (stored.photo === null || (stored.photo && typeof stored.photo === 'object')) {
    settings.photo = stored.photo;
  }
  if (typeof stored.bgRemoved === 'boolean') settings.bgRemoved = stored.bgRemoved;
  if (typeof stored.bgMode === 'string' && BG_MODES.includes(stored.bgMode)) {
    settings.bgMode = stored.bgMode;
  }
  if (stored.replaceColor === null || typeof stored.replaceColor === 'string') {
    settings.replaceColor = stored.replaceColor;
  }
  if (stored.keyColor === null || typeof stored.keyColor === 'number') {
    settings.keyColor = stored.keyColor;
  }
  if (typeof stored.keyTolerance === 'number') settings.keyTolerance = stored.keyTolerance;
  if (stored.position && typeof stored.position === 'object') {
    if (typeof stored.position.x === 'number') settings.position.x = stored.position.x;
    if (typeof stored.position.y === 'number') settings.position.y = stored.position.y;
  }
  if (typeof stored.scale === 'number') settings.scale = stored.scale;
  if (typeof stored.hidden === 'boolean') settings.hidden = stored.hidden;
  if (typeof stored.fontId === 'string') settings.fontId = stored.fontId;
  if (typeof stored.showName === 'boolean') settings.showName = stored.showName;

  return settings;
}

function writeReporterSettings(settings) {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  writeJsonAtomic(REPORTER_FILE, settings);
}

// Strict validation of a client-supplied `reporter` object (§2.2).
// Returns the merged settings (stored values kept for missing fields).
// Throws Error('<field>: <reason>') on the first invalid field and
// writes NOTHING — the caller must validate before writing anything.
function validateReporterObject(input, base) {
  if (!input || typeof input !== 'object' || Array.isArray(input)) {
    throw new Error('reporter: must be an object');
  }

  const merged = {
    ...base,
    position: { ...base.position },
    photo: base.photo == null ? null : { ...base.photo }
  };

  if (Object.prototype.hasOwnProperty.call(input, 'name')) {
    merged.name = cleanText(input.name, 120);
  }
  if (Object.prototype.hasOwnProperty.call(input, 'location')) {
    merged.location = cleanText(input.location, 120);
  }

  if (Object.prototype.hasOwnProperty.call(input, 'photo')) {
    const photo = input.photo;
    if (photo === null) {
      merged.photo = null;
    } else {
      if (!photo || typeof photo !== 'object' || Array.isArray(photo)) {
        throw new Error('photo: must be an object or null');
      }
      if (photo.fileName !== PHOTO_FILE_NAME) {
        throw new Error('photo.fileName: must be "reporter_photo.png"');
      }
      for (const field of ['width', 'height', 'size']) {
        if (
          typeof photo[field] !== 'number' ||
          !Number.isInteger(photo[field]) ||
          photo[field] < 0
        ) {
          throw new Error(`photo.${field}: must be a non-negative integer`);
        }
      }
      if (typeof photo.hasAlpha !== 'boolean') {
        throw new Error('photo.hasAlpha: must be a boolean');
      }
      if (typeof photo.uploadedAt !== 'string' || !photo.uploadedAt) {
        throw new Error('photo.uploadedAt: must be an ISO-8601 string');
      }
      merged.photo = {
        fileName: PHOTO_FILE_NAME,
        width: photo.width,
        height: photo.height,
        size: photo.size,
        hasAlpha: photo.hasAlpha,
        uploadedAt: photo.uploadedAt
      };
    }
  }

  if (Object.prototype.hasOwnProperty.call(input, 'bgRemoved')) {
    if (typeof input.bgRemoved !== 'boolean') {
      throw new Error('bgRemoved: must be a boolean');
    }
    merged.bgRemoved = input.bgRemoved;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'bgMode')) {
    if (typeof input.bgMode !== 'string' || !BG_MODES.includes(input.bgMode)) {
      throw new Error('bgMode: must be one of: none, remove, replace, chroma');
    }
    merged.bgMode = input.bgMode;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'replaceColor')) {
    const value = input.replaceColor;
    if (value === null) {
      merged.replaceColor = null;
    } else if (typeof value === 'string' && /^#[0-9a-fA-F]{6}$/.test(value)) {
      merged.replaceColor = value;
    } else {
      throw new Error('replaceColor: must be null or "#RRGGBB"');
    }
  }

  if (Object.prototype.hasOwnProperty.call(input, 'keyColor')) {
    const value = input.keyColor;
    if (value === null) {
      merged.keyColor = null;
    } else if (
      typeof value === 'number' &&
      Number.isInteger(value) &&
      value >= 0xFF000000 &&
      value <= 0xFFFFFFFF
    ) {
      merged.keyColor = value;
    } else {
      throw new Error('keyColor: must be null or an ARGB int 0xFF000000–0xFFFFFFFF');
    }
  }

  if (Object.prototype.hasOwnProperty.call(input, 'keyTolerance')) {
    if (
      typeof input.keyTolerance !== 'number' ||
      Number.isNaN(input.keyTolerance) ||
      input.keyTolerance < 0.05 ||
      input.keyTolerance > 0.60
    ) {
      throw new Error('keyTolerance: must be a number 0.05–0.60');
    }
    merged.keyTolerance = input.keyTolerance;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'position')) {
    const pos = input.position;
    if (!pos || typeof pos !== 'object' || Array.isArray(pos)) {
      throw new Error('position: must be an object with x and y');
    }
    if (
      !Object.prototype.hasOwnProperty.call(pos, 'x') ||
      !Object.prototype.hasOwnProperty.call(pos, 'y')
    ) {
      throw new Error('position: both x and y must be present');
    }
    for (const axis of ['x', 'y']) {
      if (
        typeof pos[axis] !== 'number' ||
        Number.isNaN(pos[axis]) ||
        pos[axis] < 0.0 ||
        pos[axis] > 1.0
      ) {
        throw new Error(`position.${axis}: must be a number 0.0–1.0`);
      }
    }
    merged.position = { x: pos.x, y: pos.y };
  }

  if (Object.prototype.hasOwnProperty.call(input, 'scale')) {
    if (
      typeof input.scale !== 'number' ||
      Number.isNaN(input.scale) ||
      input.scale < 0.2 ||
      input.scale > 4.0
    ) {
      throw new Error('scale: must be a number 0.2–4.0');
    }
    merged.scale = input.scale;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'hidden')) {
    if (typeof input.hidden !== 'boolean') {
      throw new Error('hidden: must be a boolean');
    }
    merged.hidden = input.hidden;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'fontId')) {
    if (
      typeof input.fontId !== 'string' ||
      !input.fontId.trim() ||
      input.fontId.length > 64
    ) {
      throw new Error('fontId: must be a non-empty string, max 64 chars');
    }
    merged.fontId = input.fontId;
  }

  if (Object.prototype.hasOwnProperty.call(input, 'showName')) {
    if (typeof input.showName !== 'boolean') {
      throw new Error('showName: must be a boolean');
    }
    merged.showName = input.showName;
  }

  // Unknown fields inside `reporter` are ignored (forward-compatible).
  return merged;
}

// Record photo metadata from an upload (§1.3/§1.5). Optionally also
// store a reporter display name (same validation as §2) and sync it
// to reporter.txt. The photo FILE itself is written by the caller.
function setReporterPhoto(photoMeta, name) {
  const settings = getReporterSettings();
  settings.photo = photoMeta;
  if (name !== undefined) {
    settings.name = cleanText(name, 120);
    fs.writeFileSync(FILES.reporter, settings.name, 'utf8');
  }
  writeReporterSettings(settings);
  return settings;
}

// Clear the photo metadata (DELETE /api/graphics/reporter/photo).
// The file itself is removed by the caller; sending photo: null via
// PUT does NOT delete the file (§2.2).
function clearReporterPhoto() {
  const settings = getReporterSettings();
  settings.photo = null;
  writeReporterSettings(settings);
  return settings;
}

function updateGraphics(data) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error('Invalid graphics data.');
  }

  const has = (key) => Object.prototype.hasOwnProperty.call(data, key);

  // --- Validate EVERYTHING first (all-or-nothing: nothing is written
  // on any invalid field, same rule as the existing handler). ---
  let reporterPatch = null;
  if (has('reporter') && data.reporter !== null && typeof data.reporter === 'object') {
    if (Array.isArray(data.reporter)) {
      throw new Error('reporter: must be a string or an object.');
    }
    reporterPatch = validateReporterObject(data.reporter, getReporterSettings());
  } else if (has('reporter') && data.reporter !== null && typeof data.reporter !== 'string') {
    throw new Error('reporter: must be a string or an object.');
  }

  const legacy = {};
  for (const key of ['ticker', 'breaking']) {
    if (has(key)) {
      const max = key === 'ticker' ? 500 : 120;
      legacy[key] = cleanText(data[key], max);
    }
  }

  let legacyReporter;
  let legacyLocation;
  if (has('reporter') && typeof data.reporter === 'string') {
    legacyReporter = cleanText(data.reporter, 120);
  }
  if (has('location')) {
    legacyLocation = cleanText(data.location, 120);
  }

  // --- Apply writes. ---
  if (legacy.ticker !== undefined) {
    fs.writeFileSync(FILES.ticker, legacy.ticker, 'utf8');
  }
  if (legacy.breaking !== undefined) {
    fs.writeFileSync(FILES.breaking, legacy.breaking, 'utf8');
  }

  // reporter.json is the source of truth for the reporter block and
  // reporter.txt / location.txt are the live text sources FFmpeg
  // reads, so the two write paths are kept in sync: a name/location
  // written through either path lands in both places (otherwise a
  // legacy-only PUT and a reporter-object PUT could disagree about
  // the reporter's name — see §2.1/§2.3 of the contract).
  let settings = getReporterSettings();
  let reporterChanged = false;

  if (reporterPatch) {
    settings = reporterPatch;
    reporterChanged = true;
    fs.writeFileSync(FILES.reporter, settings.name, 'utf8');
    fs.writeFileSync(FILES.location, settings.location, 'utf8');
  }
  if (legacyReporter !== undefined) {
    settings.name = legacyReporter;
    reporterChanged = true;
    fs.writeFileSync(FILES.reporter, legacyReporter, 'utf8');
  }
  if (legacyLocation !== undefined) {
    settings.location = legacyLocation;
    reporterChanged = true;
    fs.writeFileSync(FILES.location, legacyLocation, 'utf8');
  }
  if (reporterChanged) {
    writeReporterSettings(settings);
  }

  return getGraphicsStatus();
}

function getGraphicsStatus() {
  const result = {};

  for (const [key, filePath] of Object.entries(FILES)) {
    result[key] = fs.readFileSync(filePath, 'utf8');
  }

  result.logoConfigured = fs.existsSync(LOGO_PATH);

  const reporterSettings = getReporterSettings();
  result.reporterSettings = reporterSettings;
  // Configured only when the file is on disk AND the metadata says so.
  result.photoConfigured = fs.existsSync(PHOTO_PATH) && reporterSettings.photo != null;

  return result;
}

function escapeFilterPath(value) {
  return value
    .replace(/\\/g, '\\\\')
    .replace(/:/g, '\\:')
    .replace(/'/g, "\\'");
}

// Read an image's pixel dimensions (and whether a PNG carries alpha)
// from its header bytes only — never trusts client-supplied values.
// PNG: IHDR width/height, colour type 4/6 carry alpha.
// JPEG: first SOF0/SOF1/SOF2 segment; JPEG never carries alpha.
// Returns { width, height, hasAlpha } or null when unparseable.
function probeImage(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 10) return null;

  const isPng =
    buffer[0] === 0x89 && buffer[1] === 0x50 &&
    buffer[2] === 0x4e && buffer[3] === 0x47;
  const isJpeg =
    buffer[0] === 0xff && buffer[1] === 0xd8 && buffer[2] === 0xff;

  if (isPng) {
    if (buffer.length < 33) return null;
    if (buffer.toString('ascii', 12, 16) !== 'IHDR') return null;
    const width = buffer.readUInt32BE(16);
    const height = buffer.readUInt32BE(20);
    const colorType = buffer[25];
    if (!width || !height) return null;
    return { width, height, hasAlpha: colorType === 4 || colorType === 6 };
  }

  if (isJpeg) {
    let offset = 2;
    while (offset + 9 < buffer.length) {
      if (buffer[offset] !== 0xff) return null;
      const marker = buffer[offset + 1];
      // Standalone markers (no length field).
      if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd9)) {
        offset += 2;
        continue;
      }
      const length = buffer.readUInt16BE(offset + 2);
      if (length < 2 || offset + 2 + length > buffer.length) return null;
      if (marker === 0xc0 || marker === 0xc1 || marker === 0xc2) {
        const height = buffer.readUInt16BE(offset + 5);
        const width = buffer.readUInt16BE(offset + 7);
        if (!width || !height) return null;
        return { width, height, hasAlpha: false };
      }
      offset += 2 + length;
    }
    return null;
  }

  return null;
}

// Probe the playlist frame size with ffprobe from the first playlist
// item at broadcast start; falls back to the 1280×720 reference frame
// when the probe fails (no file, ffprobe missing, unparseable output).
// Cached per file (audit 1.37): the sync ffprobe call runs at most
// once per file per process, never on every start/resume.
const frameSizeCache = new Map();

function probeFrameSize(frameSourcePath) {
  const fallback = { width: 1280, height: 720 };
  if (!frameSourcePath || !fs.existsSync(frameSourcePath)) return fallback;

  const cached = frameSizeCache.get(frameSourcePath);
  if (cached) return cached;

  let result = fallback;
  try {
    const ffprobe = process.env.FFPROBE_PATH || 'ffprobe';
    const out = execFileSync(
      ffprobe,
      [
        '-v', 'error',
        '-select_streams', 'v:0',
        '-show_entries', 'stream=width,height',
        '-of', 'csv=p=0',
        frameSourcePath
      ],
      { encoding: 'utf8', timeout: 15000 }
    ).trim();

    const [width, height] = out.split(',').map(Number);
    if (Number.isInteger(width) && width > 0 &&
        Number.isInteger(height) && height > 0) {
      result = { width, height };
    }
  } catch {}

  frameSizeCache.set(frameSourcePath, result);
  return result;
}

function getGraphicsArgs(frameSourcePath) {
  ensureGraphicsFiles();

  const fontPath = process.env.GRAPHICS_FONT_PATH;

  if (!fontPath || !fs.existsSync(fontPath)) {
    throw new Error(
      'Graphics font not found. Set GRAPHICS_FONT_PATH to an installed Urdu-capable font.'
    );
  }

  const font = escapeFilterPath(fontPath);
  const ticker = escapeFilterPath(FILES.ticker);
  const breaking = escapeFilterPath(FILES.breaking);
  const reporter = escapeFilterPath(FILES.reporter);
  const location = escapeFilterPath(FILES.location);

  const settings = getReporterSettings();
  const photoExists = fs.existsSync(PHOTO_PATH);

  // The photo is shown only when the file is on disk AND reporter.json
  // says a photo is configured AND the block is not hidden. Otherwise
  // the graph is byte-identical to v1.0.0.
  let photoShown = false;
  if (settings.photo != null && !settings.hidden) {
    if (!photoExists) {
      throw new Error(
        'Reporter photo is configured but the photo file is missing. Re-upload the reporter photo.'
      );
    }
    try {
      fs.accessSync(PHOTO_PATH, fs.constants.R_OK);
    } catch {
      throw new Error(
        'Reporter photo file is not readable. Re-upload the reporter photo.'
      );
    }
    photoShown = true;
  }

  const filters = [];

  // Input normalisation (v1.0.2 contract §9): every clip is forced
  // onto the broadcast spec — 1280×720, 25 fps, yuv420p — inside the
  // single encode, no second pass. Per-clip input-side filters are
  // impossible with the concat demuxer (it yields ONE stream), so the
  // normalisation runs once on the concatenated stream: scale/pad
  // (letterbox, never stretch) + fps=25 + format=yuv420p, before any
  // graphics filter. Audio is normalised separately in server.js
  // (-af aresample=48000,aformat=channel_layouts=stereo) because an
  // audio branch inside the complex graph fails when the first clip
  // has no audio stream. This also fixes audit 1.36: the overlay
  // geometry below is now always computed against a true 1280×720
  // frame, whatever the source clips are.
  filters.push(
    "scale=1280:720:force_original_aspect_ratio=decrease," +
    "pad=1280:720:(ow-iw)/2:(oh-ih)/2,fps=25,format=yuv420p"
  );

  // Bottom ticker background and scrolling Urdu text.
  // NOTE (bug fix): in drawbox, w/h are the BOX's own dimensions, not
  // the frame — `w=w` fails to evaluate and `y=h-72` lands at the top.
  // The input dimensions are iw/ih (verified by pixel test).
  filters.push(
    "drawbox=x=0:y=ih-72:w=iw:h=72:color=0x071A33@0.92:t=fill"
  );

  filters.push(
    `drawtext=fontfile='${font}':textfile='${ticker}':reload=1:` +
    "fontcolor=white:fontsize=29:" +
    "x=w-mod(t*130\\,w+text_w):y=h-56:" +
    "text_shaping=1"
  );

  // Breaking news: the banner appears when the text file has content.
  filters.push(
    `drawtext=fontfile='${font}':textfile='${breaking}':reload=1:` +
    "fontcolor=white:fontsize=28:" +
    "x=24:y=18:box=1:boxcolor=0xB00020@0.92:" +
    "boxborderw=14:text_shaping=1"
  );

  // Reporter geometry (§1.6 rule 3): pixel values computed at start
  // from the stored fractions × the probed frame size. Reference
  // geometry at 1280×720: photo 232×251 at (18, 90); plate same width
  // as the photo, flush below it, height 42.
  let reporterGeometry = null;
  if (photoShown) {
    // Geometry is computed against the NORMALISED frame (1280×720,
    // see the normalisation filter above), not the probed source
    // size: after normalisation every clip is 1280×720, so a probe
    // of the first clip (e.g. 640×360) would misplace the overlay
    // on the normalised stream (audit 1.36). probeFrameSize is kept
    // exported for callers that need the source size.
    const frameW = 1280;
    const frameH = 720;
    const scale = settings.scale;
    const photoW = Math.round(frameW * (232 / 1280) * scale);
    const photoH = Math.round(frameH * (251 / 720) * scale);
    const photoX = Math.round(frameW * settings.position.x);
    const photoY = Math.round(frameH * settings.position.y);
    // Plate height is a fraction of the FRAME HEIGHT (audit 1.35):
    // 42/720 of frameH, so the plate is 42 px at 720p and 63 px at
    // 1080p. The old formula used frameW with a compensating factor
    // (28/720*0.85), which accidentally gave 42 px at 16:9 but 48 px
    // on a 1440×1080 source (where 63 px is correct) and was wildly
    // off for vertical sources.
    const plateH = Math.round(frameH * (42 / 720) * scale);
    const plateX = photoX;
    const plateY = photoY + photoH;
    reporterGeometry = {
      photoW, photoH, photoX, photoY,
      plateX, plateY, plateH,
      plateFontSize: Math.round(plateH * 0.52)
    };

    // Name plate under the photo (only when a name is set and the
    // plate is enabled) and the location line below it.
    if (settings.showName && settings.name) {
      filters.push(
        `drawtext=fontfile='${font}':textfile='${reporter}':reload=1:` +
        `fontcolor=white:fontsize=${reporterGeometry.plateFontSize}:` +
        `x=${plateX}:y=${plateY}:box=1:boxcolor=0x0A0A14@0.95:` +
        "boxborderw=10:text_shaping=1"
      );
    }
    if (settings.location) {
      filters.push(
        `drawtext=fontfile='${font}':textfile='${location}':reload=1:` +
        `fontcolor=0xFFD166:fontsize=21:` +
        `x=${plateX}:y=${plateY + plateH + 6}:box=1:boxcolor=0x0A0A14@0.95:` +
        "boxborderw=10:text_shaping=1"
      );
    }
  } else {
    // Legacy bottom reporter/location lower-thirds (v1.0.0 behaviour).
    // Disabled while the photo is shown — otherwise the name appears
    // twice (once under the photo, once at the bottom).
    filters.push(
      `drawtext=fontfile='${font}':textfile='${reporter}':reload=1:` +
      "fontcolor=white:fontsize=25:" +
      "x=32:y=h-155:box=1:boxcolor=0x071A33@0.90:" +
      "boxborderw=10:text_shaping=1"
    );

    filters.push(
      `drawtext=fontfile='${font}':textfile='${location}':reload=1:` +
      "fontcolor=0xFFD166:fontsize=21:" +
      "x=32:y=h-108:box=1:boxcolor=0x071A33@0.90:" +
      "boxborderw=10:text_shaping=1"
    );
  }

  const logoExists = fs.existsSync(LOGO_PATH);
  let inputArgs = [];
  let filterGraph = '';
  const videoMap = '[vout]';

  if (logoExists && photoShown) {
    // Logo is input 1, reporter photo is input 2.
    inputArgs = ['-loop', '1', '-i', LOGO_PATH, '-loop', '1', '-i', PHOTO_PATH];
    filterGraph =
      `[0:v]${filters.join(',')}[base];` +
      `[1:v]scale=180:-1[logo];` +
      `[base][logo]overlay=W-w-25:25:format=auto[withlogo];` +
      `[2:v]scale=${reporterGeometry.photoW}:${reporterGeometry.photoH},format=rgba[reporter];` +
      `[withlogo][reporter]overlay=${reporterGeometry.photoX}:${reporterGeometry.photoY}:format=auto[vout]`;
  } else if (logoExists) {
    inputArgs = ['-loop', '1', '-i', LOGO_PATH];

    filterGraph =
      `[0:v]${filters.join(',')}[base];` +
      `[1:v]scale=180:-1[logo];` +
      `[base][logo]overlay=W-w-25:25:format=auto[vout]`;
  } else if (photoShown) {
    inputArgs = ['-loop', '1', '-i', PHOTO_PATH];

    filterGraph =
      `[0:v]${filters.join(',')}[base];` +
      `[1:v]scale=${reporterGeometry.photoW}:${reporterGeometry.photoH},format=rgba[reporter];` +
      `[base][reporter]overlay=${reporterGeometry.photoX}:${reporterGeometry.photoY}:format=auto[vout]`;
  } else {
    filterGraph = `[0:v]${filters.join(',')}[vout]`;
  }

  return {
    inputArgs,
    filterGraph,
    videoMap
  };
}

module.exports = {
  ensureGraphicsFiles,
  updateGraphics,
  getGraphicsStatus,
  getGraphicsArgs,
  getReporterSettings,
  validateReporterObject,
  setReporterPhoto,
  clearReporterPhoto,
  probeImage,
  probeFrameSize,
  REPORTER_DEFAULTS,
  PHOTO_PATH,
  PHOTO_FILE_NAME
};
