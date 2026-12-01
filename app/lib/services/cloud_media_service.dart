import 'dart:convert';
import 'dart:io';

import '../config/app_config.dart';
import 'api_client.dart';
import 'cloud_error.dart';
import 'cloud_settings.dart';
import 'multipart_upload.dart';

/// Thrown by [CloudMediaService.deleteMedia] when the server
/// answers 409 `in_playlist`: the media is in the active playlist
/// and must be removed from the playlist first (contract §6).
class MediaInPlaylistException implements Exception {
  const MediaInPlaylistException();

  static const String message =
      'This video is in the active playlist — remove it '
      'from the playlist first, then delete it.';

  @override
  String toString() => 'Exception: $message';
}

/// Cloud media + playlist calls (Phase 8 wiring).
///
/// Upload uses [MultipartUpload] (10 min per-upload timeout +
/// progress + cancel, v1.0.2 audit 1.4) — the 30 s request timeout
/// never applies to a multipart send. Playlist calls go through
/// ApiClient. The server never serves files by path, so media is
/// addressed only by its server-generated id (see API.md).
class CloudMediaService {
  CloudMediaService(this.api, this.settings);

  final ApiClient api;
  final CloudSettings settings;

  /// Uploads one local video file to POST /api/media/upload
  /// (multipart field `video`, optional `title`). Returns the
  /// server-generated media id.
  ///
  /// [onProgress] fires with (sentBytes, totalBytes) as the file
  /// streams out. Pass an [upload] to make the send cancellable —
  /// the caller keeps it and calls `upload.cancel()` from its
  /// Cancel button; a cancelled send throws.
  Future<String> uploadVideo(
    File file, {
    String? title,
    UploadProgressCallback? onProgress,
    MultipartUpload? upload,
  }) async {
    if (!AppConfig.isConfigured) {
      throw Exception('Cloud server URL is not configured.');
    }
    // v1.0.3: uploads go DIRECT to the server URL, never through
    // the conductor — a Cloudflare Worker cannot proxy a 100–300 MB
    // video body (Workers request-size limits). All other cloud
    // calls use the conductor when one is configured (ApiClient).
    final uri = Uri.parse('${AppConfig.apiBaseUrl}/api/media/upload');
    final sender = upload ?? MultipartUpload();
    final response = await sender.send(
      uri: uri,
      headers: await settings.authHeaders(),
      fields: {
        if (title != null && title.isNotEmpty) 'title': title,
      },
      fileField: 'video',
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
    final media = decoded is Map ? decoded['media'] : null;
    final id = media is Map ? media['id']?.toString() : null;
    if (id == null || id.isEmpty) {
      throw Exception(
        'Upload succeeded but the server returned no media id.',
      );
    }
    return id;
  }

  /// Lists the server media library (GET /api/media) plus the
  /// storage usage the server reports (`storage.usedBytes` /
  /// `quotaBytes` / `freeBytes`, contract §6). A non-object entry
  /// in the list is skipped, never fatal (audit 1.27).
  Future<({List<Map<String, dynamic>> media, Map<String, dynamic>? storage})>
      getMediaLibrary() async {
    final data = await api.get('/api/media');
    final media = data['media'];
    final items = <Map<String, dynamic>>[];
    if (media is List) {
      for (final item in media) {
        if (item is Map) {
          items.add(Map<String, dynamic>.from(item));
        }
      }
    }
    final storage = data['storage'];
    return (
      media: items,
      storage: storage is Map
          ? Map<String, dynamic>.from(storage)
          : null,
    );
  }

  /// Lists the server media library (GET /api/media).
  Future<List<Map<String, dynamic>>> listMedia() async {
    return (await getMediaLibrary()).media;
  }

  /// Deletes one cloud media item (DELETE /api/media/:id,
  /// contract §6). Removes the file + the library entry on the
  /// server. Throws [MediaInPlaylistException] on 409
  /// `in_playlist` — the caller tells the user to remove it from
  /// the playlist first.
  Future<void> deleteMedia(String id) async {
    try {
      await api.delete('/api/media/$id');
    } on CloudHttpException catch (e) {
      if (e.statusCode == 409 &&
          e.message.contains('in_playlist')) {
        throw const MediaInPlaylistException();
      }
      rethrow;
    }
  }

  /// Loads the saved cloud playlist (GET /api/playlist) as an
  /// ordered list of media ids. A plain-string entry is a media id
  /// as-is (audit 1.27); a non-object, non-string entry is skipped.
  Future<List<String>> fetchCloudPlaylist() async {
    final data = await api.get('/api/playlist');
    final playlist = data['playlist'];
    if (playlist is List) {
      return playlist
          .map((item) {
            if (item is String) return item;
            if (item is Map) {
              return Map<String, dynamic>.from(item)['id']
                      ?.toString() ??
                  '';
            }
            return '';
          })
          .where((id) => id.isNotEmpty)
          .toList();
    }
    return [];
  }

  /// Replaces the cloud playlist with the given media ids (PUT
  /// /api/playlist). An empty list clears it. Throws on 409 while a
  /// broadcast is running — the caller reports it, never retries
  /// blindly.
  Future<void> pushCloudPlaylist(List<String> mediaIds) async {
    await api.put('/api/playlist', body: {'mediaIds': mediaIds});
  }

  /// Formats a duration in seconds as `m:ss` (e.g. 83 → `1:23`)
  /// for the Media Library. Unknown / missing durations show `—`.
  static String formatDurationSec(num? seconds) {
    if (seconds == null) return '—';
    final total = seconds.round();
    if (total < 0) return '—';
    final minutes = total ~/ 60;
    final secs = total % 60;
    return '$minutes:${secs.toString().padLeft(2, '0')}';
  }
}
