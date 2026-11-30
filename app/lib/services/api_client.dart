import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../config/app_config.dart';

class ApiClient {
  final Future<Map<String, String>> Function() authHeaders;

  ApiClient({
    required this.authHeaders,
  });

  Uri endpoint(String path) {
    if (!AppConfig.isConfigured) {
      throw Exception('Cloud server URL is not configured.');
    }

    return Uri.parse(
      '${AppConfig.apiBaseUrl}${path.startsWith('/') ? path : '/$path'}',
    );
  }

  Future<Map<String, dynamic>> get(String path) async {
    final headers = await authHeaders();

    final response = await http
        .get(endpoint(path), headers: headers)
        .timeout(AppConfig.requestTimeout);

    return _decode(response);
  }

  Future<Map<String, dynamic>> post(
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final headers = await authHeaders();

    final response = await http
        .post(
          endpoint(path),
          headers: {
            ...headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body ?? {}),
        )
        .timeout(AppConfig.requestTimeout);

    return _decode(response);
  }

  Future<Map<String, dynamic>> put(
    String path, {
    required Map<String, dynamic> body,
  }) async {
    final headers = await authHeaders();

    final response = await http
        .put(
          endpoint(path),
          headers: {
            ...headers,
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        )
        .timeout(AppConfig.requestTimeout);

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
      final message = decoded is Map
          ? decoded['error']?.toString()
          : null;

      throw Exception(
        message ?? 'Server request failed (${response.statusCode}).',
      );
    }

    if (decoded is! Map<String, dynamic>) {
      throw Exception('Unexpected server response format.');
    }

    return decoded;
  }
}
