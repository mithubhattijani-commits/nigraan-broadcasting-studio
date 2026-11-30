const fs = require('fs');
const path = require('path');

const DATA_DIR = path.join(__dirname, 'data', 'graphics');
const LOGO_PATH = path.join(__dirname, 'assets', 'nigraan_logo.png');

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

function updateGraphics(data) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error('Invalid graphics data.');
  }

  const allowed = ['ticker', 'breaking', 'reporter', 'location'];

  for (const key of allowed) {
    if (Object.prototype.hasOwnProperty.call(data, key)) {
      const max = key === 'ticker' ? 500 : 120;
      const value = cleanText(data[key], max);
      fs.writeFileSync(FILES[key], value, 'utf8');
    }
  }

  return getGraphicsStatus();
}

function getGraphicsStatus() {
  const result = {};

  for (const [key, filePath] of Object.entries(FILES)) {
    result[key] = fs.readFileSync(filePath, 'utf8');
  }

  result.logoConfigured = fs.existsSync(LOGO_PATH);
  return result;
}

function escapeFilterPath(value) {
  return value
    .replace(/\\/g, '\\\\')
    .replace(/:/g, '\\:')
    .replace(/'/g, "\\'");
}

function getGraphicsArgs() {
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

  const filters = [];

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

  // Reporter name and location appear as separate lower-thirds.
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

  let inputArgs = [];
  let filterGraph = '';
  let videoMap = '[vout]';

  if (fs.existsSync(LOGO_PATH)) {
    inputArgs = ['-loop', '1', '-i', LOGO_PATH];

    filterGraph =
      `[0:v]${filters.join(',')}[base];` +
      `[1:v]scale=180:-1[logo];` +
      `[base][logo]overlay=W-w-25:25:format=auto[vout]`;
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
  getGraphicsArgs
};
