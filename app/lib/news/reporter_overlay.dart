/// Reporter (numainda) block (v1.0.1) — ported from Jaani
/// `lib/news/widgets/reporter_overlay.dart` (contract §8.1).
///
///  * [ReporterOverlay] — the widget the preview draws (photo
///    cover-fitted into its rounded rect, ribbon fully below the
///    photo — Jaani Bug 8: the ribbon never straddles the photo's
///    bottom edge).
///  * [renderReporterOverlayPng] — the dart:ui twin that composites
///    the reporter block onto a full-frame transparent PNG. It takes
///    explicit [Rect]s + a frame [Size] instead of a
///    `ParityGeometry`: `parity_template.dart` is NEVER ported.
///  * The BG helpers ([reporterRemoveBackground] /
///    [reporterReplaceBackground]) — BiRefNet matting via
///    [OnnxImageService] plus `image`-package compositing.
///  * [reporterChromaKeyed] — the manual chroma-key path: keys TWO
///    colours (the picked key colour + the top-row median) so the
///    top band keys out with the rest, then the streak safety net.
///
/// The `ModelPackService` import is replaced by the minimal
/// [ReporterModelPack] (BiRefNet pack only). The matte + composite
/// runs in ONE background isolate via `compute` with a 5-minute
/// timeout (Jaani v1.17.0 rule — never on the UI isolate).
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../services/logo_key_service.dart';
import '../services/onnx_image_service.dart';
import '../services/reporter_model_pack.dart';

/// Gold of the template furniture (#F5C542) — the photo border
/// and the plate's edge.
const int kReporterGold = 0xFFF5C542;

/// The Reporter block widget. [photoRect] / [plateRect] are
/// relative to this widget's own top-left (the block union's
/// origin); the widget fills the union.
class ReporterOverlay extends StatelessWidget {
  const ReporterOverlay({
    super.key,
    required this.photoRect,
    required this.plateRect,
    required this.photoPath,
    required this.name,
    this.fontFamily,
  });

  final Rect photoRect;
  final Rect plateRect;
  final String photoPath;
  final String name;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    // CRASH FIX (Jaani 2026-11-29): the photo is shown in a small
    // rect — decode only that many pixels. The stored photo is
    // capped at 2048 px at pick time; this caps the decode at the
    // rect actually shown (device pixels).
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Stack(
      children: [
        // Bug 8: a name WITHOUT a photo still renders its ribbon —
        // no photo box is drawn when there is no photo.
        if (photoPath.isNotEmpty)
          Positioned.fromRect(
            rect: photoRect,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(
                    color: const Color(kReporterGold),
                    width: 1.5,
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(7),
                  child: Image.file(
                    File(photoPath),
                    fit: BoxFit.cover,
                    cacheWidth: (photoRect.width * dpr).ceil(),
                    cacheHeight: (photoRect.height * dpr).ceil(),
                    errorBuilder: (context, error, stackTrace) =>
                        const ColoredBox(color: Color(0xFF20202C)),
                  ),
                ),
              ),
            ),
          ),
        if (name.trim().isNotEmpty)
          Positioned.fromRect(
            rect: plateRect,
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xF20A0A14),
                borderRadius: BorderRadius.circular(2),
                border: Border.all(
                  color: const Color(kReporterGold),
                  width: 1,
                ),
              ),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  name.trim(),
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: plateRect.height * 0.52,
                    fontWeight: FontWeight.bold,
                    fontFamily: fontFamily,
                  ),
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// The export twin of [ReporterOverlay]: draws the reporter
/// composition onto a full-frame transparent PNG at the given
/// rects. Returns null when the photo cannot be decoded — the
/// caller notes the skip and continues without the block (never a
/// failed operation over a decorative element).
Future<File?> renderReporterOverlayPng({
  required Directory dir,
  required Rect photoRect,
  required Rect plateRect,
  required Size frameSize,
  required String photoPath,
  required String name,
  String? fontFamily,
}) async {
  try {
    // Bug 8: a name WITHOUT a photo still renders its ribbon —
    // the photo is decoded only when there is one.
    ui.Image? photo;
    if (photoPath.isNotEmpty) {
      final bytes = await File(photoPath).readAsBytes();
      // Decode only what the frame can show — the reporter rect
      // is a small fraction of the frame, so the codec target is
      // 2x its larger side.
      final cap = (photoRect.width > photoRect.height
              ? photoRect.width
              : photoRect.height)
          .ceil() *
          2;
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: cap,
        targetHeight: cap,
      );
      final frame = await codec.getNextFrame();
      photo = frame.image;
    }

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    // Scale factor relative to the 1280-wide reference frame
    // (Jaani ParityGeometry.s equivalent, without the import).
    final s = frameSize.width / 1280;
    final radius = ui.Radius.circular(8 * s);

    if (photo != null) {
      // Photo: cover-fit (centre crop) into its rounded rect, gold
      // border over the edge.
      final srcAspect = photo.width / photo.height;
      final dstAspect = photoRect.width / photoRect.height;
      final ui.Rect srcRect;
      if (srcAspect > dstAspect) {
        final sw = photo.height * dstAspect;
        srcRect = ui.Rect.fromLTWH(
          (photo.width - sw) / 2,
          0,
          sw,
          photo.height.toDouble(),
        );
      } else {
        final sh = photo.width / dstAspect;
        srcRect = ui.Rect.fromLTWH(
          0,
          (photo.height - sh) / 2,
          photo.width.toDouble(),
          sh,
        );
      }
      canvas.save();
      canvas.clipRRect(ui.RRect.fromRectAndRadius(photoRect, radius));
      canvas.drawImageRect(photo, srcRect, photoRect, ui.Paint());
      canvas.restore();
      canvas.drawRRect(
        ui.RRect.fromRectAndRadius(photoRect, radius),
        ui.Paint()
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 1.5 * s
          ..color = const ui.Color(kReporterGold),
      );
      photo.dispose();
    }

    // Name ribbon: dark band with a gold edge, the name centred
    // and shrunk until it fits (never truncated).
    final label = name.trim();
    if (label.isNotEmpty) {
      final plateRRect = ui.RRect.fromRectAndRadius(
        plateRect,
        ui.Radius.circular(2 * s),
      );
      canvas.drawRRect(
        plateRRect,
        ui.Paint()..color = const ui.Color(0xF20A0A14),
      );
      canvas.drawRRect(
        plateRRect,
        ui.Paint()
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 1 * s
          ..color = const ui.Color(kReporterGold),
      );
      final maxW = plateRect.width - 12 * s;
      var size = plateRect.height * 0.52;
      ui.Paragraph para;
      while (true) {
        final builder = ui.ParagraphBuilder(
          ui.ParagraphStyle(
            textAlign: ui.TextAlign.center,
            textDirection: RegExp(r'[\u0600-\u06FF]').hasMatch(label)
                ? ui.TextDirection.rtl
                : ui.TextDirection.ltr,
            maxLines: 1,
          ),
        );
        builder.pushStyle(
          ui.TextStyle(
            color: const ui.Color(0xFFFFFFFF),
            fontSize: size,
            fontWeight: ui.FontWeight.bold,
            fontFamily: fontFamily,
          ),
        );
        builder.addText(label);
        para = builder.build();
        para.layout(ui.ParagraphConstraints(width: maxW));
        if (para.maxIntrinsicWidth <= maxW || size <= 8 * s) break;
        size -= 2 * s;
      }
      canvas.drawParagraph(
        para,
        ui.Offset(
          plateRect.left + (plateRect.width - para.maxIntrinsicWidth) / 2,
          plateRect.top + (plateRect.height - para.height) / 2,
        ),
      );
    }

    final picture = recorder.endRecording();
    final image = await picture.toImage(
      frameSize.width.round(),
      frameSize.height.round(),
    );
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    picture.dispose();
    image.dispose();
    if (png == null) return null;
    final file = File(p.join(dir.path, 'reporter_overlay.png'));
    await file.writeAsBytes(png.buffer.asUint8List());
    return file;
  } catch (_) {
    return null;
  }
}

/// Directory (app documents) holding the reporter's processed
/// photos (picked copies, cutouts, composites).
Future<Directory> reporterDir() async {
  final docs = await getApplicationDocumentsDirectory();
  final dir = Directory(p.join(docs.path, 'news_reporter'));
  if (!await dir.exists()) await dir.create(recursive: true);
  return dir;
}

/// Copies a picked photo into [reporterDir] (picker cache paths
/// can be cleaned by the OS; the project must own its file).
/// Returns the copy's path, or null on failure. The stored photo
/// is capped at [kReporterBgMaxLongEdge] AT PICK TIME — the
/// reporter is a small corner element of a 720/1080-wide frame,
/// so 2048 px is far beyond anything the frame can show, and no
/// path after this point ever sees a full-res reporter photo.
Future<String?> copyReporterPhoto(String sourcePath) async {
  try {
    final dir = await reporterDir();
    final ext = p.extension(sourcePath).toLowerCase();
    final bytes = await File(sourcePath).readAsBytes();
    final prepared = reporterPreparePhotoBytes(bytes, sourceExt: ext);
    final dest = p.join(
      dir.path,
      'reporter_${DateTime.now().millisecondsSinceEpoch}'
      '${ext == '.png' ? '.png' : '.jpg'}',
    );
    if (prepared != null) {
      await File(dest).writeAsBytes(prepared);
    } else {
      // Undecodable by the image package (rare format): keep the
      // old behaviour — a plain copy — instead of breaking the
      // pick. The BG job and preview still fail soft on it.
      await File(sourcePath).copy(dest);
    }
    return dest;
  } catch (_) {
    return null;
  }
}

/// Pure pick-time preparation: decodes [bytes] and returns the
/// photo capped at [kReporterBgMaxLongEdge], encoded for storage
/// (PNG when the source was a PNG, so any transparency survives;
/// JPG quality 92 otherwise). Photos already within the cap are
/// re-encoded unchanged in size. Returns null when the bytes do
/// not decode — the caller falls back to a plain copy.
Uint8List? reporterPreparePhotoBytes(
  Uint8List bytes, {
  String? sourceExt,
}) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final photo = reporterDownscaleForMatte(decoded);
    if (sourceExt == '.png') return img.encodePng(photo);
    return img.encodeJpg(photo, quality: 92);
  } catch (_) {
    return null;
  }
}

/// Runs the BiRefNet matte on the photo at [photoPath] and
/// returns the matted image (photo size), ensuring the
/// 'birefnet_fp16' pack first (download with progress via
/// [onProgress]). Throws a [ReporterBgException] carrying the
/// TRUE reason (the pack service's typed failure text — a hosting
/// problem is never reported as the user's internet).
class ReporterBgException implements Exception {
  ReporterBgException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Pure replace composite: the cutout over a solid [colorArgb]
/// canvas OR over [bg] cover-fitted into the photo's frame.
img.Image reporterReplaceComposite(
  img.Image cutout, {
  int? colorArgb,
  img.Image? bg,
}) {
  final img.Image canvas;
  if (bg != null) {
    final scale = (cutout.width / bg.width) > (cutout.height / bg.height)
        ? cutout.width / bg.width
        : cutout.height / bg.height;
    final resized = img.copyResize(
      bg,
      width: (bg.width * scale).ceil(),
      height: (bg.height * scale).ceil(),
      interpolation: img.Interpolation.linear,
    );
    canvas = img.copyCrop(
      resized,
      x: ((resized.width - cutout.width) / 2).floor(),
      y: ((resized.height - cutout.height) / 2).floor(),
      width: cutout.width,
      height: cutout.height,
    );
  } else {
    canvas = img.Image(width: cutout.width, height: cutout.height);
    img.fill(
      canvas,
      color: img.ColorRgba8(
        (colorArgb! >> 16) & 0xFF,
        (colorArgb >> 8) & 0xFF,
        colorArgb & 0xFF,
        0xFF,
      ),
    );
  }
  return img.compositeImage(canvas, cutout);
}

/// Max long edge (px) of the photo the reporter BG matte works on.
const int kReporterBgMaxLongEdge = 2048;

/// Downscales [photo] so its long edge is at most
/// [kReporterBgMaxLongEdge], returning the photo unchanged when it
/// already fits. Pure — unit-tested.
img.Image reporterDownscaleForMatte(img.Image photo) {
  final longEdge = photo.width > photo.height ? photo.width : photo.height;
  if (longEdge <= kReporterBgMaxLongEdge) return photo;
  final scale = kReporterBgMaxLongEdge / longEdge;
  return img.copyResize(
    photo,
    width: (photo.width * scale).round(),
    height: (photo.height * scale).round(),
    interpolation: img.Interpolation.linear,
  );
}

/// Decodes [bytes] and returns the photo capped at
/// [kReporterBgMaxLongEdge]. A separate function (not inlined in
/// the isolate job) so the full-res decode goes OUT OF SCOPE
/// before the matte runs. Returns null when the bytes do not
/// decode.
img.Image? _decodeCappedPhoto(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  return reporterDownscaleForMatte(decoded);
}

/// Manual chroma key over a decoded photo (pure, isolate-safe):
/// keys TWO colours — [keyArgb] plus the photo's own top-row
/// median colour (the top band is usually a slightly different
/// shade, and keying only the picked colour leaves it behind as
/// a streak) — then runs the top-edge safety net over the result.
/// Returns the keyed RGBA image. Only the cut-out subject keeps
/// non-zero alpha; no streak/line survives at the top.
img.Image reporterChromaKeyed(
  img.Image photo, {
  required int keyArgb,
  double tolerance = 0.30,
}) {
  final topMedian = LogoKeyService.topRowMedianArgb(photo);
  final rgba = photo.numChannels == 4
      ? photo
      : photo.convert(numChannels: 4);
  final keyed = LogoKeyService.keyOutColors(
    rgba.getBytes(),
    rgba.width,
    rgba.height,
    keyArgbList: [keyArgb, topMedian],
    tolerance: tolerance,
  );
  final out = img.Image.fromBytes(
    width: rgba.width,
    height: rgba.height,
    bytes: keyed.buffer,
    numChannels: 4,
    order: img.ChannelOrder.rgba,
  );
  return OnnxImageService.stripTopEdgeStreak(out);
}

/// The isolate job: [photoBytes, modelPath, mode, colorArgb,
/// bgBytesOrNull] → PNG bytes ('remove') or JPG bytes
/// ('replace'), null on any failure. Pure Dart + FFI only.
Uint8List? reporterBgIsolateJob(List<dynamic> args) {
  try {
    final photoBytes = args[0] as Uint8List;
    final model = File(args[1] as String);
    final mode = args[2] as String;
    final colorArgb = args[3] as int;
    final bgBytes = args.length > 4 ? args[4] as Uint8List? : null;
    // Capped at 2048 px here (defence in depth — photos picked
    // after the pick-time fix are already capped); the full-res
    // decode lives only inside [_decodeCappedPhoto] and is
    // released before the matte runs.
    final photo = _decodeCappedPhoto(photoBytes);
    if (photo == null) return null;
    final matted = OnnxImageService.alphaMatteWithModelSync(
      model,
      isBiref: true,
      input: photo,
    );
    if (matted == null) return null;
    // Safety net band check (v1.0.1 run-artifact fix): the matte
    // path already zeroes its border + strips a top streak, but
    // the finished cutout is checked once more before it is
    // written — only the cut-out photo must remain.
    final clean = OnnxImageService.stripTopEdgeStreak(matted);
    if (mode == 'remove') {
      return img.encodePng(clean);
    }
    img.Image? bg;
    if (bgBytes != null) {
      bg = _decodeCappedPhoto(bgBytes);
      if (bg == null) return null;
    }
    final out = reporterReplaceComposite(
      clean,
      colorArgb: colorArgb < 0 ? null : colorArgb,
      bg: bg,
    );
    return img.encodeJpg(out, quality: 92);
  } catch (_) {
    return null;
  }
}

/// Shared driver for the two public BG ops: ensure the pack
/// (progress flows to the caller — the first-use download is
/// VISIBLE now, never a silent stall), resolve the model file,
/// run the isolate job with a hard timeout, write the result.
/// Every failure is a [ReporterBgException] with the TRUE
/// reason; nothing here can block the UI thread.
///
/// v1.33.0 reporter fix (carried over): when the pack is already
/// downloaded, [onProgress] is NOT forwarded into ensurePack —
/// its ready fast path would paint "Downloading the AI model —
/// 100%…" for a download that never happened. [onDownloadComplete]
/// fires once the pack is ensured (and before the isolate job
/// starts) so the caller can switch the status line to the matte
/// phase instead of leaving the last download percent on screen.
Future<String> _reporterBgRun(
  String photoPath, {
  required String mode,
  int? colorArgb,
  String? bgImagePath,
  void Function(double progress)? onProgress,
  void Function()? onDownloadComplete,
}) async {
  final pack = ReporterModelPack.instance;
  final alreadyReady = await pack.isReady();
  final ready = await pack.ensurePack(
    onProgress: alreadyReady ? null : onProgress,
  );
  if (!ready) {
    throw ReporterBgException(
      ReporterModelPack.describeFailure(pack.lastFailure),
    );
  }
  onDownloadComplete?.call();
  final model = await pack.packFile();
  if (model == null) {
    throw ReporterBgException('The AI model file is missing.');
  }
  final bytes = await File(photoPath).readAsBytes();
  Uint8List? bgBytes;
  if (bgImagePath != null) {
    bgBytes = await File(bgImagePath).readAsBytes();
  }
  final Uint8List? out;
  try {
    out = await compute(
      reporterBgIsolateJob,
      <dynamic>[bytes, model.path, mode, colorArgb ?? -1, bgBytes],
    ).timeout(const Duration(minutes: 5));
  } on TimeoutException {
    throw ReporterBgException(
      'Background remove took too long and was stopped. '
      'Try a smaller photo.',
    );
  }
  if (out == null) {
    throw ReporterBgException(
      'No result from the AI model — the photo could not be processed.',
    );
  }
  final dir = await reporterDir();
  final stamp = DateTime.now().millisecondsSinceEpoch;
  final dest = mode == 'remove'
      ? p.join(dir.path, 'reporter_cutout_$stamp.png')
      : p.join(dir.path, 'reporter_bg_$stamp.jpg');
  await File(dest).writeAsBytes(out);
  return dest;
}

/// BG Remove: the photo with its background matted away, saved
/// as a transparent PNG in [reporterDir]. Returns the new path.
/// Runs off the UI thread — see [_reporterBgRun].
Future<String> reporterRemoveBackground(
  String photoPath, {
  void Function(double progress)? onProgress,
  void Function()? onDownloadComplete,
}) {
  return _reporterBgRun(
    photoPath,
    mode: 'remove',
    onProgress: onProgress,
    onDownloadComplete: onDownloadComplete,
  );
}

/// BG Replace: the matted subject composited over a solid
/// [colorArgb] OR over the image at [bgImagePath] (cover-fitted).
/// Saved as a JPG in [reporterDir]. Returns the new path.
Future<String> reporterReplaceBackground(
  String photoPath, {
  int? colorArgb,
  String? bgImagePath,
  void Function(double progress)? onProgress,
  void Function()? onDownloadComplete,
}) {
  if (colorArgb == null && bgImagePath == null) {
    throw ReporterBgException('Choose a background colour or photo.');
  }
  return _reporterBgRun(
    photoPath,
    mode: 'replace',
    colorArgb: colorArgb,
    bgImagePath: bgImagePath,
    onProgress: onProgress,
    onDownloadComplete: onDownloadComplete,
  );
}
