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
  }) async {
    final headers = await getAuthHeaders();

    final response = await http.put(
      Uri.parse('$baseUrl/api/graphics'),
      headers: {
        ...headers,
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'ticker': ticker,
        'breaking': breaking,
        'reporter': reporter,
        'location': location,
      }),
    );

    if (response.statusCode != 200) {
      throw Exception('Graphics settings could not be saved.');
    }
  }
}
