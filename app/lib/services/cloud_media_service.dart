import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'api_client.dart';
import 'cloud_settings.dart';

/// Cloud media + playlist calls (Phase 8 wiring).
///
/// Upload uses a raw multipart request because ApiClient (exact
/// ChatGPT code) has no multipart method — this file does not modify
/// it. Playlist calls go through ApiClient. The server never serves
/// files by path, so media is addressed only by its server-generated
/// id (see API.md).
class CloudMediaService {
  CloudMediaService(this.api, this.settings);

  final ApiClient api;
  final CloudSettings settings;

  /// Uploads one local video file to POST /api/media/upload
  /// (multipart field `video`, optional `title`). Returns the
  /// server-generated media id.
  Future<String> uploadVideo(File file, {String? title}) async {
    if (!AppConfig.isConfigured) {
      throw Exception('Cloud server URL is not configured.');
    }
    final uri = Uri.parse('${AppConfig.apiBaseUrl}/api/media/upload');
    final request = http.MultipartRequest('POST', uri);
    request.headers.addAll(await settings.authHeaders());
    if (title != null && title.isNotEmpty) {
      request.fields['title'] = title;
    }
    request.files
        .add(await http.MultipartFile.fromPath('video', file.path));
    final streamed =
        await request.send().timeout(AppConfig.requestTimeout);
    final response = await http.Response.fromStream(streamed);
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
      throw Exception(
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

  /// Lists the server media library (GET /api/media).
  Future<List<Map<String, dynamic>>> listMedia() async {
    final data = await api.get('/api/media');
    final media = data['media'];
    if (media is List) {
      return media
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
    }
    return [];
  }

  /// Loads the saved cloud playlist (GET /api/playlist) as an
  /// ordered list of media ids.
  Future<List<String>> fetchCloudPlaylist() async {
    final data = await api.get('/api/playlist');
    final playlist = data['playlist'];
    if (playlist is List) {
      return playlist
          .map((item) {
            final entry = Map<String, dynamic>.from(item as Map);
            return entry['id']?.toString() ?? '';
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
}
