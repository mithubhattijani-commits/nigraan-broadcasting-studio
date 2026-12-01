// v1.0.1 tests — reporter overlay / keying pure functions
// (contract §10, reporter_overlay_test.dart).
//
// Pure Dart, no network, no model file. Covers the ported Jaani
// helpers plus the v1.0.1 "run"-artifact regression guards.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nigraan_broadcasting_studio/news/reporter_overlay.dart';
import 'package:nigraan_broadcasting_studio/services/logo_key_service.dart';
import 'package:nigraan_broadcasting_studio/services/onnx_image_service.dart';

img.Image _solid(int w, int h, int r, int g, int b, {int a = 255}) {
  final image = img.Image(width: w, height: h, numChannels: 4);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      image.setPixelRgba(x, y, r, g, b, a);
    }
  }
  return image;
}

void main() {
  group('reporterDownscaleForMatte', () {
    test('a 4000x3000 image downscales to long edge 2048', () {
      final out = reporterDownscaleForMatte(
        img.Image(width: 4000, height: 3000),
      );
      expect(out.width, 2048);
      expect(out.height, 1536);
    });

    test('a 1024x768 image is unchanged', () {
      final image = img.Image(width: 1024, height: 768);
      final out = reporterDownscaleForMatte(image);
      expect(out.width, 1024);
      expect(out.height, 768);
    });
  });

  group('reporterPreparePhotoBytes', () {
    test('PNG in -> PNG out (transparency preserved)', () {
      final image = _solid(8, 8, 10, 20, 30, a: 128);
      final bytes = img.encodePng(image);
      final out = reporterPreparePhotoBytes(
        Uint8List.fromList(bytes),
        sourceExt: '.png',
      );
      expect(out, isNotNull);
      // PNG signature.
      expect(out!.sublist(0, 4), [0x89, 0x50, 0x4E, 0x47]);
      final decoded = img.decodeImage(out);
      expect(decoded, isNotNull);
      expect(decoded!.getPixel(0, 0).a, 128);
    });

    test('JPG in -> JPG out', () {
      final image = _solid(8, 8, 200, 100, 50);
      final bytes = img.encodeJpg(image, quality: 92);
      final out = reporterPreparePhotoBytes(
        Uint8List.fromList(bytes),
        sourceExt: '.jpg',
      );
      expect(out, isNotNull);
      // JPEG SOI marker.
      expect(out!.sublist(0, 2), [0xFF, 0xD8]);
    });

    test('undecodable bytes return null', () {
      expect(
        reporterPreparePhotoBytes(
          Uint8List.fromList([1, 2, 3, 4]),
          sourceExt: '.png',
        ),
        isNull,
      );
    });
  });

  group('reporterReplaceComposite', () {
    test('cutout over solid colour keeps the subject and the colour',
        () {
      // 4x4 cutout: red subject at (1,1), transparent elsewhere.
      final cutout = img.Image(width: 4, height: 4, numChannels: 4);
      for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
          cutout.setPixelRgba(x, y, 0, 0, 0, 0);
        }
      }
      cutout.setPixelRgba(1, 1, 255, 0, 0, 255);
      final out = reporterReplaceComposite(
        cutout,
        colorArgb: 0xFF0000FF,
      );
      expect(out.getPixel(1, 1).r, 255);
      expect(out.getPixel(0, 0).b, 255);
      expect(out.getPixel(0, 0).a, 255);
    });
  });

  group('keyOutColor', () {
    Uint8List greenImage(int w, int h) {
      final bytes = Uint8List(w * h * 4);
      for (int i = 0; i < w * h; i++) {
        bytes[i * 4] = 0;
        bytes[i * 4 + 1] = 177;
        bytes[i * 4 + 2] = 64;
        bytes[i * 4 + 3] = 255;
      }
      return bytes;
    }

    test('a uniform-colour image keys to fully transparent at 0.30',
        () {
      final keyed = LogoKeyService.keyOutColor(
        greenImage(8, 8),
        8,
        8,
        keyArgb: 0xFF00B140,
        tolerance: 0.30,
      );
      for (int i = 0; i < 64; i++) {
        expect(keyed[i * 4 + 3], 0);
      }
    });

    test('a two-colour image keeps the non-key colour byte-identical',
        () {
      final bytes = Uint8List(2 * 1 * 4);
      // Pixel 0: green (keyed). Pixel 1: red (kept).
      bytes[0] = 0;
      bytes[1] = 177;
      bytes[2] = 64;
      bytes[3] = 255;
      bytes[4] = 255;
      bytes[5] = 0;
      bytes[6] = 0;
      bytes[7] = 200;
      final keyed = LogoKeyService.keyOutColor(
        bytes,
        2,
        1,
        keyArgb: 0xFF00B140,
        tolerance: 0.30,
      );
      expect(keyed[3], 0);
      expect(keyed.sublist(4, 8), [255, 0, 0, 200]);
    });

    test('larger tolerance keys more pixels (monotonic)', () {
      // Pixel colour distance ~0.20 from the key colour.
      Uint8List nearGreen() {
        final bytes = Uint8List(4);
        bytes[0] = 0;
        bytes[1] = 177 + 51; // 0.20 * 255 above the key green
        bytes[2] = 64;
        bytes[3] = 255;
        return bytes;
      }

      final small = LogoKeyService.keyOutColor(
        nearGreen(),
        1,
        1,
        keyArgb: 0xFF00B140,
        tolerance: 0.05,
      );
      final large = LogoKeyService.keyOutColor(
        nearGreen(),
        1,
        1,
        keyArgb: 0xFF00B140,
        tolerance: 0.30,
      );
      expect(small[3], 255);
      expect(large[3], 0);
    });
  });

  group('matte edge regression (the Jaani "run" bug)', () {
    test(
        'reporterDespillCutout over a uniform background has zero '
        'alpha in the top rows', () {
      // 32x32: white background, red subject in the centre.
      final input = _solid(32, 32, 255, 255, 255);
      for (int y = 12; y < 20; y++) {
        for (int x = 12; x < 20; x++) {
          input.setPixelRgba(x, y, 255, 0, 0, 255);
        }
      }
      // Synthetic matte: 0 (background) except the subject.
      final matte = img.Image(width: 32, height: 32, numChannels: 3);
      for (int y = 12; y < 20; y++) {
        for (int x = 12; x < 20; x++) {
          matte.setPixelRgb(x, y, 255, 255, 255);
        }
      }
      final cutout =
          OnnxImageService.reporterDespillCutout(input, matte);
      for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 32; x++) {
          expect(cutout.getPixel(x, y).a, 0);
        }
      }
      expect(cutout.getPixel(16, 16).a, 255);
      expect(cutout.getPixel(16, 16).r, 255);
    });

    test('zeroMatteBorder zeroes the outermost rows/columns only',
        () {
      final matte = Float32List(8 * 8);
      for (int i = 0; i < matte.length; i++) {
        matte[i] = 1.0;
      }
      OnnxImageService.zeroMatteBorder(matte, 8, 2);
      for (int y = 0; y < 8; y++) {
        for (int x = 0; x < 8; x++) {
          final edge = y < 2 || y >= 6 || x < 2 || x >= 6;
          expect(matte[y * 8 + x], edge ? 0.0 : 1.0);
        }
      }
    });

    test('stripTopEdgeStreak removes a full-width top band', () {
      final image = _solid(16, 16, 255, 0, 0, a: 0);
      for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 16; x++) {
          image.setPixelRgba(x, y, 255, 0, 0, 255);
        }
      }
      // A real subject pixel in the middle stays.
      image.setPixelRgba(8, 8, 255, 0, 0, 255);
      final out = OnnxImageService.stripTopEdgeStreak(image);
      for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 16; x++) {
          expect(out.getPixel(x, y).a, 0);
        }
      }
      expect(out.getPixel(8, 8).a, 255);
    });

    test(
        'stripTopEdgeStreak leaves a subject touching the top '
        'edge alone', () {
      final image = _solid(16, 16, 255, 0, 0, a: 0);
      // Only the centre column is opaque at the top — a subject,
      // not a streak.
      for (int y = 0; y < 4; y++) {
        image.setPixelRgba(8, y, 255, 0, 0, 255);
      }
      final out = OnnxImageService.stripTopEdgeStreak(image);
      expect(out.getPixel(8, 0).a, 255);
    });

    test(
        'reporterChromaKeyed keys the top-row median as a second '
        'colour', () {
      // Top band slightly off-green (lighting falloff), rest pure
      // green, red subject in the centre.
      final image = _solid(16, 16, 0, 177, 64);
      for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 16; x++) {
          image.setPixelRgba(x, y, 10, 190, 70, 255);
        }
      }
      for (int y = 6; y < 10; y++) {
        for (int x = 6; x < 10; x++) {
          image.setPixelRgba(x, y, 255, 0, 0, 255);
        }
      }
      final keyed = reporterChromaKeyed(
        image,
        keyArgb: 0xFF00B140,
        tolerance: 0.30,
      );
      // Top band gone (second key), subject kept.
      for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 16; x++) {
          expect(keyed.getPixel(x, y).a, 0);
        }
      }
      expect(keyed.getPixel(8, 8).a, 255);
    });
  });

  group('sampleBorderColor', () {
    test('uniform image -> solidity 1.0, median = the image colour',
        () {
      final bytes = Uint8List(16 * 16 * 4);
      for (int i = 0; i < 16 * 16; i++) {
        bytes[i * 4] = 10;
        bytes[i * 4 + 1] = 20;
        bytes[i * 4 + 2] = 30;
        bytes[i * 4 + 3] = 255;
      }
      final sampled = LogoKeyService.sampleBorderColor(bytes, 16, 16);
      expect(sampled, isNotNull);
      expect(sampled!.solidity, 1.0);
      expect(sampled.argb, 0xFF0A141E);
    });
  });
}
