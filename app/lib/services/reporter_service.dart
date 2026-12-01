/// Reporter cloud service (v1.0.1, contract §1.7 / §2).
///
/// Owns the [ReporterSettings] model + the reporter cloud calls:
/// photo pick (2048 px cap) → BG remove/replace/chroma →
/// `uploadPhoto` (POST /api/graphics/reporter/photo) →
/// `saveReporterSettings` (PUT /api/graphics `reporter` object) →
/// `loadReporterSettings` (GET /api/graphics).
///
/// The upload reuses the exact `CloudMediaService.uploadVideo`
/// pattern (raw `http.MultipartRequest`, NOT `ApiClient` — which
/// has no multipart method and must not be modified for this).
/// The server never does background removal; it stores the bytes
/// it received, byte for byte.
library;

import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import '../config/app_config.dart';
import '../models/reporter_settings.dart';
import '../news/element_override.dart';
import '../news/reporter_overlay.dart';
import 'cloud_error.dart';
import 'logo_key_service.dart';
import 'multipart_upload.dart';

class ReporterService {
  ReporterService({
    required this.baseUrl,
    required this.getAuthHeaders,
  });

  final String baseUrl;
  final Future<Map<String, String>> Function() getAuthHeaders;

  // ------------------------------------------------------------------
  // Pick + prepare
  // ------------------------------------------------------------------

  /// Picks one image file (PNG/JPG) and copies it into
  /// [reporterDir], capped at 2048 px long edge at pick time.
  /// Returns the owned copy's path, or null when nothing was
  /// picked / the copy failed.
  Future<String?> pickPhoto() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: false,
    );
    final path = result?.files.single.path;
    if (path == null || path.isEmpty) return null;
    return copyReporterPhoto(path);
  }

  /// Runs the manual chroma key over the photo at [photoPath]
  /// (two-colour key + top-edge safety net — see
  /// [reporterChromaKeyed]) on a background isolate and writes
  /// the keyed transparent PNG into [reporterDir]. Returns the
  /// new path. The source file is never modified; the un-keyed
  /// source path is returned via [onSourceKept] so the UI can
  /// offer Remove key / undo (Jaani `reporterKeySourcePath`).
  Future<String?> chromaKeyPhoto(
    String photoPath, {
    required int keyArgb,
    double tolerance = 0.30,
  }) async {
    final bytes = await File(photoPath).readAsBytes();
    final keyed = await compute(
      _chromaKeyIsolateJob,
      <dynamic>[bytes, keyArgb, tolerance],
    );
    if (keyed == null) return null;
    final dir = await reporterDir();
    final dest =
        '${dir.path}/reporter_keyed_${DateTime.now().millisecondsSinceEpoch}.png';
    await File(dest).writeAsBytes(keyed);
    return dest;
  }

  static Uint8List? _chromaKeyIsolateJob(List<dynamic> args) {
    try {
      final bytes = args[0] as Uint8List;
      final keyArgb = args[1] as int;
      final tolerance = (args[2] as num).toDouble();
      final decoded = img.decodeImage(bytes);
      if (decoded == null) return null;
      final capped = reporterDownscaleForMatte(decoded);
      final keyed = reporterChromaKeyed(
        capped,
        keyArgb: keyArgb,
        tolerance: tolerance,
      );
      return img.encodePng(keyed);
    } catch (_) {
      return null;
    }
  }

  /// Auto-detects the photo's background colour (border median)
  /// for the Auto-key button. Returns null when the background
  /// is not a solid colour.
  Future<int?> detectBackgroundColor(String photoPath) async {
    final detection =
        await LogoKeyService.detectImageBackground(File(photoPath));
    return detection?.argb;
  }

  // ------------------------------------------------------------------
  // Cloud: upload / settings / delete
  // ------------------------------------------------------------------

  /// Uploads the photo at [file] to POST
  /// /api/graphics/reporter/photo (multipart field `photo`,
  /// optional `name` field). Returns the server's `photo`
  /// metadata. Throws with the server's `message`/`error` on
  /// non-2xx, and when the response has no `photo.fileName`.
  /// A timeout surfaces as-is — the caller maps it to the
  /// friendly message (contract §5), never retries silently.
  ///
  /// v1.0.2 (audit 1.4): the send uses the 10 min per-upload
  /// timeout with byte progress ([onProgress]) and a cancellable
  /// [upload] — the 30 s request timeout never applies here.
  Future<ReporterPhotoMeta> uploadPhoto(
    File file, {
    String? name,
    UploadProgressCallback? onProgress,
    MultipartUpload? upload,
  }) async {
    if (!AppConfig.isConfigured) {
      throw Exception('Cloud server URL is not configured.');
    }
    final uri = Uri.parse('$baseUrl/api/graphics/reporter/photo');
    final sender = upload ?? MultipartUpload();
    final response = await sender.send(
      uri: uri,
      headers: await getAuthHeaders(),
      fields: {
        if (name != null && name.isNotEmpty) 'name': name,
      },
      fileField: 'photo',
      file: file,
      onProgress: onProgress,
    );
    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw Exception('Server returned an invalid response.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded is Map
          ? decoded['message']?.toString() ??
              decoded['error']?.toString()
          : null;
      throw CloudHttpException(
        response.statusCode,
        message ?? 'Upload failed (${response.statusCode}).',
      );
    }
    final photo = decoded is Map ? decoded['photo'] : null;
    final fileName =
        photo is Map ? photo['fileName']?.toString() : null;
    if (fileName == null || fileName.isEmpty) {
      throw Exception(
        'Upload succeeded but the server returned no photo file name.',
      );
    }
    return ReporterPhotoMeta.fromJson(Map<String, dynamic>.from(photo as Map));
  }

  /// Loads the reporter settings (GET /api/graphics →
  /// `reporterSettings`, defaults when the server has none yet).
  /// Also returns whether a photo is configured (`photoConfigured`).
  Future<({ReporterSettings settings, bool photoConfigured})>
      loadReporterSettings() async {
    final headers = await getAuthHeaders();
    final response = await http.get(
      Uri.parse('$baseUrl/api/graphics'),
      headers: headers,
    );
    if (response.statusCode != 200) {
      throw Exception('Could not load reporter settings.');
    }
    final decoded = jsonDecode(response.body);
    final graphics = decoded['graphics'];
    if (graphics is! Map) {
      throw Exception('Could not load reporter settings.');
    }
    final settingsJson = graphics['reporterSettings'];
    return (
      settings: ReporterSettings.fromJson(
        settingsJson is Map
            ? Map<String, dynamic>.from(settingsJson)
            : null,
      ),
      photoConfigured: graphics['photoConfigured'] == true,
    );
  }

  /// Saves [settings] (PUT /api/graphics with the `reporter`
  /// object, field-for-field §2.2). Partial update on the server:
  /// the object is merged onto the stored one.
  Future<void> saveReporterSettings(ReporterSettings settings) async {
    final headers = await getAuthHeaders();
    final response = await http.put(
      Uri.parse('$baseUrl/api/graphics'),
      headers: {
        ...headers,
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'reporter': settings.toJson()}),
    );
    if (response.statusCode != 200) {
      throw Exception('Reporter settings could not be saved.');
    }
  }

  /// Deletes the stored reporter photo (DELETE
  /// /api/graphics/reporter/photo). Idempotent — `200` with no
  /// photo present is still success.
  Future<void> deleteReporterPhoto() async {
    final headers = await getAuthHeaders();
    final response = await http.delete(
      Uri.parse('$baseUrl/api/graphics/reporter/photo'),
      headers: headers,
    );
    if (response.statusCode != 200) {
      throw Exception('Reporter photo could not be removed.');
    }
  }

  /// Converts a Jaani-style [ElementOverride] (dx/dy offsets +
  /// scale + hidden) into contract position/scale/hidden on
  /// [settings] — the single place the §2.4 conversion lives.
  static ReporterSettings applyOverride(
    ReporterSettings settings,
    ElementOverride override,
  ) {
    final pos = ReporterSettings.fromJaaniOffset(override);
    return settings.copyWith(
      positionX: pos.x,
      positionY: pos.y,
      scale: override.scale,
      hidden: override.hidden,
    );
  }
}
