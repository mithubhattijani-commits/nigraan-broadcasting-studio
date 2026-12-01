// Phase 8 tests — ApiClient, BroadcastService, SystemHealthService.
//
// These services call package:http directly (no injectable client), so
// the tests run against a real local HTTP server (see test_server.dart)
// and assert on the requests it received.
//
// HOW TO RUN:
//   Full suite (server tests execute):
//     flutter test test/cloud_services_test.dart \
//       --dart-define=API_BASE_URL=http://localhost:18099
//   Plain `flutter test` also passes: without the dart-define the live
//   group is skipped (AppConfig is unconfigured) and only the
//   unconfigured-throw test runs.
//
// WHY A FIXED PORT: ApiClient reads its base URL from the compile-time
// dart-define API_BASE_URL, so the URL (and therefore the port) must be
// known before the test process starts — an ephemeral port cannot be
// used. And AppConfig.isConfigured only accepts http://localhost or
// https://, so the URL must use localhost, not 127.0.0.1.
// All ApiClient-dependent tests live in this ONE file so the fixed port
// is bound only once when `flutter test` runs files in parallel.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/services/api_client.dart';
import 'package:nigraan_broadcasting_studio/services/broadcast_service.dart';
import 'package:nigraan_broadcasting_studio/services/system_health_service.dart';

import 'test_server.dart';

// Fixed port for the in-test server. Must match the dart-define in the
// run command above. Distinctive enough to avoid clashes with other
// local services.
const int kTestPort = 18099;

Future<Map<String, String>> _authHeaders() async =>
    {'Authorization': 'Bearer test-token-123'};

void main() {
  group('ApiClient without configuration', () {
    test(
      'endpoint() throws when the server URL is not configured',
      () {
        final api = ApiClient(authHeaders: _authHeaders);
        expect(
          () => api.endpoint('/health'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Cloud server URL is not configured'),
          )),
        );
      },
      // Only meaningful when run WITHOUT the dart-define.
      skip: AppConfig.isConfigured
          ? 'Requires running without API_BASE_URL'
          : null,
    );
  });

  group(
    'ApiClient, BroadcastService and SystemHealthService (live server)',
    () {
      late TestServer server;
      late ApiClient api;
      late BroadcastService broadcast;
      late SystemHealthService health;

      setUpAll(() async {
        server = await TestServer.bindFixed(kTestPort);
        api = ApiClient(authHeaders: _authHeaders);
        broadcast = BroadcastService(api);
        health = SystemHealthService(broadcast);
      });

      tearDownAll(() async {
        await server.close();
      });

      setUp(() {
        server.clearRoutes();
        server.clearRequests();
        server.route('GET', '/health', json: {
          'success': true,
          'service': 'Nigraan Cloud Engine',
          'status': 'available',
        });
        server.route('GET', '/api/broadcast/status', json: {
          'success': true,
          'status': 'offline',
          'startedAt': null,
          'lastError': null,
          'playlistCount': 0,
          'destinations': [],
        });
        server.route('GET', '/api/broadcast/destinations', json: {
          'success': true,
          'destinations': [
            {'name': 'facebook', 'configured': true},
            {'name': 'youtube', 'configured': true},
          ],
        });
        server.route('POST', '/api/broadcast/start', json: {
          'success': true,
          'message': 'Broadcast process started.',
          'status': 'starting',
          'destinations': [],
        });
        server.route('POST', '/api/broadcast/stop', json: {
          'success': true,
          'message': 'Stop signal sent',
          'status': 'stopping',
        });
        server.route('GET', '/api/test', json: {
          'success': true,
          'value': 42,
        });
        server.route('POST', '/api/test', json: {'success': true});
        server.route('PUT', '/api/test', json: {'success': true});
        server.route('POST', '/api/breaking/start', json: {
          'success': true,
          'message': 'Breaking news started.',
          'breaking': {
            'status': 'playing',
            'mediaIds': ['media-1'],
            'introMediaId': null,
            'repeat': 1,
            'currentRepeat': 1,
            'startedAt': '2026-12-01T08:30:00.000Z',
          },
        });
        server.route('POST', '/api/breaking/stop', json: {
          'success': true,
          'message': 'Breaking news stopped, playlist resumed.',
          'breaking': {'status': 'idle'},
        });
        server.route('GET', '/api/breaking/status', json: {
          'success': true,
          'breaking': {
            'active': true,
            'status': 'playing',
            'mediaIds': ['media-1'],
            'introMediaId': null,
            'repeat': 1,
            'currentRepeat': 1,
            'startedAt': '2026-12-01T08:30:00.000Z',
          },
        });
      });

      test('endpoint() builds the URL from AppConfig', () {
        expect(
          api.endpoint('/health').toString(),
          'http://localhost:$kTestPort/health',
        );
        expect(
          api.endpoint('health').toString(),
          'http://localhost:$kTestPort/health',
        );
      });

      test('get sends GET with auth headers and decodes the response',
          () async {
        final result = await api.get('/api/test');
        expect(result['value'], 42);
        expect(server.requests, hasLength(1));
        final request = server.requests.single;
        expect(request.method, 'GET');
        expect(request.path, '/api/test');
        expect(request.headers['authorization'], 'Bearer test-token-123');
      });

      test('get accepts a path without a leading slash', () async {
        final result = await api.get('api/test');
        expect(result['value'], 42);
        expect(server.requests.single.path, '/api/test');
      });

      test('post sends a JSON body with Content-Type', () async {
        final result = await api.post('/api/test', body: {'a': 1});
        expect(result['success'], true);
        final request = server.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/api/test');
        expect(request.headers['content-type'], contains('application/json'));
        expect(jsonDecode(request.body), {'a': 1});
      });

      test('post with no body sends an empty JSON object', () async {
        await api.post('/api/test');
        expect(server.requests.single.body, '{}');
      });

      test('put sends a JSON body', () async {
        final result = await api.put('/api/test', body: {'x': 'y'});
        expect(result['success'], true);
        final request = server.requests.single;
        expect(request.method, 'PUT');
        expect(jsonDecode(request.body), {'x': 'y'});
      });

      test('get throws the server error message on non-2xx', () async {
        server.route('GET', '/api/test',
            status: 500, json: {'success': false, 'error': 'boom'});
        await expectLater(
          api.get('/api/test'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('boom'),
          )),
        );
      });

      test('get throws a generic message on non-2xx without error field',
          () async {
        server.route('GET', '/api/test',
            status: 500, json: {'success': false});
        await expectLater(
          api.get('/api/test'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Server request failed (500)'),
          )),
        );
      });

      test('get throws on a non-JSON body', () async {
        server.route('GET', '/api/test', status: 200, raw: 'not json {');
        await expectLater(
          api.get('/api/test'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Server returned an invalid response'),
          )),
        );
      });

      test('get throws on a 2xx response with non-object JSON', () async {
        server.route('GET', '/api/test', status: 200, raw: '[1, 2, 3]');
        await expectLater(
          api.get('/api/test'),
          throwsA(isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('Unexpected server response format'),
          )),
        );
      });

      test('BroadcastService.start posts to /api/broadcast/start', () async {
        final result = await broadcast.start();
        expect(result['status'], 'starting');
        final request = server.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/api/broadcast/start');
        expect(request.headers['authorization'], 'Bearer test-token-123');
      });

      test('BroadcastService.start() with no argument sends privacy '
          'public', () async {
        await broadcast.start();
        expect(
          jsonDecode(server.requests.single.body),
          {'privacy': 'public'},
        );
      });

      test('BroadcastService.start(privacy: unlisted) sends the '
          'privacy and surfaces privacyApplied / privacyMessage',
          () async {
        server.route('POST', '/api/broadcast/start', json: {
          'success': true,
          'message': 'Broadcast process started.',
          'status': 'starting',
          'privacyApplied': true,
          'privacyMessage': 'Privacy set to unlisted on YouTube. '
              'Facebook streams use the Page\'s default audience.',
          'privacyDetails': {
            'youtube': {'applied': true, 'reason': 'applied'},
            'facebook': {
              'applied': false,
              'reason': 'not_supported_via_rtmp'
            },
          },
          'destinations': [],
        });
        final result = await broadcast.start(privacy: 'unlisted');
        expect(result['privacyApplied'], isTrue);
        expect(
          result['privacyMessage'],
          'Privacy set to unlisted on YouTube. '
          'Facebook streams use the Page\'s default audience.',
        );
        expect(
          jsonDecode(server.requests.single.body),
          {'privacy': 'unlisted'},
        );
      });

      test('BroadcastService.startBreaking POSTs the exact §3.2 body',
          () async {
        final result = await broadcast.startBreaking(
          mediaIds: ['media-1', 'media-2'],
          introMediaId: 'media-intro',
          repeat: 3,
        );
        expect(result['breaking']['status'], 'playing');
        final request = server.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/api/breaking/start');
        expect(jsonDecode(request.body), {
          'mediaIds': ['media-1', 'media-2'],
          'introMediaId': 'media-intro',
          'repeat': 3,
        });
        expect(request.headers['authorization'], 'Bearer test-token-123');
      });

      test('BroadcastService.startBreaking defaults repeat to 1 and '
          'introMediaId to null', () async {
        await broadcast.startBreaking(mediaIds: ['media-1']);
        expect(jsonDecode(server.requests.single.body), {
          'mediaIds': ['media-1'],
          'introMediaId': null,
          'repeat': 1,
        });
      });

      test('BroadcastService.stopBreaking POSTs with no body', () async {
        final result = await broadcast.stopBreaking();
        expect(result['breaking']['status'], 'idle');
        final request = server.requests.single;
        expect(request.method, 'POST');
        expect(request.path, '/api/breaking/stop');
        expect(request.body, '{}');
      });

      test('BroadcastService.getBreakingStatus parses the §3.4 shape',
          () async {
        final result = await broadcast.getBreakingStatus();
        final breaking = result['breaking'] as Map<String, dynamic>;
        expect(breaking['active'], isTrue);
        expect(breaking['status'], 'playing');
        expect(breaking['mediaIds'], ['media-1']);
        expect(breaking['repeat'], 1);
        expect(breaking['currentRepeat'], 1);
      });

      test('BroadcastService.stop posts to /api/broadcast/stop', () async {
        final result = await broadcast.stop();
        expect(result['status'], 'stopping');
        expect(server.requests.single.path, '/api/broadcast/stop');
      });

      test('BroadcastService.getStatus gets /api/broadcast/status', () async {
        final result = await broadcast.getStatus();
        expect(result['status'], 'offline');
        expect(server.requests.single.path, '/api/broadcast/status');
      });

      test('BroadcastService.getDestinations gets /api/broadcast/destinations',
          () async {
        final result = await broadcast.getDestinations();
        expect((result['destinations'] as List).length, 2);
        expect(
            server.requests.single.path, '/api/broadcast/destinations');
      });

      test('BroadcastService.getHealth gets /health', () async {
        final result = await broadcast.getHealth();
        expect(result['service'], 'Nigraan Cloud Engine');
        expect(server.requests.single.path, '/health');
      });

      test('SystemHealthService.checkAll returns all three results',
          () async {
        final results = await health.checkAll();
        expect(results['server']['success'], true);
        expect(results['broadcast']['status'], 'offline');
        expect((results['destinations']['destinations'] as List).length, 2);
      });

      test(
          'SystemHealthService.checkAll reports a per-check failure without failing the others',
          () async {
        server.route('GET', '/api/broadcast/status',
            status: 500, json: {'success': false, 'error': 'status boom'});
        final results = await health.checkAll();
        expect(results['server']['success'], true);
        expect(results['broadcast']['success'], false);
        expect(results['broadcast']['error'], contains('status boom'));
        expect(results['destinations']['success'], true);
      });

      test(
          'SystemHealthService.checkAll reports failure for every check when all endpoints fail',
          () async {
        server.route('GET', '/health',
            status: 500, json: {'success': false, 'error': 'health down'});
        server.route('GET', '/api/broadcast/status',
            status: 500, json: {'success': false, 'error': 'status down'});
        server.route('GET', '/api/broadcast/destinations',
            status: 500,
            json: {'success': false, 'error': 'destinations down'});
        final results = await health.checkAll();
        expect(results['server']['success'], false);
        expect(results['server']['error'], contains('health down'));
        expect(results['broadcast']['success'], false);
        expect(results['broadcast']['error'], contains('status down'));
        expect(results['destinations']['success'], false);
        expect(results['destinations']['error'], contains('destinations down'));
      });
    },
    // The live group needs the dart-define; without it every call throws
    // 'Cloud server URL is not configured' before reaching the server.
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:$kTestPort'
        : null,
  );
}
