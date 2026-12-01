import 'dart:convert';
import 'package:http/http.dart' as http;

class GraphicsService {
  final String baseUrl;
  final Future<Map<String, String>> Function() getAuthHeaders;

  GraphicsService({
    required this.baseUrl,
    required this.getAuthHeaders,
  });

  Future<Map<String, dynamic>> getGraphics() async {
    final headers = await getAuthHeaders();

    final response = await http.get(
      Uri.parse('$baseUrl/api/graphics'),
      headers: headers,
    );

    if (response.statusCode != 200) {
      throw Exception('Could not load graphics settings.');
    }

    return jsonDecode(response.body)['graphics']
        as Map<String, dynamic>;
  }

  Future<void> saveGraphics({
    required String ticker,
    required String breaking,
    required String reporter,
    required String location,
    Map<String, dynamic>? reporterSettings,
  }) async {
    final headers = await getAuthHeaders();

    // The `reporter` key carries EITHER the legacy name string OR
    // the v1.0.1 reporter-settings object (contract §2.1 — the
    // server distinguishes by type). When the object is given it
    // replaces the string in the body; ticker/breaking/location
    // still go alongside it.
    final body = <String, dynamic>{
      'ticker': ticker,
      'breaking': breaking,
      'reporter': reporterSettings ?? reporter,
      'location': location,
    };

    final response = await http.put(
      Uri.parse('$baseUrl/api/graphics'),
      headers: {
        ...headers,
        'Content-Type': 'application/json',
      },
      body: jsonEncode(body),
    );

    if (response.statusCode != 200) {
      throw Exception('Graphics settings could not be saved.');
    }
  }

  /// Sets only the breaking headline (PUT /api/graphics with just
  /// the `breaking` field) — used by the breaking-news engine in
  /// cloud mode before POST /api/breaking/start (contract §3.6).
  Future<void> setBreakingHeadline(String headline) async {
    final headers = await getAuthHeaders();

    final response = await http.put(
      Uri.parse('$baseUrl/api/graphics'),
      headers: {
        ...headers,
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'breaking': headline}),
    );

    if (response.statusCode != 200) {
      throw Exception('Breaking headline could not be saved.');
    }
  }
}
