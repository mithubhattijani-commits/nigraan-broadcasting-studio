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
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/services/api_client.dart';
import 'package:nigraan_broadcasting_studio/services/broadcast_service.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_error.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_media_service.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_settings.dart';
import 'package:nigraan_broadcasting_studio/services/conductor_service.dart';
import 'package:nigraan_broadcasting_studio/services/system_health_service.dart';
import 'package:nigraan_broadcasting_studio/services/token_storage.dart';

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
      late CloudMediaService media;

      setUpAll(() async {
        server = await TestServer.bindFixed(kTestPort);
        api = ApiClient(authHeaders: _authHeaders);
        broadcast = BroadcastService(api);
        health = SystemHealthService(broadcast);
        media = CloudMediaService(api, CloudSettings());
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
        server.route('GET', '/api/media', json: {
          'success': true,
          'media': [
            {
              'id': 'media-1',
              'title': 'Bulletin',
              'durationSec': 83,
              'width': 1280,
              'height': 720,
              'fps': 25,
              'codec': 'h264',
              'size': 12345678,
            },
            'not-an-object',
          ],
          'storage': {
            'usedBytes': 12345678,
            'quotaBytes': 150000000000,
            'freeBytes': 149987654322,
          },
        });
        server.route('DELETE', '/api/media/media-1', json: {
          'success': true,
          'message': 'Media deleted.',
        });
        server.route('GET', '/api/broadcast/preview',
            bytes: [0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02],
            headers: {
              'X-Preview-At': '2026-12-01T10:00:00.000Z',
              'X-Preview-State': 'live',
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

      test('v1.0.2: delete sends DELETE with auth headers', () async {
        final result = await api.delete('/api/media/media-1');
        expect(result['success'], true);
        final request = server.requests.single;
        expect(request.method, 'DELETE');
        expect(request.path, '/api/media/media-1');
        expect(request.headers['authorization'], 'Bearer test-token-123');
      });

      test('v1.0.2: a 401 throws CloudHttpException carrying the '
          'status code (auth maps on the code, not the text)',
          () async {
        server.route('GET', '/api/test',
            status: 401, json: {'success': false, 'error': 'Invalid token'});
        try {
          await api.get('/api/test');
          fail('expected a CloudHttpException');
        } on CloudHttpException catch (e) {
          expect(e.statusCode, 401);
          expect(e.message, 'Invalid token');
        }
      });

      test('v1.0.2: a 403 throws CloudHttpException carrying the '
          'status code', () async {
        server.route('POST', '/api/test',
            status: 403,
            json: {'success': false, 'error': 'Read-only token'});
        try {
          await api.post('/api/test');
          fail('expected a CloudHttpException');
        } on CloudHttpException catch (e) {
          expect(e.statusCode, 403);
          expect(e.message, 'Read-only token');
        }
      });

      test('v1.0.2: BroadcastService.getPreview returns the JPEG '
          'bytes + timestamp + state headers', () async {
        final preview = await broadcast.getPreview();
        expect(preview.bytes, [0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02]);
        expect(preview.capturedAt, '2026-12-01T10:00:00.000Z');
        expect(preview.state, 'live');
        final request = server.requests.single;
        expect(request.method, 'GET');
        expect(request.path, '/api/broadcast/preview');
        expect(request.headers['authorization'], 'Bearer test-token-123');
      });

      test('v1.0.2: getPreview throws CloudHttpException on the '
          'server 503 (no frame) — never a fake frame', () async {
        server.route('GET', '/api/broadcast/preview',
            status: 503, json: {'error': 'no frame available'});
        try {
          await broadcast.getPreview();
          fail('expected a CloudHttpException');
        } on CloudHttpException catch (e) {
          expect(e.statusCode, 503);
          expect(e.message, 'no frame available');
        }
      });

      test('v1.0.2: CloudMediaService.getMediaLibrary returns the '
          'media with durations + the storage usage, skipping '
          'non-object entries', () async {
        final library = await media.getMediaLibrary();
        expect(library.media, hasLength(1));
        final item = library.media.single;
        expect(item['id'], 'media-1');
        expect(item['durationSec'], 83);
        expect(item['width'], 1280);
        expect(item['fps'], 25);
        expect(item['codec'], 'h264');
        expect(library.storage?['usedBytes'], 12345678);
        expect(library.storage?['quotaBytes'], 150000000000);
        expect(library.storage?['freeBytes'], 149987654322);
      });

      test('v1.0.2: CloudMediaService.deleteMedia calls DELETE '
          '/api/media/:id', () async {
        await media.deleteMedia('media-1');
        final request = server.requests.single;
        expect(request.method, 'DELETE');
        expect(request.path, '/api/media/media-1');
      });

      test('v1.0.2: deleteMedia maps a 409 in_playlist to '
          'MediaInPlaylistException', () async {
        server.route('DELETE', '/api/media/media-1',
            status: 409, json: {'error': 'in_playlist'});
        await expectLater(
          media.deleteMedia('media-1'),
          throwsA(isA<MediaInPlaylistException>()),
        );
      });

      test('v1.0.2: formatDurationSec formats m:ss and unknowns '
          'as —', () {
        expect(CloudMediaService.formatDurationSec(83), '1:23');
        expect(CloudMediaService.formatDurationSec(0), '0:00');
        expect(CloudMediaService.formatDurationSec(3600), '60:00');
        expect(CloudMediaService.formatDurationSec(null), '—');
      });
    },
    // The live group needs the dart-define; without it every call throws
    // 'Cloud server URL is not configured' before reaching the server.
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:$kTestPort'
        : null,
  );

  group(
    'ConductorService (v1.0.3, live server)',
    () {
      late TestServer server;
      late ApiClient api;
      late CloudSettings settings;
      late ConductorService conductor;

      setUpAll(() async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        server = await TestServer.bindFixed(kTestPort);
        settings = CloudSettings(tokenStorage: InMemoryTokenStorage());
        api = ApiClient(
          authHeaders: _authHeaders,
          onTransportFailure: () => conductor.noteTransportFailure(),
        );
        conductor = ConductorService(api, settings);
      });

      tearDownAll(() async {
        await server.close();
        AppConfig.runtimeConductorUrl = null;
        AppConfig.runtimeLastKnownLeaderUrl = null;
        AppConfig.conductorFallbackActive = false;
      });

      setUp(() {
        AppConfig.runtimeBaseUrl = null;
        AppConfig.runtimeConductorUrl = server.baseUrl;
        // Re-sync the leader AppConfig applies from the settings
        // instance (saveLastKnownLeaderUrl applies it, but the
        // in-memory value survives across tests in this group).
        AppConfig.runtimeLastKnownLeaderUrl =
            settings.savedLastKnownLeaderUrl;
        AppConfig.conductorFallbackActive = false;
        server.clearRoutes();
        server.clearRequests();
        _stubConductorRoutes(server);
        conductor.servers = [];
        conductor.state = null;
        conductor.failoverHistory = [];
        conductor.lastError = null;
      });

      test('refresh loads servers, state and history and records '
          'the leader', () async {
        await conductor.refresh();
        expect(conductor.mode, ConductorConnectionMode.conductor);
        expect(conductor.servers.length, 2);
        expect(conductor.leader?.id, 'primary');
        expect(conductor.leader?.status, 'leader');
        expect(conductor.backup?.id, 'backup-1');
        expect(conductor.backup?.status, 'standby');
        expect(conductor.state?.leaderLabel, 'Primary');
        expect(conductor.state?.currentItemId, 'media-1');
        expect(conductor.state?.r2Bytes, 10 * 1024 * 1024 * 1024);
        expect(conductor.failoverHistory.length, 1);
        expect(conductor.failoverHistory.first.to, 'backup-1');
        expect(conductor.lastError, isNull);
        // The leader's direct URL is recorded for fallback.
        expect(settings.savedLastKnownLeaderUrl, server.baseUrl);
        expect(AppConfig.lastKnownLeaderUrl, server.baseUrl);
      });

      test('refresh parses a map-shaped servers payload', () async {
        server.route('GET', '/api/conductor/servers', json: {
          'success': true,
          'servers': {
            'primary': {
              'name': 'Primary',
              'role': 'primary',
              'status': 'leader',
              'baseUrl': server.baseUrl,
            },
          },
        });
        await conductor.refresh();
        expect(conductor.servers.length, 1);
        expect(conductor.servers.first.id, 'primary');
        expect(conductor.leader?.name, 'Primary');
      });

      test('refresh keeps last-known data and falls back when the '
          'conductor answers an error', () async {
        await conductor.refresh();
        expect(conductor.servers.length, 2);
        server.clearRoutes();
        server.route('GET', '/api/conductor/servers',
            status: 500,
            json: {'success': false, 'error': 'boom'});
        await conductor.refresh();
        // Stale data stays on screen, honestly, and the app falls
        // back to the last-known leader instead of going dead.
        expect(conductor.servers.length, 2);
        expect(conductor.state, isNotNull);
        expect(conductor.mode, ConductorConnectionMode.fallback);
        expect(AppConfig.conductorFallbackActive, isTrue);
        expect(
          conductor.lastError,
          contains('using last-known leader'),
        );
      });

      test('transport failure falls back to the last-known leader '
          'and recovers', () async {
        await conductor.refresh();
        expect(settings.savedLastKnownLeaderUrl, server.baseUrl);
        // The leader engine does not serve conductor routes: 404
        // them (the fake server plays the leader now).
        server.route('GET', '/api/conductor/servers',
            status: 404,
            json: {'success': false, 'error': 'not found'});
        server.route('GET', '/api/conductor/state',
            status: 404,
            json: {'success': false, 'error': 'not found'});
        server.route('GET', '/api/conductor/failover-history',
            status: 404,
            json: {'success': false, 'error': 'not found'});
        // The conductor itself is now unreachable (dead port).
        AppConfig.runtimeConductorUrl = 'http://localhost:1';
        await conductor.refresh();
        expect(conductor.mode, ConductorConnectionMode.fallback);
        expect(AppConfig.conductorFallbackActive, isTrue);
        // The exact wording depends on the failure kind (a dead
        // conductor is "unreachable", an erroring one is an
        // "error") — and in this sandbox a dead localhost port is
        // answered with an empty HTTP 400 instead of refused, so
        // assert the shared honest part, not the kind word.
        expect(
          conductor.lastError,
          contains('using last-known leader'),
        );
        // Last-known data stays on screen.
        expect(conductor.servers.length, 2);
        // Later calls go directly to the last-known leader.
        expect(
          api.endpoint('/api/broadcast/status').toString(),
          '${server.baseUrl}/api/broadcast/status',
        );
        final status = await api.get('/api/broadcast/status');
        expect(status['status'], 'live');
        // Recovery: the conductor answers again.
        AppConfig.runtimeConductorUrl = server.baseUrl;
        _stubConductorRoutes(server);
        expect(await conductor.probeConductor(), isTrue);
        expect(conductor.mode, ConductorConnectionMode.conductor);
        expect(AppConfig.conductorFallbackActive, isFalse);
      });

      test('switchLeader posts the target and marks the token '
          'operator', () async {
        await conductor.refresh();
        expect(settings.tokenRole, isNull);
        final result = await conductor.switchLeader('backup-1');
        expect(result['success'], isTrue);
        final switchCall = server.requests.lastWhere(
          (r) => r.path == '/api/conductor/switch',
        );
        expect(switchCall.method, 'POST');
        expect(
          jsonDecode(switchCall.body)['targetServerId'],
          'backup-1',
        );
        expect(settings.tokenRole, 'operator');
      });

      test('switchLeader maps a 403 to read-only', () async {
        server.route('POST', '/api/conductor/switch',
            status: 403,
            json: {'success': false, 'error': 'read-only token'});
        await expectLater(
          conductor.switchLeader('backup-1'),
          throwsA(
            isA<CloudHttpException>().having(
              (e) => e.statusCode,
              'statusCode',
              403,
            ),
          ),
        );
        expect(settings.tokenRole, 'read-only');
      });
    },
    // Same dart-define requirement as the live group above.
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:$kTestPort'
        : null,
  );
}

/// Fake-conductor routes for the v1.0.3 ConductorService group:
/// two servers (primary leader + backup standby), conductor state
/// with a leader + cursor + quota, one failover event, a switch
/// endpoint and a broadcast status (the leader's direct answer).
void _stubConductorRoutes(TestServer server) {
  const gb = 1024 * 1024 * 1024;
  server.route('GET', '/api/conductor/servers', json: {
    'success': true,
    'servers': [
      {
        'serverId': 'primary',
        'name': 'Primary',
        'role': 'primary',
        'status': 'leader',
        'baseUrl': server.baseUrl,
        'lastSeen': '2026-12-01T10:00:00.000Z',
        'engineVersion': '1.0.3',
        'usedBytes': 50 * gb,
        'quotaBytes': 150 * gb,
        'diskFree': 100 * gb,
        'r2Bytes': 10 * gb,
        'ingestRateGBperDay': 5,
        'destinations': {
          'facebook': {'state': 'live'},
          'youtube': {'state': 'live'},
        },
      },
      {
        'serverId': 'backup-1',
        'name': 'Backup',
        'role': 'backup',
        'status': 'standby',
        'baseUrl': 'https://backup.example.test',
        'lastSeen': '2026-12-01T10:00:05.000Z',
        'engineVersion': '1.0.3',
        'usedBytes': 50 * gb,
        'quotaBytes': 150 * gb,
        'diskFree': 100 * gb,
        'r2Bytes': 10 * gb,
        'ingestRateGBperDay': 5,
        'destinations': {
          'facebook': {'state': 'live'},
          'youtube': {'state': 'live'},
        },
      },
    ],
  });
  server.route('GET', '/api/conductor/state', json: {
    'success': true,
    'leader': {
      'serverId': 'primary',
      'name': 'Primary',
      'role': 'primary',
      'baseUrl': server.baseUrl,
    },
    'cursor': {
      'currentItemId': 'media-1',
      'offsetSec': 42,
      'startedAt': '2026-12-01T09:00:00.000Z',
    },
    'breaking': {'active': false},
    'quota': {
      'primary': {
        'usedBytes': 50 * gb,
        'quotaBytes': 150 * gb,
        'r2Bytes': 10 * gb,
      },
    },
  });
  server.route('GET', '/api/conductor/failover-history', json: {
    'success': true,
    'history': [
      {
        'at': '2026-12-01T10:00:00.000Z',
        'from': 'primary',
        'to': 'backup-1',
        'reason': 'leader down',
      },
    ],
  });
  server.route('POST', '/api/conductor/switch', json: {
    'success': true,
    'message': 'Switched to backup-1.',
    'leader': 'backup-1',
  });
  server.route('GET', '/api/broadcast/status', json: {
    'success': true,
    'status': 'live',
    'startedAt': '2026-12-01T09:00:00.000Z',
    'lastError': null,
    'playlistCount': 3,
    'destinations': [],
  });
}
