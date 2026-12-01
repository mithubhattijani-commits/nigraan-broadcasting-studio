// Reporter photo + settings tests (contract §10.2, reporter.test.js).
// Run: node test/reporter.test.js — exits non-zero on any failure.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { startEngine, makeFixtures, sleep, assert } = require('./harness');

const PHOTO_PATH = 'reporter_photo.png';

async function main() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'nce-reporter-'));
  const fx = makeFixtures(tmp);
  const eng = await startEngine();
  const { req, reqJson, graphicsDir } = eng;

  const photoOnDisk = () => path.join(graphicsDir, PHOTO_PATH);
  const readReporterJson = () => {
    try {
      return JSON.parse(
        fs.readFileSync(path.join(graphicsDir, 'reporter.json'), 'utf8')
      );
    } catch {
      return null;
    }
  };
  const readTxt = (name) =>
    fs.readFileSync(path.join(graphicsDir, name), 'utf8');

  async function uploadPhoto(filePath, extraFields) {
    const bytes = fs.readFileSync(filePath);
    const form = new FormData();
    const ext = path.extname(filePath).toLowerCase();
    const mime =
      ext === '.jpg' || ext === '.jpeg' ? 'image/jpeg' : 'image/png';
    form.append('photo', new Blob([bytes], { type: mime }), 'photo' + ext);
    if (extraFields) {
      for (const [k, v] of Object.entries(extraFields)) form.append(k, v);
    }
    const res = await fetch(`${eng.base}/api/graphics/reporter/photo`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${eng.token}` },
      body: form
    });
    let json = null;
    try { json = await res.json(); } catch {}
    return { status: res.status, json };
  }

  try {
    // --- GET defaults on a fresh server -------------------------------
    let res = await req('GET', '/api/graphics');
    assert.equal(res.status, 200);
    assert.equal(res.json.graphics.photoConfigured, false);
    assert.deepEqual(res.json.graphics.reporterSettings, {
      name: '',
      location: '',
      photo: null,
      bgRemoved: false,
      bgMode: 'none',
      replaceColor: null,
      keyColor: null,
      keyTolerance: 0.3,
      position: { x: 0.014, y: 0.125 },
      scale: 1,
      hidden: false,
      fontId: 'jameel_kasheeda',
      showName: true
    });
    console.log('PASS: GET /api/graphics returns reporter defaults, photoConfigured false');

    // --- Rejections ---------------------------------------------------
    const textBytes = Buffer.from('this is not an image at all');
    const formText = new FormData();
    formText.append('photo', new Blob([textBytes], { type: 'image/png' }), 'evil.png');
    res = await fetch(`${eng.base}/api/graphics/reporter/photo`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${eng.token}` },
      body: formText
    });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).message, 'Uploaded file is not a valid image');
    assert.equal(fs.existsSync(photoOnDisk()), false);
    console.log('PASS: text file renamed .png rejected 400, nothing stored');

    const formTxt = new FormData();
    formTxt.append('photo', new Blob([textBytes]), 'evil.txt');
    res = await fetch(`${eng.base}/api/graphics/reporter/photo`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${eng.token}` },
      body: formTxt
    });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).message, 'Unsupported photo extension');
    console.log('PASS: unsupported extension rejected 400');

    const big = Buffer.concat([
      fs.readFileSync(fx.pngRgba),
      Buffer.alloc(10 * 1024 * 1024 + 1)
    ]);
    const formBig = new FormData();
    formBig.append('photo', new Blob([big], { type: 'image/png' }), 'big.png');
    res = await fetch(`${eng.base}/api/graphics/reporter/photo`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${eng.token}` },
      body: formBig
    });
    assert.equal(res.status, 413);
    assert.equal(fs.existsSync(photoOnDisk()), false);
    console.log('PASS: >10 MB photo rejected 413 (oversize, audit 1.66)');

    // --- Accepts a small RGBA PNG ------------------------------------
    let up = await uploadPhoto(fx.pngRgba);
    assert.equal(up.status, 201, JSON.stringify(up.json));
    assert.equal(up.json.message, 'Reporter photo uploaded successfully');
    assert.equal(up.json.photo.fileName, 'reporter_photo.png');
    assert.equal(up.json.photo.width, 64);
    assert.equal(up.json.photo.height, 48);
    assert.equal(up.json.photo.hasAlpha, true);
    assert.equal(up.json.photo.size, fs.readFileSync(fx.pngRgba).length);
    assert.ok(up.json.photo.uploadedAt);
    assert.ok(fs.existsSync(photoOnDisk()));
    assert.deepEqual(
      fs.readFileSync(photoOnDisk()),
      fs.readFileSync(fx.pngRgba),
      'stored bytes must be the uploaded bytes, byte for byte'
    );
    res = await req('GET', '/api/graphics');
    assert.equal(res.json.graphics.photoConfigured, true);
    assert.equal(res.json.graphics.reporterSettings.photo.fileName, 'reporter_photo.png');
    console.log('PASS: RGBA PNG accepted, stored byte-for-byte, photoConfigured true');

    // --- Re-upload replaces (same path, new metadata, no orphan) -----
    const firstAt = up.json.photo.uploadedAt;
    up = await uploadPhoto(fx.pngRgb);
    assert.equal(up.status, 201);
    assert.equal(up.json.photo.hasAlpha, false);
    assert.equal(up.json.photo.width, 64);
    assert.ok(fs.existsSync(photoOnDisk()));
    assert.deepEqual(
      fs.readFileSync(photoOnDisk()),
      fs.readFileSync(fx.pngRgb)
    );
    assert.equal(
      fs.readdirSync(graphicsDir).filter((f) => f.startsWith('reporter_photo')).length,
      1,
      'exactly one reporter photo file must exist (no orphans)'
    );
    console.log('PASS: second upload replaces the file in place, no orphan');

    // --- JPEG upload: valid, opaque ----------------------------------
    up = await uploadPhoto(fx.jpg);
    assert.equal(up.status, 201);
    assert.equal(up.json.photo.hasAlpha, false);
    assert.equal(up.json.photo.width, 80);
    assert.equal(up.json.photo.height, 60);
    console.log('PASS: JPEG accepted, hasAlpha false');

    // --- Optional name field on upload -------------------------------
    up = await uploadPhoto(fx.pngRgba, { name: 'Rai Ghulam Jillani Bhatti' });
    assert.equal(up.status, 201);
    assert.equal(readReporterJson().name, 'Rai Ghulam Jillani Bhatti');
    assert.equal(readTxt('reporter.txt'), 'Rai Ghulam Jillani Bhatti');
    console.log('PASS: upload name field stored as reporter.name + reporter.txt');

    // --- PUT valid reporter object ------------------------------------
    const validReporter = {
      name: 'Rai Ghulam Jillani Bhatti',
      location: 'Lahore',
      bgRemoved: true,
      bgMode: 'remove',
      keyTolerance: 0.3,
      position: { x: 0.05, y: 0.2 },
      scale: 1.5,
      hidden: false,
      fontId: 'jameel_kasheeda',
      showName: true
    };
    res = await reqJson('PUT', '/api/graphics', { reporter: validReporter });
    assert.equal(res.status, 200, JSON.stringify(res.json));
    const stored = readReporterJson();
    assert.equal(stored.name, 'Rai Ghulam Jillani Bhatti');
    assert.equal(stored.location, 'Lahore');
    assert.equal(stored.bgMode, 'remove');
    assert.equal(stored.scale, 1.5);
    assert.deepEqual(stored.position, { x: 0.05, y: 0.2 });
    assert.equal(stored.photo.fileName, 'reporter_photo.png');
    assert.equal(readTxt('reporter.txt'), 'Rai Ghulam Jillani Bhatti');
    assert.equal(readTxt('location.txt'), 'Lahore');
    res = await req('GET', '/api/graphics');
    assert.equal(res.json.graphics.reporter, 'Rai Ghulam Jillani Bhatti');
    assert.equal(res.json.graphics.location, 'Lahore');
    assert.equal(res.json.graphics.reporterSettings.scale, 1.5);
    console.log('PASS: PUT reporter object stores reporter.json + syncs .txt files');

    // --- PUT invalid reporter: 400 and NOTHING written ---------------
    const beforeJson = fs.readFileSync(
      path.join(graphicsDir, 'reporter.json'), 'utf8'
    );
    const beforeReporterTxt = readTxt('reporter.txt');
    const beforeLocationTxt = readTxt('location.txt');
    for (const bad of [
      { reporter: { scale: 9 } },
      { reporter: { bgMode: 'sparkle' } },
      { reporter: { position: { x: 0.5 } } },
      { reporter: { position: { x: 2, y: 0.5 } } },
      { reporter: { keyTolerance: 0.01 } },
      { reporter: { photo: { fileName: 'other.png', width: 1, height: 1, size: 1, hasAlpha: false, uploadedAt: '2026-12-01T00:00:00.000Z' } } },
      { reporter: { name: 42 } }
    ]) {
      res = await reqJson('PUT', '/api/graphics', bad);
      assert.equal(res.status, 400, JSON.stringify(bad));
      assert.ok(res.json.error, JSON.stringify(res.json));
    }
    assert.equal(
      fs.readFileSync(path.join(graphicsDir, 'reporter.json'), 'utf8'),
      beforeJson,
      'invalid PUT must not touch reporter.json'
    );
    assert.equal(readTxt('reporter.txt'), beforeReporterTxt);
    assert.equal(readTxt('location.txt'), beforeLocationTxt);
    console.log('PASS: invalid reporter object → 400, nothing written (7 cases)');

    // --- Legacy-only PUT never touches reporter.json ------------------
    res = await reqJson('PUT', '/api/graphics', { ticker: 'Test ticker 123' });
    assert.equal(res.status, 200);
    assert.equal(
      fs.readFileSync(path.join(graphicsDir, 'reporter.json'), 'utf8'),
      beforeJson,
      'ticker-only PUT must not touch reporter.json'
    );
    assert.equal(readTxt('ticker.txt'), 'Test ticker 123');
    console.log('PASS: legacy-only PUT leaves reporter.json untouched');

    // --- Legacy reporter/location strings stay in sync ---------------
    res = await reqJson('PUT', '/api/graphics', {
      reporter: 'Legacy Name',
      location: 'Karachi'
    });
    assert.equal(res.status, 200);
    assert.equal(readReporterJson().name, 'Legacy Name');
    assert.equal(readReporterJson().location, 'Karachi');
    assert.equal(readReporterJson().scale, 1.5, 'other settings preserved');
    assert.equal(readTxt('reporter.txt'), 'Legacy Name');
    console.log('PASS: legacy reporter/location strings sync into reporter.json');

    // --- photo: null clears metadata but NOT the file ----------------
    res = await reqJson('PUT', '/api/graphics', { reporter: { photo: null } });
    assert.equal(res.status, 200);
    assert.equal(readReporterJson().photo, null);
    assert.ok(fs.existsSync(photoOnDisk()), 'photo: null must not delete the file');
    res = await req('GET', '/api/graphics');
    assert.equal(res.json.graphics.photoConfigured, false);
    console.log('PASS: photo: null clears metadata only, file stays, photoConfigured false');

    // --- DELETE photo is idempotent -----------------------------------
    res = await req('DELETE', '/api/graphics/reporter/photo');
    assert.equal(res.status, 200);
    assert.equal(res.json.message, 'Reporter photo removed.');
    assert.equal(fs.existsSync(photoOnDisk()), false);
    assert.equal(readReporterJson().photo, null);
    res = await req('DELETE', '/api/graphics/reporter/photo');
    assert.equal(res.status, 200);
    assert.equal(res.json.message, 'Reporter photo removed.');
    console.log('PASS: DELETE photo idempotent (200 with no photo present)');

    // --- getGraphicsArgs() graph checks (in-process) ------------------
    // Require the COPIED engine module so its data dir is the temp one.
    // (The font path must be set in THIS process too, not just the
    // spawned server's env.)
    process.env.GRAPHICS_FONT_PATH =
      '/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf';
    const ge = require(path.join(eng.dir, 'graphics_engine.js'));

    // No photo: legacy lower-thirds, no reporter input. The graph now
    // starts with the v1.0.2 normalisation filter (1280×720/25fps).
    let args = ge.getGraphicsArgs();
    assert.ok(!args.filterGraph.includes('format=rgba'));
    assert.ok(!args.filterGraph.includes('[reporter]'));
    assert.ok(args.filterGraph.includes('y=h-155'));
    assert.ok(args.filterGraph.includes('y=h-108'));
    assert.ok(args.filterGraph.includes('scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720'), args.filterGraph);
    assert.deepEqual(args.inputArgs, ['-loop', '1', '-i', path.join(eng.dir, 'assets', 'nigraan_logo.png')]);
    console.log('PASS: getGraphicsArgs with no photo has legacy lower-thirds + normalisation filter');

    // With photo: rgba overlay at 1280×720 reference geometry, legacy
    // lower-thirds gone, plate present. (Logo exists, so the photo is
    // input 2.)
    up = await uploadPhoto(fx.pngRgba);
    assert.equal(up.status, 201);
    await reqJson('PUT', '/api/graphics', {
      reporter: {
        name: 'Rai Ghulam Jillani Bhatti',
        location: 'Lahore',
        position: { x: 0.014, y: 0.125 },
        scale: 1.0,
        hidden: false,
        showName: true
      }
    });
    args = ge.getGraphicsArgs(fx.video1280);
    assert.ok(args.filterGraph.includes('[2:v]scale=232:251,format=rgba[reporter]'), args.filterGraph);
    assert.ok(args.filterGraph.includes('overlay=18:90:format=auto[vout]'), args.filterGraph);
    assert.ok(!args.filterGraph.includes('y=h-155'), 'legacy reporter lower-third must be absent');
    assert.ok(!args.filterGraph.includes('y=h-108'), 'legacy location lower-third must be absent');
    assert.ok(args.filterGraph.includes('fontsize=22'), 'plate fontsize 42*0.52=22');
    assert.ok(args.filterGraph.includes('boxcolor=0x0A0A14@0.95'));
    assert.ok(args.filterGraph.includes('fontcolor=0xFFD166:fontsize=21'), 'location line below plate');
    console.log('PASS: getGraphicsArgs with photo has rgba overlay 232×251 at 18:90, no legacy lower-thirds');

    // v1.0.2 §9: the stream is normalised to 1280×720 BEFORE the
    // graphics, so a 640×360 source gets the 1280×720 reference
    // geometry (the old probe-scaled geometry is gone — audit 1.36).
    args = ge.getGraphicsArgs(fx.video640);
    assert.ok(args.filterGraph.includes('scale=232:251,format=rgba'), args.filterGraph);
    assert.ok(args.filterGraph.includes('overlay=18:90:format=auto'), args.filterGraph);
    console.log('PASS: 640×360 source gets 1280×720 reference geometry (normalised stream)');

    // Probe failure falls back to the 1280×720 reference frame.
    args = ge.getGraphicsArgs('/nonexistent/video.mp4');
    assert.ok(args.filterGraph.includes('scale=232:251,format=rgba'));
    console.log('PASS: probe failure falls back to 1280×720 geometry');

    // hidden: true → no reporter input at all, legacy lower-thirds back.
    await reqJson('PUT', '/api/graphics', { reporter: { hidden: true } });
    args = ge.getGraphicsArgs();
    assert.ok(!args.filterGraph.includes('[reporter]'));
    assert.ok(args.filterGraph.includes('y=h-155'));
    console.log('PASS: hidden:true renders no reporter input');

    // showName: false → photo shown, no name plate.
    await reqJson('PUT', '/api/graphics', {
      reporter: { hidden: false, showName: false, name: 'Some Name' }
    });
    args = ge.getGraphicsArgs();
    assert.ok(args.filterGraph.includes('[reporter]'));
    assert.ok(!args.filterGraph.includes('fontsize=22'), 'plate must be absent when showName is false');
    console.log('PASS: showName:false shows photo without the name plate');

    // Missing photo file with photo metadata → start must fail 400.
    await reqJson('PUT', '/api/graphics', {
      reporter: { hidden: false, showName: true }
    });
    // Sanity: with the file present the graph builds fine.
    ge.getGraphicsArgs();
    fs.unlinkSync(photoOnDisk());
    assert.throws(() => ge.getGraphicsArgs(), /Reporter photo is configured but the photo file is missing/);
    console.log('PASS: configured photo with missing file throws (broadcast start fails 400)');

    // Broadcast start with the missing photo fails 400 over HTTP;
    // re-uploading fixes it.
    const media = await eng.uploadVideo(fx.video1280, 'News 1');
    await reqJson('PUT', '/api/playlist', { mediaIds: [media.id] });
    res = await reqJson('POST', '/api/broadcast/start', {});
    assert.equal(res.status, 400, JSON.stringify(res.json));
    assert.match(res.json.message, /Reporter photo/);
    up = await uploadPhoto(fx.pngRgba);
    assert.equal(up.status, 201);
    res = await reqJson('POST', '/api/broadcast/start', {});
    assert.equal(res.status, 200, JSON.stringify(res.json));
    const live = await eng.waitForStatus('live');
    assert.equal(live.status, 'live');
    res = await reqJson('POST', '/api/broadcast/stop', {});
    assert.equal(res.status, 200);
    await eng.waitForStatus('offline');
    console.log('PASS: broadcast start fails 400 with missing photo, succeeds after re-upload');

    console.log('reporter.test.js: ALL PASS');
  } finally {
    await eng.stop();
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
  }
}

main().catch((error) => {
  console.error('FAIL:', error);
  process.exit(1);
});
