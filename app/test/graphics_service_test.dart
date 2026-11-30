// Phase 8 tests — GraphicsService.
//
// GraphicsService takes its base URL as a constructor argument, so the
// tests bind the local server on an ephemeral port and pass the real
// URL in — no dart-define is needed. Run with plain:
//   flutter test test/graphics_service_test.dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/services/graphics_service.dart';

import 'test_server.dart';

Future<Map<String, String>> _authHeaders() async =>
    {'Authorization': 'Bearer test-token-123'};

void main() {
  late TestServer server;
  late GraphicsService service;

  setUpAll(() async {
    server = await TestServer.bindEphemeral();
    service = GraphicsService(
      baseUrl: server.baseUrl,
      getAuthHeaders: _authHeaders,
    );
  });

  tearDownAll(() async {
    await server.close();
  });

  setUp(() {
    server.clearRoutes();
    server.clearRequests();
    server.route('GET', '/api/graphics', json: {
      'success': true,
      'graphics': {
        'ticker': 'Test ticker',
        'breaking': 'Test breaking',
        'reporter': 'Test reporter',
        'location': 'Test location',
        'logoConfigured': true,
      },
    });
    server.route('PUT', '/api/graphics', json: {
      'success': true,
      'message': 'Graphics settings saved.',
      'graphics': {
        'ticker': 'New ticker',
        'breaking': '',
        'reporter': 'New reporter',
        'location': 'New location',
        'logoConfigured': true,
      },
    });
  });

  test('getGraphics returns the graphics map', () async {
    final graphics = await service.getGraphics();
    expect(graphics['ticker'], 'Test ticker');
    expect(graphics['breaking'], 'Test breaking');
    expect(graphics['reporter'], 'Test reporter');
    expect(graphics['location'], 'Test location');
    expect(server.requests, hasLength(1));
    final request = server.requests.single;
    expect(request.method, 'GET');
    expect(request.path, '/api/graphics');
    expect(request.headers['authorization'], 'Bearer test-token-123');
  });

  test('getGraphics throws on a non-200 response', () async {
    server.route('GET', '/api/graphics',
        status: 500, json: {'success': false, 'error': 'boom'});
    await expectLater(
      service.getGraphics(),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains('Could not load graphics settings'),
      )),
    );
  });

  test('getGraphics throws when the graphics key is missing', () async {
    server.route('GET', '/api/graphics', json: {'success': true});
    await expectLater(
      service.getGraphics(),
      throwsA(isA<TypeError>()),
    );
  });

  test('saveGraphics PUTs the four fields as JSON', () async {
    await service.saveGraphics(
      ticker: 'New ticker',
      breaking: '',
      reporter: 'New reporter',
      location: 'New location',
    );
    expect(server.requests, hasLength(1));
    final request = server.requests.single;
    expect(request.method, 'PUT');
    expect(request.path, '/api/graphics');
    expect(request.headers['content-type'], contains('application/json'));
    expect(request.headers['authorization'], 'Bearer test-token-123');
    expect(jsonDecode(request.body), {
      'ticker': 'New ticker',
      'breaking': '',
      'reporter': 'New reporter',
      'location': 'New location',
    });
  });

  test('saveGraphics throws on a non-200 response', () async {
    server.route('PUT', '/api/graphics',
        status: 400, json: {'success': false, 'error': 'bad input'});
    await expectLater(
      service.saveGraphics(
        ticker: 'x',
        breaking: '',
        reporter: '',
        location: '',
      ),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains('Graphics settings could not be saved'),
      )),
    );
  });
}
