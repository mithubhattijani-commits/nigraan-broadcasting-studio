import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import '../config/app_config.dart';
import 'cloud_error.dart';

/// A fresh JPEG snapshot from GET /api/broadcast/preview (v1.0.2
/// contract §3): the bytes plus the server's timestamp/state
/// headers. `state` is `live` when a broadcast is running, `idle`
/// otherwise — the Dashboard shows LIVE / NOT LIVE from this, never
/// from a static picture.
class BroadcastPreview {
  BroadcastPreview({
    required this.bytes,
    required this.capturedAt,
    required this.state,
  });

  final Uint8List bytes;

  /// Value of the `X-Preview-At` header (null when the server
  /// did not send one).
  final String? capturedAt;

  /// Value of the `X-Preview-State` header (`live` / `idle`).
  final String? state;
}

class ApiClient {
  final Future<Map<String, String>> Function() authHeaders;

  /// Called (best-effort, never throws) when a request fails at the
  /// transport level — DNS / connection refused / timeout — as
  /// opposed to an HTTP error status, which is a real answer from
  /// a reachable server. The conductor layer (v1.0.3) wires this to
  /// fall back to the last-known leader instead of silently
  /// pretending the conductor is up. Null = no fallback (today's
  /// behaviour: the error just surfaces to the caller).
  final void Function()? onTransportFailure;

  ApiClient({
    required this.authHeaders,
    this.onTransportFailure,
  });

  Uri endpoint(String path) {
    if (!AppConfig.isConfigured) {
      throw Exception('Cloud server URL is not configured.');
    }

    return Uri.parse(
      '${AppConfig.effectiveApiBaseUrl}${path.startsWith('/') ? path : '/$path'}',
    );
  }

  /// Runs [run] and reports transport-level failures (no HTTP
  /// response at all) via [onTransportFailure], then rethrows —
  /// the caller still sees the real error. HTTP error statuses
  /// are NOT transport failures and are never reported here.
  Future<T> _guarded<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on SocketException {
      onTransportFailure?.call();
      rethrow;
    } on http.ClientException {
      onTransportFailure?.call();
      rethrow;
    } on TimeoutException {
      onTransportFailure?.call();
      rethrow;
    }
  }

  Future<Map<String, dynamic>> get(String path) async {
    final headers = await authHeaders();

    final response = await _guarded(() => http
        .get(endpoint(path), headers: headers)
        .timeout(AppConfig.requestTimeout));

    return _decode(response);
  }

  /// Fetches raw bytes (the live-preview JPEG, contract §3).
  /// Throws [CloudHttpException] on non-2xx — including the 503
  /// the server returns when no frame can be produced — so the
  /// caller can show the honest error instead of a stale picture.
  Future<BroadcastPreview> getBytes(String path) async {
    final headers = await authHeaders();

    final response = await _guarded(() => http
        .get(endpoint(path), headers: headers)
        .timeout(AppConfig.requestTimeout));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      String message = 'Server request failed (${response.statusCode}).';
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          message = decoded['error']?.toString() ??
              decoded['message']?.toString() ??
              message;
        }
      } catch (_) {
        // Non-JSON error body — keep the status-code message.
      }
      throw CloudHttpException(response.statusCode, message);
    }

    return BroadcastPreview(
      bytes: response.bodyBytes,
      capturedAt: response.headers['x-preview-at'],
      state: response.headers['x-preview-state'],
    );
  }

  Future<Map<String, dynamic>> post(
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final headers = await authHeaders();

    final response = await _guarded(() => http
        .post(
          endpoint(path),
          headers: {
            ...headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body ?? {}),
        )
        .timeout(AppConfig.requestTimeout));

    return _decode(response);
  }

  Future<Map<String, dynamic>> put(
    String path, {
    required Map<String, dynamic> body,
  }) async {
    final headers = await authHeaders();

    final response = await _guarded(() => http
        .put(
          endpoint(path),
          headers: {
            ...headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        )
        .timeout(AppConfig.requestTimeout));

    return _decode(response);
  }

  /// DELETE (v1.0.2 contract §6: DELETE /api/media/:id). Returns
  /// the decoded body; throws [CloudHttpException] on non-2xx so
  /// the caller can tell a 409 `in_playlist` from a 403/404.
  Future<Map<String, dynamic>> delete(String path) async {
    final headers = await authHeaders();

    final response = await _guarded(() => http
        .delete(endpoint(path), headers: headers)
        .timeout(AppConfig.requestTimeout));

    return _decode(response);
  }

  Map<String, dynamic> _decode(http.Response response) {
    dynamic decoded;

    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw Exception('Server returned an invalid response.');
    }

    if (response.statusCode < 200 ||
        response.statusCode >= 300) {
      // The cloud engine returns errors in `message` (see API.md);
      // older shapes used `error`. Prefer `error`, fall back to
      // `message`, so the dashboard shows the server's real reason
      // (e.g. "Both Facebook and YouTube RTMPS URLs must be
      // configured.") instead of a generic code.
      final message = decoded is Map
          ? decoded['error']?.toString() ??
              decoded['message']?.toString()
          : null;

      // v1.0.2: carry the status code with the failure so auth
      // mapping matches on the code, not on the message string
      // (audit 1.34). The message text is unchanged, so existing
      // callers that match on text keep working.
      throw CloudHttpException(
        response.statusCode,
        message ?? 'Server request failed (${response.statusCode}).',
      );
    }

    if (decoded is! Map<String, dynamic>) {
      throw Exception('Unexpected server response format.');
    }

    return decoded;
  }
}
