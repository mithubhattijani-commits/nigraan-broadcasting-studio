/// Pure-Dart still-image colour keying (v1.0.1).
///
/// Ported from Jaani `lib/services/logo_key_service.dart`
/// (PARTIAL, per contract §8.1): only the pure-Dart still-image
/// keying — `sampleBorderColor`, `keyOutColor`, `keySoftBand` —
/// plus the still-image decode/sample helpers. Everything that
/// touches FFmpeg or video (chromakey filter-string builder,
/// frame extraction, `VideoExportService.probeVideoSize`) is NOT
/// ported, and `ffmpeg_service.dart` / `video_export_service.dart`
/// are NEVER ported.
///
/// v1.0.1 "run"-artifact fix (chroma path): a single key colour
/// leaves a streak when the background is not perfectly uniform —
/// the top edge of the photo is usually a slightly different shade
/// (lighting falloff). [keyOutColors] keys TWO colours: the picked
/// key colour AND the top-row median colour ([topRowMedianArgb])
/// as the second key, so the top band keys out with the rest.
/// The finished keyed PNG also passes through
/// [OnnxImageService.stripTopEdgeStreak] as a safety net (see
/// `reporter_service.dart`).
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// Result of a successful background detection.
class LogoKeyDetection {
  const LogoKeyDetection({
    required this.argb,
    required this.solidity,
    required this.frameFile,
  });

  /// Detected background colour (ARGB, alpha forced opaque).
  final int argb;

  /// Fraction of border samples within tolerance of the
  /// median colour (0..1). Detection requires ≥ [minSolidity].
  final double solidity;

  /// The file the colour was sampled from.
  final File frameFile;

  /// Minimum border solidity for a colour to count as a
  /// solid background.
  static const double minSolidity = 0.85;
}

/// Longest edge of a STILL image decoded by [LogoKeyService]
/// (Jaani v1.33.0 reporter fix): matches the reporter matte cap
/// (2048 px long edge).
const int kLogoKeyStillMaxLongEdge = 2048;

class LogoKeyService {
  /// Pure border sampling: given raw RGBA [bytes] of a
  /// [width]×[height] frame, returns the median border colour
  /// and the fraction of border samples within [tolerance]
  /// (per-channel) of it — or null when the frame is too small
  /// to judge. Border samples are taken along all four edges
  /// (2% inset) plus the corners, ~128 points.
  static ({int argb, double solidity})? sampleBorderColor(
    Uint8List bytes,
    int width,
    int height, {
    int tolerance = 28,
  }) {
    if (width < 8 || height < 8) return null;
    if (bytes.length < width * height * 4) return null;
    final samples = <int>[];
    final insetX = (width * 0.02).round().clamp(1, width ~/ 4);
    final insetY = (height * 0.02).round().clamp(1, height ~/ 4);
    const steps = 32;
    void addSample(int x, int y) {
      final i = (y * width + x) * 4;
      samples.add(
        0xFF000000 |
            (bytes[i] << 16) |
            (bytes[i + 1] << 8) |
            bytes[i + 2],
      );
    }

    for (var s = 0; s <= steps; s++) {
      final x = (s / steps * (width - 1)).round();
      final y = (s / steps * (height - 1)).round();
      addSample(x, insetY);
      addSample(x, height - 1 - insetY);
      addSample(insetX, y);
      addSample(width - 1 - insetX, y);
    }
    if (samples.isEmpty) return null;
    int channel(int argb, int shift) => (argb >> shift) & 0xFF;
    int medianOf(int shift) {
      final values = samples.map((c) => channel(c, shift)).toList()..sort();
      return values[values.length ~/ 2];
    }

    final median = 0xFF000000 |
        (medianOf(16) << 16) |
        (medianOf(8) << 8) |
        medianOf(0);
    var within = 0;
    for (final c in samples) {
      final dr = (channel(c, 16) - channel(median, 16)).abs();
      final dg = (channel(c, 8) - channel(median, 8)).abs();
      final db = (channel(c, 0) - channel(median, 0)).abs();
      if (dr <= tolerance && dg <= tolerance && db <= tolerance) {
        within++;
      }
    }
    return (argb: median, solidity: within / samples.length);
  }

  /// Soft-edge band width (in normalized colour distance)
  /// above the tolerance: pixels inside it keep partial alpha,
  /// so the keyed edge is not a hard stair-step.
  static const double keySoftBand = 0.10;

  /// Pure colour keying: returns a NEW RGBA byte list where
  /// pixels whose colour is within [tolerance] of [keyArgb]
  /// (Chebyshev distance — the largest per-channel difference,
  /// normalized to 0..1) become transparent; pixels in the soft
  /// band above the tolerance keep proportionally partial alpha;
  /// all other pixels are byte-identical. The input is never
  /// modified. Larger tolerance keys MORE pixels (monotonic).
  static Uint8List keyOutColor(
    Uint8List rgba,
    int width,
    int height, {
    required int keyArgb,
    required double tolerance,
  }) {
    final out = Uint8List.fromList(rgba);
    final kr = (keyArgb >> 16) & 0xFF;
    final kg = (keyArgb >> 8) & 0xFF;
    final kb = keyArgb & 0xFF;
    final tol = tolerance.clamp(0.0, 1.0).toDouble();
    final count = width * height;
    for (var i = 0; i < count; i++) {
      final o = i * 4;
      if (o + 3 >= out.length) break;
      final dr = (out[o] - kr).abs();
      final dg = (out[o + 1] - kg).abs();
      final db = (out[o + 2] - kb).abs();
      var d = dr;
      if (dg > d) d = dg;
      if (db > d) d = db;
      final dn = d / 255.0;
      if (dn <= tol) {
        out[o + 3] = 0;
      } else if (dn < tol + keySoftBand) {
        final f = (dn - tol) / keySoftBand;
        out[o + 3] = (out[o + 3] * f).round().clamp(0, 255).toInt();
      }
    }
    return out;
  }

  /// Two-colour keying (v1.0.1 run-artifact fix): keys each colour
  /// in [keyArgbList] in turn at the same [tolerance]. The reporter
  /// chroma path passes the picked key colour plus the top-row
  /// median colour, so a slightly-off top band keys out with the
  /// rest instead of surviving as a streak. Colours within 8
  /// per-channel of an earlier colour are skipped (same key).
  static Uint8List keyOutColors(
    Uint8List rgba,
    int width,
    int height, {
    required List<int> keyArgbList,
    required double tolerance,
  }) {
    var out = rgba;
    final seen = <int>[];
    for (final key in keyArgbList) {
      final kr = (key >> 16) & 0xFF;
      final kg = (key >> 8) & 0xFF;
      final kb = key & 0xFF;
      var duplicate = false;
      for (final s in seen) {
        final dr = (((s >> 16) & 0xFF) - kr).abs();
        final dg = (((s >> 8) & 0xFF) - kg).abs();
        final db = ((s & 0xFF) - kb).abs();
        if (dr <= 8 && dg <= 8 && db <= 8) {
          duplicate = true;
          break;
        }
      }
      if (duplicate) continue;
      seen.add(key);
      out = keyOutColor(
        out,
        width,
        height,
        keyArgb: key,
        tolerance: tolerance,
      );
    }
    return out;
  }

  /// Median colour of the top row(s) of [image] (ARGB, opaque) —
  /// the second key colour for [keyOutColors]. A uniform top band
  /// returns its colour; a mixed top row returns the median, which
  /// is the background shade, not a subject pixel.
  static int topRowMedianArgb(img.Image image, {int rows = 2}) {
    final rs = <int>[];
    final gs = <int>[];
    final bs = <int>[];
    final checkRows = rows.clamp(1, 4);
    for (int y = 0; y < checkRows && y < image.height; y++) {
      for (int x = 0; x < image.width; x++) {
        final px = image.getPixel(x, y);
        rs.add(px.r.toInt());
        gs.add(px.g.toInt());
        bs.add(px.b.toInt());
      }
    }
    if (rs.isEmpty) return 0xFF000000;
    int median(List<int> values) {
      final sorted = List<int>.of(values)..sort();
      return sorted[sorted.length ~/ 2];
    }

    return 0xFF000000 |
        (median(rs) << 16) |
        (median(gs) << 8) |
        median(bs);
  }

  /// Image dimensions from the file header (PNG + JPEG) without
  /// decoding — so [decodeImageFile] can cap ONLY images that
  /// are actually larger than the cap. Null when the format is not
  /// recognised — the caller then decodes uncapped.
  static ({int width, int height})? _imageDimensions(Uint8List bytes) {
    // PNG: 8-byte signature, then the IHDR chunk — width/height
    // are big-endian uint32 at offsets 16/20.
    if (bytes.length >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      final w = (bytes[16] << 24) |
          (bytes[17] << 16) |
          (bytes[18] << 8) |
          bytes[19];
      final h = (bytes[20] << 24) |
          (bytes[21] << 16) |
          (bytes[22] << 8) |
          bytes[23];
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }
    // JPEG: SOI marker, then segments; a SOF0/SOF2 segment holds
    // height/width as big-endian uint16 at +5/+7.
    if (bytes.length >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
      var i = 2;
      while (i + 9 < bytes.length) {
        if (bytes[i] != 0xFF) return null;
        final marker = bytes[i + 1];
        if (marker == 0xD9 || marker == 0xDA) return null;
        final len = (bytes[i + 2] << 8) | bytes[i + 3];
        if (len < 2 || i + len >= bytes.length) return null;
        if (marker == 0xC0 || marker == 0xC2) {
          final h = (bytes[i + 5] << 8) | bytes[i + 6];
          final w = (bytes[i + 7] << 8) | bytes[i + 8];
          if (w > 0 && h > 0) return (width: w, height: h);
          return null;
        }
        i += 2 + len;
      }
    }
    return null;
  }

  /// Decodes an image file to raw RGBA bytes (null on any
  /// failure — callers fail soft). The decode is capped at
  /// [kLogoKeyStillMaxLongEdge] — but ONLY for images larger
  /// than the cap (the codec upscales small images to the
  /// target box, so a small image must decode at native size).
  static Future<({Uint8List rgba, int width, int height})?> decodeImageFile(
    File image,
  ) async {
    try {
      final bytes = await image.readAsBytes();
      final dims = _imageDimensions(bytes);
      final codec = dims != null &&
              (dims.width > kLogoKeyStillMaxLongEdge ||
                  dims.height > kLogoKeyStillMaxLongEdge)
          ? await ui.instantiateImageCodec(
              bytes,
              targetWidth: kLogoKeyStillMaxLongEdge,
              targetHeight: kLogoKeyStillMaxLongEdge,
            )
          : await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final img = frame.image;
      try {
        final data = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (data == null) return null;
        return (
          rgba: data.buffer.asUint8List(),
          width: img.width,
          height: img.height,
        );
      } finally {
        img.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  /// The still-image twin of the video detection: samples the
  /// image's own border; a detection is returned only when the
  /// border is a solid colour (≥ [LogoKeyDetection.minSolidity]).
  static Future<LogoKeyDetection?> detectImageBackground(File image) async {
    final decoded = await decodeImageFile(image);
    if (decoded == null) return null;
    final sampled = sampleBorderColor(
      decoded.rgba,
      decoded.width,
      decoded.height,
    );
    if (sampled == null) return null;
    if (sampled.solidity < LogoKeyDetection.minSolidity) return null;
    return LogoKeyDetection(
      argb: sampled.argb,
      solidity: sampled.solidity,
      frameFile: image,
    );
  }

  /// One pixel of an image as ARGB — the eyedropper's sampler.
  /// [fx]/[fy] are fractions of the image's width/height.
  static Future<int?> sampleImagePixel(
    File image,
    double fx,
    double fy,
  ) async {
    final decoded = await decodeImageFile(image);
    if (decoded == null) return null;
    final x = (fx.clamp(0.0, 1.0) * (decoded.width - 1)).round();
    final y = (fy.clamp(0.0, 1.0) * (decoded.height - 1)).round();
    final o = (y * decoded.width + x) * 4;
    if (o + 2 >= decoded.rgba.length) return null;
    return 0xFF000000 |
        (decoded.rgba[o] << 16) |
        (decoded.rgba[o + 1] << 8) |
        decoded.rgba[o + 2];
  }

  /// [compute] entry point for [keyOutColor]: the pixel loop runs
  /// on a background isolate, so keying a large photo no longer
  /// freezes the UI thread.
  static Uint8List _keyOutColorIsolate(
    (Uint8List rgba, int width, int height, int keyArgb, double tolerance) m,
  ) {
    return keyOutColor(
      m.$1,
      m.$2,
      m.$3,
      keyArgb: m.$4,
      tolerance: m.$5,
    );
  }

  /// Keys [source]'s [keyArgb] background out and writes the
  /// result as a PNG to [out]. The source file is never
  /// modified. Returns false on any failure (fail-soft).
  static Future<bool> keyImageFile({
    required File source,
    required int keyArgb,
    required double tolerance,
    required File out,
  }) async {
    try {
      final decoded = await decodeImageFile(source);
      if (decoded == null) return false;
      final keyed = await compute(
        _keyOutColorIsolate,
        (
          decoded.rgba,
          decoded.width,
          decoded.height,
          keyArgb,
          tolerance,
        ),
      );
      final png = await _rgbaToPng(keyed, decoded.width, decoded.height);
      if (png == null) return false;
      await out.writeAsBytes(png);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<Uint8List?> _rgbaToPng(Uint8List rgba, int w, int h) {
    final completer = Completer<Uint8List?>();
    ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888,
        (ui.Image img) async {
      try {
        final data = await img.toByteData(format: ui.ImageByteFormat.png);
        completer.complete(data?.buffer.asUint8List());
      } catch (_) {
        completer.complete(null);
      } finally {
        img.dispose();
      }
    });
    return completer.future;
  }

  /// FFmpeg hex form of a colour for the chromakey filter.
  static String keyHex(int argb) =>
      '0x${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  /// Display hex ('#RRGGBB') for the panel status line.
  static String displayHex(int argb) =>
      '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
}
