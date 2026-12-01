/// BiRefNet model-pack constants (v1.0.1, contract §7).
///
/// The pack is downloaded on demand, never bundled. Values mirror
/// Jaani's `AppConfig.modelPackUrls` / `ModelPackService` registry
/// entry for `birefnet_fp16` (pinned 2026-11-30).
library;

class ModelPacks {
  ModelPacks._();

  static const String birefnetPackId = 'birefnet_fp16';
  static const String birefnetFileName = 'model_fp16.onnx';

  static const String reporterBirefnetUrl =
      'https://huggingface.co/onnx-community/BiRefNet_lite-ONNX/'
      'resolve/main/onnx/model_fp16.onnx';

  /// Expected size in bytes (exact — a truncated file is rejected).
  static const int reporterBirefnetBytes = 114538221;

  /// Expected SHA-256 hex (a right-size-but-corrupt file aborts the
  /// app inside OrtSession.fromFile, so both size AND hash are
  /// verified before first use).
  static const String reporterBirefnetSha256 =
      'd39b897ceb16ae654c1731f3dba0cf9b368d9cae74b5a57459b455cc8bfec402';
}
