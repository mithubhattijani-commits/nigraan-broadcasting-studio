#!/usr/bin/env node
// Stub ffmpeg for the server tests. It behaves like a healthy
// encoder: it prints `frame=` progress lines to stderr (the server's
// honest-live gate counts them), then:
//   - loop runs (args contain -stream_loop): keeps printing frames
//     slowly until killed — the playlist child.
//   - finite runs (breaking): exits 0 after 150 frames — the
//     "breaking finished" signal that triggers the playlist resume.
// Every invocation is appended to $STUB_LOG as { pid, args } so tests
// can find (and kill) a specific child.
'use strict';

const fs = require('fs');

const args = process.argv.slice(2);
const logFile = process.env.STUB_LOG;
if (logFile) {
  try {
    fs.appendFileSync(
      logFile,
      JSON.stringify({ pid: process.pid, args }) + '\n'
    );
  } catch {}
}

const isLoop = args.includes('-stream_loop');
let frame = 0;

function printFrame() {
  frame += 1;
  process.stderr.write(
    `frame=${String(frame).padStart(5)} fps=25 q=28.0 size=    1234kB time=00:00:0${(frame % 10)} bitrate=1000.0kbits/s speed=1.0x\n`
  );
}

// Loop runs print fast (live gate needs 100 frames quickly). Finite
// (breaking) runs print slower — 150 frames over ~6s — so tests have
// time to observe the breaking child alive before it exits 0.
const cadenceMs = isLoop ? 10 : 40;

const timer = setInterval(() => {
  printFrame();
  if (!isLoop && frame >= 150) {
    clearInterval(timer);
    process.exit(0);
  }
}, cadenceMs);
