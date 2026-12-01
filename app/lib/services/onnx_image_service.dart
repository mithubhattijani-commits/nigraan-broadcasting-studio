/// On-device ONNX image matting — BiRefNet core only (v1.0.1).
///
/// Ported from Jaani `lib/services/onnx_image_service.dart`
/// (PARTIAL, per contract §8.1): only `alphaMatteWithModelSync`,
/// `reporterDespillCutout`, `_toChwFloat`, `_runSingleInputSync`,
/// `_erode3x3` and the ImageNet constants. ESRGAN, MI-GAN, MODNet
/// entry points, depth bokeh and style transfer are NOT ported.
/// The `model_pack_service.dart` import is dropped — this file takes
/// the model [File] as a parameter and never downloads anything.
///
/// v1.0.1 "run"-artifact fix (the Jaani top-edge streak): the matte
/// is produced at fixed 1024×1024 and then upscaled bilinearly to
/// the photo size. Any non-zero matte value in the outermost rows
/// smears into a horizontal streak along the top edge of the cutout.
/// Two guards, both in this file:
///  * [zeroMatteBorder] — zeroes the outermost 2 rows/columns of the
///    1024×1024 matte BEFORE the bilinear upscale ([alphaMatteWithModelSync]
///    calls it right after the erode).
///  * [stripTopEdgeStreak] — safety net over the finished cutout: if
///    the top rows carry a near-full-width band of non-zero alpha
///    (a streak, not a subject — a subject never spans the whole
///    width at the very top), those rows are zeroed.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:onnxruntime/onnxruntime.dart';

class OnnxImageService {
  OnnxImageService._();

  static final OnnxImageService instance = OnnxImageService._();

  static const List<double> _imagenetMean = <double>[0.485, 0.456, 0.406];
  static const List<double> _imagenetStd = <double>[0.229, 0.224, 0.225];

  /// Rows/columns of the model-resolution matte forced to zero at
  /// every edge before the upscale (the run-artifact fix).
  static const int matteBorderRows = 2;

  static bool _envReady = false;

  static void _ensureEnv() {
    if (_envReady) return;
    OrtEnv.instance.init();
    _envReady = true;
  }

  /// Flattens an OrtValueTensor payload (typed list or nested lists,
  /// depending on element type) into a fresh Float32List.
  static Float32List _flattenToFloat32(Object? value) {
    if (value is Float32List) return Float32List.fromList(value);
    if (value is Float64List) return Float32List.fromList(value);
    if (value is Uint8List) {
      final Float32List out = Float32List(value.length);
      for (int i = 0; i < value.length; i++) {
        out[i] = value[i].toDouble();
      }
      return out;
    }
    if (value is Int32List) {
      final Float32List out = Float32List(value.length);
      for (int i = 0; i < value.length; i++) {
        out[i] = value[i].toDouble();
      }
      return out;
    }
    if (value is Int64List) {
      final Float32List out = Float32List(value.length);
      for (int i = 0; i < value.length; i++) {
        out[i] = value[i].toDouble();
      }
      return out;
    }
    if (value is List) {
      final List<double> buf = <double>[];
      void walk(Object? e) {
        if (e is List) {
          for (final Object? s in e) {
            walk(s);
          }
        } else if (e is num) {
          buf.add(e.toDouble());
        }
      }

      walk(value);
      return Float32List.fromList(buf);
    }
    return Float32List(0);
  }

  /// Image -> CHW float tensor data, applying [transform] to each
  /// 0..1 channel value (channel index 0=R, 1=G, 2=B).
  static Float32List _toChwFloat(
    img.Image image,
    double Function(double v01, int channel) transform,
  ) {
    final int w = image.width;
    final int h = image.height;
    final int plane = w * h;
    final Float32List out = Float32List(3 * plane);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        final img.Pixel px = image.getPixel(x, y);
        final int i = y * w + x;
        out[i] = transform(px.r / 255.0, 0);
        out[plane + i] = transform(px.g / 255.0, 1);
        out[2 * plane + i] = transform(px.b / 255.0, 2);
      }
    }
    return out;
  }

  static Float32List? _runSingleInputSync(
    File model,
    Float32List data,
    List<int> shape,
  ) {
    _ensureEnv();
    OrtSession? session;
    final OrtRunOptions runOptions = OrtRunOptions();
    List<OrtValue?>? outputs;
    OrtValueTensor? inputTensor;
    try {
      session = OrtSession.fromFile(model, OrtSessionOptions());
      if (session.inputNames.isEmpty) return null;
      inputTensor = OrtValueTensor.createTensorWithDataList(data, shape);
      outputs = session.run(runOptions, <String, OrtValue>{
        session.inputNames.first: inputTensor,
      });
      if (outputs.isEmpty) return null;
      final OrtValue? first = outputs.first;
      return first is OrtValueTensor ? _flattenToFloat32(first.value) : null;
    } catch (_) {
      return null;
    } finally {
      if (outputs != null) {
        for (final OrtValue? out in outputs) {
          out?.release();
        }
      }
      inputTensor?.release();
      runOptions.release();
      session?.release();
    }
  }

  /// Runs the BiRefNet fp16 matting model over [input] and returns
  /// an RGBA copy of the input whose alpha channel is the predicted
  /// matte, with the edge fix applied (1 px erode + blue-fringe
  /// despill) and the outermost [matteBorderRows] rows/columns of
  /// the 1024×1024 matte zeroed before the upscale (run-artifact
  /// fix). Returns null on any failure.
  ///
  /// Static + isolate-safe: only ever invoked from a background
  /// isolate (the FFI run blocks for seconds).
  static img.Image? alphaMatteWithModelSync(
    File model, {
    required bool isBiref,
    required img.Image input,
  }) {
    try {
      final int size = isBiref ? 1024 : 512;
      final img.Image work = img.copyResize(
        input,
        width: size,
        height: size,
        interpolation: img.Interpolation.linear,
      );
      final Float32List data = isBiref
          ? _toChwFloat(
              work,
              (double v, int c) => (v - _imagenetMean[c]) / _imagenetStd[c],
            )
          : _toChwFloat(work, (double v, int c) => (v - 0.5) / 0.5);
      final Float32List? raw =
          _runSingleInputSync(model, data, <int>[1, 3, size, size]);
      if (raw == null || raw.length < size * size) return null;
      // Matte at model resolution (BiRefNet logits need a sigmoid;
      // MODNet already outputs 0..1 alpha).
      final Float32List matte = Float32List(size * size);
      for (int i = 0; i < size * size; i++) {
        final double v = raw[i];
        matte[i] = isBiref ? 1.0 / (1.0 + math.exp(-v)) : v.clamp(0.0, 1.0);
      }
      final Float32List eroded = _erode3x3(matte, size, size);
      // Run-artifact fix: zero the outermost rows/columns of the
      // matte BEFORE the bilinear upscale — a non-zero edge value
      // smears into a horizontal streak at the top of the cutout.
      zeroMatteBorder(eroded, size, matteBorderRows);
      // Matte image at the input's own size for the composite.
      final img.Image matteSmall =
          img.Image(width: size, height: size, numChannels: 3);
      for (int y = 0; y < size; y++) {
        for (int x = 0; x < size; x++) {
          final int v = (eroded[y * size + x] * 255).round();
          matteSmall.setPixelRgb(x, y, v, v, v);
        }
      }
      final img.Image matteFull = img.copyResize(
        matteSmall,
        width: input.width,
        height: input.height,
        interpolation: img.Interpolation.linear,
      );
      final cutout = reporterDespillCutout(input, matteFull);
      // Safety net: a full-width alpha band at the very top is a
      // streak, never the subject — strip it.
      return stripTopEdgeStreak(cutout);
    } catch (_) {
      return null;
    }
  }

  /// Zeroes the outermost [rows] rows and columns of a square
  /// single-channel float matte, in place. Pure — unit-tested.
  static void zeroMatteBorder(Float32List matte, int size, int rows) {
    final r = rows.clamp(0, size ~/ 2);
    if (r == 0) return;
    for (int y = 0; y < size; y++) {
      for (int x = 0; x < size; x++) {
        if (y < r || y >= size - r || x < r || x >= size - r) {
          matte[y * size + x] = 0;
        }
      }
    }
  }

  /// Safety net over a finished cutout/keyed image: when the top
  /// [rows] rows are (nearly) all non-transparent across the full
  /// width, that is a streak/band artifact, not the subject — a
  /// real subject never fills the entire top edge. Those rows are
  /// zeroed; anything else is returned unchanged. Pure.
  static img.Image stripTopEdgeStreak(img.Image cutout, {int rows = 2}) {
    final w = cutout.width;
    final h = cutout.height;
    if (w < 8 || h < 4 || rows <= 0) return cutout;
    final checkRows = rows.clamp(1, 4);
    var streak = true;
    for (int y = 0; y < checkRows && streak; y++) {
      var opaque = 0;
      for (int x = 0; x < w; x++) {
        if (cutout.getPixel(x, y).a > 0) opaque++;
      }
      if (opaque < (w * 0.9).round()) streak = false;
    }
    if (!streak) return cutout;
    final out = cutout.clone();
    for (int y = 0; y < checkRows; y++) {
      for (int x = 0; x < w; x++) {
        out.setPixelRgba(x, y, out.getPixel(x, y).r.toInt(),
            out.getPixel(x, y).g.toInt(), out.getPixel(x, y).b.toInt(), 0);
      }
    }
    return out;
  }

  /// The matte composite as a pure function over raw bytes — alpha
  /// from the matte's R channel + the blue-fringe despill.
  static img.Image reporterDespillCutout(
    img.Image input,
    img.Image matteFull,
  ) {
    final img.Image src = input.format == img.Format.uint8
        ? input
        : input.convert(format: img.Format.uint8);
    final img.Image matte = matteFull.format == img.Format.uint8
        ? matteFull
        : matteFull.convert(format: img.Format.uint8);
    final int w = src.width;
    final int h = src.height;
    final int inCh = src.numChannels;
    final int mCh = matte.numChannels;
    final Uint8List inBytes = src.getBytes();
    final Uint8List mBytes = matte.getBytes();
    final Uint8List outBytes = Uint8List(w * h * 4);
    for (int i = 0; i < w * h; i++) {
      final int ii = i * inCh;
      final int r = inCh == 1 ? inBytes[i] : inBytes[ii];
      final int g = inCh == 1 ? inBytes[i] : inBytes[ii + 1];
      int b = inCh == 1 ? inBytes[i] : inBytes[ii + 2];
      final int a = mCh == 1 ? mBytes[i] : mBytes[i * mCh];
      // Despill: on semi-transparent edge pixels, pull a dominant
      // blue channel back toward max(r, g) in proportion to the
      // transparency (the bright-blue fringe fix).
      if (a < 255) {
        final int maxRg = r > g ? r : g;
        if (b > maxRg) {
          b = maxRg + ((b - maxRg) * (a / 255.0)).round();
        }
      }
      final int o = i * 4;
      outBytes[o] = r;
      outBytes[o + 1] = g;
      outBytes[o + 2] = b;
      outBytes[o + 3] = a;
    }
    return img.Image.fromBytes(
      width: w,
      height: h,
      bytes: outBytes.buffer,
      numChannels: 4,
      order: img.ChannelOrder.rgba,
    );
  }

  /// 1 px erosion (3x3 minimum) of a single-channel float map.
  static Float32List _erode3x3(Float32List src, int w, int h) {
    final Float32List out = Float32List(src.length);
    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        double m = src[y * w + x];
        for (int dy = -1; dy <= 1; dy++) {
          final int yy = (y + dy).clamp(0, h - 1);
          for (int dx = -1; dx <= 1; dx++) {
            final int xx = (x + dx).clamp(0, w - 1);
            final double v = src[yy * w + xx];
            if (v < m) m = v;
          }
        }
        out[y * w + x] = m;
      }
    }
    return out;
  }
}
