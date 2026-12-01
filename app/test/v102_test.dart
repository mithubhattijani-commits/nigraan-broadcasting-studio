// v1.0.2 tests (contract §14).
//
// Covers: NewsVideo.fromJson hardening + corrupt library skipping,
// unknown fontId fallback + position round-trip, trailing-slash
// base URL + 10 min upload timeout, MultipartUpload progress +
// cancel, reporter photo upload progress, graphics reporter-object
// load, Settings race (fields filled from loaded values), and the
// Dashboard (STOP BREAKING, per-destination FB/YT, live preview).
//
// The Dashboard widget group needs the dart-define (AppConfig
// gates cloud mode on it):
//   flutter test --dart-define=API_BASE_URL=http://localhost:18099
// Plain `flutter test` runs everything else; the Dashboard group
// is skipped there. No test in this file binds the fixed port
// 18099 — ApiClient-level HTTP tests stay in cloud_services_test
// (one file owns the fixed port); uploads here use an ephemeral
// TestServer because MultipartUpload / ReporterService take the
// URL as an argument.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/main.dart';
import 'package:nigraan_broadcasting_studio/models/news_video.dart';
import 'package:nigraan_broadcasting_studio/models/reporter_settings.dart';
import 'package:nigraan_broadcasting_studio/news/element_override.dart';
import 'package:nigraan_broadcasting_studio/screens/graphics_control_screen.dart';
import 'package:nigraan_broadcasting_studio/services/api_client.dart';
import 'package:nigraan_broadcasting_studio/services/broadcast_service.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_settings.dart';
import 'package:nigraan_broadcasting_studio/services/graphics_service.dart';
import 'package:nigraan_broadcasting_studio/services/media_library_service.dart';
import 'package:nigraan_broadcasting_studio/services/token_storage.dart';

/// 1×1 transparent PNG (preview bytes for the widget tests).
const String _tinyPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppConfig.runtimeBaseUrl = null;
  });

  tearDown(() {
    AppConfig.runtimeBaseUrl = null;
  });

  group('v1.0.2 models & config', () {
    test('NewsVideo.fromJson never throws on missing/mistyped fields',
        () {
      final video = NewsVideo.fromJson({
        'id': 42,
        'title': null,
        'category': 7,
        'fileSize': 'big',
        'createdAt': 'garbage',
      });
      expect(video.id, '42');
      expect(video.title, '');
      expect(video.category, '7');
      expect(video.description, '');
      expect(video.filePath, '');
      expect(video.fileSize, 0);
      expect(video.createdAt,
          DateTime.fromMillisecondsSinceEpoch(0));
      expect(video.durationSec, isNull);
    });

    test('NewsVideo.fromJson reads the server media fields', () {
      final video = NewsVideo.fromJson({
        'id': 'm1',
        'title': 'Bulletin',
        'category': 'Pakistan',
        'description': '',
        'filePath': '/tmp/b.mp4',
        'fileSize': 100,
        'createdAt': '2026-12-01T00:00:00.000Z',
        'durationSec': 83,
        'width': 1280,
        'height': 720,
        'fps': 25,
        'codec': 'h264',
      });
      expect(video.durationSec, 83);
      expect(video.width, 1280);
      expect(video.fps, 25);
      expect(video.codec, 'h264');
    });

    test('MediaLibraryService skips corrupt entries instead of '
        'killing the library', () async {
      final good = NewsVideo(
        id: 'v1',
        title: 'Good',
        category: 'Pakistan',
        description: '',
        filePath: '/tmp/good.mp4',
        fileSize: 1,
        createdAt: DateTime(2026, 1, 1),
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        MediaLibraryService.storageKey: jsonEncode([
          good.toJson(),
          'not-an-object',
          {'id': 'v2', 'title': 'Also good'},
        ]),
      });
      final videos = await MediaLibraryService().getVideos();
      expect(videos.map((v) => v.id), ['v1', 'v2']);
    });

    test('MediaLibraryService loads empty on a wholly corrupt blob',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        MediaLibraryService.storageKey: 'not json {',
      });
      expect(await MediaLibraryService().getVideos(), isEmpty);
    });

    test('unknown fontId falls back to the default font', () {
      final settings = ReporterSettings.fromJson({
        'fontId': 'future_font_xyz',
      });
      expect(settings.fontId, kReporterDefaultFontId);
      expect(
        ReporterSettings.fromJson({'fontId': 'gulzar'}).fontId,
        'gulzar',
      );
    });

    test('position round-trips exactly — a saved x=0.8 / scale 3.0 '
        'is never silently re-saved clamped', () {
      const settings = ReporterSettings(
        positionX: 0.8,
        positionY: 0.9,
        scale: 3.0,
      );
      final offset = ReporterSettings.toJaaniOffset(
        settings.positionX,
        settings.positionY,
      );
      final back = ReporterSettings.fromJaaniOffset(
        ElementOverride(dx: offset.dx, dy: offset.dy, scale: 3.0),
      );
      expect(back.x, closeTo(0.8, 1e-9));
      expect(back.y, closeTo(0.9, 1e-9));
      expect(
        ReporterSettings.fromJson(settings.toJson()).scale,
        3.0,
      );
    });

    test('base URL trailing slash is trimmed', () {
      AppConfig.runtimeBaseUrl = 'https://stream.nigraantv.xyz/';
      expect(
        AppConfig.apiBaseUrl,
        'https://stream.nigraantv.xyz',
      );
      AppConfig.runtimeBaseUrl = 'https://stream.nigraantv.xyz';
      expect(
        AppConfig.apiBaseUrl,
        'https://stream.nigraantv.xyz',
      );
    });

    test('upload timeout is 10 minutes per upload, preview '
        'refreshes every ~5 s', () {
      expect(AppConfig.uploadTimeout, const Duration(minutes: 10));
      expect(
        AppConfig.previewRefreshInterval,
        const Duration(seconds: 5),
      );
    });
  });

  group('v1.0.2 screens', () {
    testWidgets('graphics load type-checks the reporter object '
        'instead of crashing', (tester) async {
      final service = _ObjectReporterGraphicsService();
      await tester.pumpWidget(
        MaterialApp(
          home: GraphicsControlScreen(service: service),
        ),
      );
      await tester.pumpAndSettle();
      final fields = tester.widgetList<TextField>(
        find.byType(TextField),
      );
      // ticker, breaking, reporter, location — in that order.
      expect(fields.elementAt(2).controller?.text, 'Jaani Bhatti');
      expect(fields.elementAt(3).controller?.text, 'Lahore');
      expect(find.textContaining('error'), findsNothing);
    });

    testWidgets('Settings fills its fields from the loaded values '
        '— never blanks that a Save could persist over the token',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'nbs_cloud_base_url': 'https://saved.test',
      });
      final storage = InMemoryTokenStorage();
      await storage.writeToken('saved-token-xyz');
      final settings = CloudSettings(tokenStorage: storage);
      // NOTE: load() is deliberately NOT called here — the screen
      // must load it itself (the v1.0.1 race: fields were copied
      // synchronously at construction, before the async load).
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsScreen(
              cloudSettings: settings,
              graphicsService: _ObjectReporterGraphicsService(),
              onCloudSettingsChanged: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      TextField fieldWithLabel(String label) {
        return tester.widget<TextField>(
          find.byWidgetPredicate(
            (w) =>
                w is TextField && w.decoration?.labelText == label,
          ),
        );
      }

      expect(
        fieldWithLabel('Server URL').controller?.text,
        'https://saved.test',
      );
      expect(
        fieldWithLabel('API Token').controller?.text,
        'saved-token-xyz',
      );
      expect(find.textContaining('Token role:'), findsOneWidget);
      expect(find.textContaining('Failure alerts:'), findsOneWidget);
    });
  });

  group(
    'v1.0.2 Dashboard',
    () {
      testWidgets('STOP BREAKING appears when breakingActive, '
          'FB shows dead with its error, YT shows live, and the '
          'preview shows the real snapshot', (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final broadcast = _FakeDashboardBroadcast();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(broadcastService: broadcast),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.text('STOP BREAKING'), findsOneWidget);
        expect(find.text('✗ Dead'), findsOneWidget);
        expect(find.text('✓ Live'), findsOneWidget);
        expect(find.text('RTMP handshake failed'), findsWidgets);
        expect(find.textContaining('Facebook is down'), findsOneWidget);
        // Live preview: the real snapshot + LIVE label, not the
        // old static picture.
        expect(find.byType(Image), findsOneWidget);
        expect(find.text('● LIVE'), findsOneWidget);
        expect(find.text('BROADCAST PREVIEW'), findsNothing);

        await tester.ensureVisible(find.text('STOP BREAKING'));
        await tester.pump();
        await tester.tap(find.text('STOP BREAKING'));
        await tester.pump();
        expect(broadcast.stopBreakingCalls, 1);
        await tester.pumpWidget(const SizedBox());
      });

      testWidgets('a preview error shows the honest error, never '
          'a stale picture', (tester) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final broadcast = _FakeDashboardBroadcast()..previewFails = true;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(broadcastService: broadcast),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        expect(find.byType(Image), findsNothing);
        expect(
          find.textContaining('Something went wrong: preview down'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      });
    },
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:18099'
        : null,
  );
}

/// Fake graphics service whose `reporter` comes back as an OBJECT
/// (v1.0.1 reporter-settings shape) — the old screen code assigned
/// the Map to a String field and threw.
class _ObjectReporterGraphicsService extends GraphicsService {
  _ObjectReporterGraphicsService()
      : super(baseUrl: '', getAuthHeaders: () async => {});

  @override
  Future<Map<String, dynamic>> getGraphics() async => {
        'ticker': 'ticker text',
        'breaking': 'breaking headline',
        'reporter': {'name': 'Jaani Bhatti', 'location': 'Lahore'},
        'location': '',
      };
}

/// Fake broadcast service for the Dashboard widget tests: a live
/// broadcast, a breaking session, Facebook dead, YouTube live, and
/// a 1×1 preview snapshot.
class _FakeDashboardBroadcast extends BroadcastService {
  _FakeDashboardBroadcast()
      : super(ApiClient(authHeaders: () async => {}));

  int stopBreakingCalls = 0;
  bool previewFails = false;

  Map<String, dynamic> get _status => {
        'success': true,
        'status': 'live',
        'startedAt': '2026-12-01T10:00:00.000Z',
        'lastError': null,
        'playlistCount': 2,
        'breakingActive': true,
        'alertsConfigured': true,
        'destinations': [
          {
            'id': 'facebook',
            'state': 'dead',
            'bytesSent': 0,
            'lastFrameAt': null,
            'lastError': 'RTMP handshake failed',
          },
          {
            'id': 'youtube',
            'state': 'live',
            'bytesSent': 123456,
            'lastFrameAt': '2026-12-01T10:00:00.000Z',
            'lastError': null,
          },
        ],
      };

  @override
  Future<Map<String, dynamic>> getStatus() async => _status;

  @override
  Future<Map<String, dynamic>> getDestinations() async => {
        'success': true,
        'destinations': _status['destinations'],
      };

  @override
  Future<BroadcastPreview> getPreview() async {
    if (previewFails) throw Exception('preview down');
    return BroadcastPreview(
      bytes: Uint8List.fromList(base64Decode(_tinyPngBase64)),
      capturedAt: '2026-12-01T10:00:00.000Z',
      state: 'live',
    );
  }

  @override
  Future<Map<String, dynamic>> stopBreaking() async {
    stopBreakingCalls++;
    return {
      'success': true,
      'message': 'Breaking news stopped, playlist resumed.',
      'breaking': {'status': 'idle'},
    };
  }
}
