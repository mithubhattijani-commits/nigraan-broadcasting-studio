// v1.0.1 tests — breaking-news cloud mode (contract §10,
// breaking_cloud_test.dart).
//
// The engine's cloud path is tested with fakes (a fake
// BroadcastService + a fake GraphicsService) — no live server, no
// fixed port. That matters: `TestWidgetsFlutterBinding` (needed
// for the fake video platform) installs flutter_test's HTTP
// override, under which every real HTTP request answers 400 —
// so no HTTP can run in this file at all. The HTTP-level breaking
// tests live in cloud_services_test.dart (which owns the one
// fixed-port server), and the headline PUT is covered in
// graphics_service_test.dart.
//
// The cloud group needs the dart-define (AppConfig.isConfigured
// gates cloud mode, contract §3.6), so it is skipped on a plain
// `flutter test` run:
//   flutter test --dart-define=API_BASE_URL=http://localhost:18099
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/engines/breaking_news_engine.dart';
import 'package:nigraan_broadcasting_studio/engines/playlist_engine.dart';
import 'package:nigraan_broadcasting_studio/models/news_video.dart';
import 'package:nigraan_broadcasting_studio/services/api_client.dart';
import 'package:nigraan_broadcasting_studio/services/broadcast_service.dart';
import 'package:nigraan_broadcasting_studio/services/graphics_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'fake_video_player_platform.dart';

NewsVideo _video(String id, String path, {String? cloudMediaId}) =>
    NewsVideo(
      id: id,
      title: 'Video $id',
      category: 'Breaking News',
      description: '',
      filePath: path,
      cloudMediaId: cloudMediaId,
      fileSize: 1024,
      createdAt: DateTime(2026, 1, 1),
    );

/// Fake cloud breaking service: records calls, never touches the
/// network. `breakingActive` flips false to simulate the server
/// finishing the breaking session.
class FakeBroadcastService extends BroadcastService {
  FakeBroadcastService()
      : super(ApiClient(authHeaders: () async => {}));

  final List<Map<String, dynamic>> startCalls = [];
  int stopCalls = 0;
  int statusCalls = 0;
  bool breakingActive = false;

  /// When true, getBreakingStatus throws (simulates a dead server).
  bool failStatusCalls = false;

  /// Resume point the server reports after a stop (contract §7).
  Map<String, dynamic>? resumePosition;

  @override
  Future<Map<String, dynamic>> startBreaking({
    required List<String> mediaIds,
    String? introMediaId,
    int repeat = 1,
  }) async {
    startCalls.add({
      'mediaIds': mediaIds,
      'introMediaId': introMediaId,
      'repeat': repeat,
    });
    breakingActive = true;
    return {
      'success': true,
      'message': 'Breaking news started.',
      'breaking': {'status': 'playing'},
    };
  }

  @override
  Future<Map<String, dynamic>> stopBreaking() async {
    stopCalls++;
    breakingActive = false;
    return {
      'success': true,
      'message': 'Breaking news stopped, playlist resumed.',
      'breaking': {'status': 'idle'},
    };
  }

  @override
  Future<Map<String, dynamic>> getBreakingStatus() async {
    statusCalls++;
    if (failStatusCalls) throw Exception('server down');
    return {
      'success': true,
      'breaking': {
        'active': breakingActive,
        'status': breakingActive ? 'playing' : 'idle',
        'mediaIds': breakingActive ? ['media-news'] : [],
        'introMediaId': null,
        'repeat': 1,
        'currentRepeat': breakingActive ? 1 : 0,
        'startedAt': null,
        if (resumePosition != null) 'resumePosition': resumePosition,
      },
    };
  }
}

/// Fake graphics service: records the breaking headline instead of
/// PUTing it (no HTTP in this file — see the header note).
class FakeGraphicsService extends GraphicsService {
  FakeGraphicsService()
      : super(baseUrl: '', getAuthHeaders: () async => {});

  final List<String> headlines = [];

  @override
  Future<void> setBreakingHeadline(String headline) async {
    headlines.add(headline);
  }
}

void main() {
  group(
    'BreakingNewsEngine cloud mode',
    () {
      late FakeVideoPlayerPlatform fake;
      late Directory tmp;
      late PlaylistEngine playlist;
      late FakeGraphicsService graphics;
      late FakeBroadcastService broadcast;

      setUp(() async {
        TestWidgetsFlutterBinding.ensureInitialized();
        SharedPreferences.setMockInitialValues({});
        fake = FakeVideoPlayerPlatform();
        VideoPlayerPlatform.instance = fake;
        tmp = await Directory.systemTemp.createTemp('breaking_cloud_');
        playlist = PlaylistEngine();
        graphics = FakeGraphicsService();
        broadcast = FakeBroadcastService();
      });

      tearDown(() async {
        playlist.dispose();
        await tmp.delete(recursive: true);
      });

      Future<String> makeFile(String name) async {
        final file = File('${tmp.path}/$name');
        await file.writeAsString('fake video bytes');
        return file.path;
      }

      Future<void> settle([int ms = 300]) async {
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<void> startPlaylist() async {
        final p1 = await makeFile('p1.mp4');
        final p2 = await makeFile('p2.mp4');
        await playlist.addVideos([_video('p1', p1), _video('p2', p2)]);
        await settle();
        expect(playlist.isPlaying, isTrue);
      }

      BreakingNewsEngine makeEngine({
        String? Function(String localPath)? introCloudMediaId,
        int maxConsecutivePollFailures = 6,
        int maxPollAttempts = 180,
      }) {
        return BreakingNewsEngine(
          playlistEngine: playlist,
          broadcastService: broadcast,
          graphicsService: graphics,
          introCloudMediaId: introCloudMediaId,
          cloudPollInterval: const Duration(milliseconds: 50),
          maxConsecutivePollFailures: maxConsecutivePollFailures,
          maxPollAttempts: maxPollAttempts,
        );
      }

      test('a video with no cloudMediaId is refused with the exact '
          'contract string', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath),
          repeat: 1,
        );
        await settle();

        expect(engine.status, BreakingStatus.error);
        expect(
          engine.error,
          BreakingNewsEngine.cloudVideoRequiredMessage,
        );
        expect(broadcast.startCalls, isEmpty);
        expect(graphics.headlines, isEmpty);
        // The local playlist was never paused.
        expect(playlist.isPlaying, isTrue);
        engine.dispose();
      });

      test('cloud start pauses the playlist, sets the headline and '
          'POSTs the exact §3.2 body', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 2,
        );
        await settle();

        expect(engine.status, BreakingStatus.playingNews);
        expect(engine.isCloudActive, isTrue);
        expect(playlist.isPlaying, isFalse);
        // 1. Headline set first (breaking = video title).
        expect(graphics.headlines, ['Video news']);
        // 2. Breaking start with mediaIds + null intro + repeat.
        expect(broadcast.startCalls, hasLength(1));
        expect(broadcast.startCalls.single['mediaIds'], ['media-news']);
        expect(broadcast.startCalls.single['introMediaId'], isNull);
        expect(broadcast.startCalls.single['repeat'], 2);
        await engine.finishBreakingNews();
        engine.dispose();
      });

      test('the intro cloud id is sent when the intro was uploaded',
          () async {
        await startPlaylist();
        final engine = makeEngine(
          introCloudMediaId: (path) => 'media-intro',
        );
        final introPath = await makeFile('intro.mp4');
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          introVideoPath: introPath,
          repeat: 1,
        );
        await settle();

        expect(broadcast.startCalls.single['introMediaId'], 'media-intro');
        await engine.finishBreakingNews();
        engine.dispose();
      });

      test('when the server reports idle the session completes and '
          'the playlist resumes', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 1,
        );
        await settle();
        expect(engine.isActive, isTrue);

        // Server finishes breaking (active == false on next poll).
        broadcast.breakingActive = false;
        await settle(600);

        expect(engine.status, BreakingStatus.completed);
        expect(engine.isActive, isFalse);
        expect(broadcast.stopCalls, 1);
        expect(playlist.currentIndex, 0);
        expect(playlist.isPlaying, isTrue);
        engine.dispose();
      });

      test('manual stop in cloud mode calls stopBreaking and '
          'restores the playlist', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 5,
        );
        await settle();
        expect(engine.isActive, isTrue);

        await engine.finishBreakingNews();
        await settle();

        expect(broadcast.stopCalls, 1);
        expect(engine.status, BreakingStatus.completed);
        expect(playlist.isPlaying, isTrue);
        engine.dispose();
      });

      test('repeat outside 1-10 is refused locally before any HTTP '
          'call', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 0,
        );
        expect(engine.error, contains('between 1 and 10'));
        expect(broadcast.startCalls, isEmpty);
        expect(graphics.headlines, isEmpty);
        expect(playlist.isPlaying, isTrue);
        engine.dispose();
      });

      test('v1.0.2: dispose() stops the cloud session and restores '
          'the playlist — popping the screen never strands a live '
          'breaking session', () async {
        await startPlaylist();
        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 5,
        );
        await settle();
        expect(engine.isActive, isTrue);
        expect(playlist.isPlaying, isFalse);

        // Pop the screen: dispose WITHOUT finishBreakingNews.
        engine.dispose();
        await settle(600);

        expect(broadcast.stopCalls, 1);
        expect(engine.status, BreakingStatus.completed);
        expect(playlist.currentIndex, 0);
        expect(playlist.isPlaying, isTrue);
      });

      test('v1.0.2: the cloud poll gives up after repeated failures '
          'and surfaces an error instead of polling forever', () async {
        await startPlaylist();
        final engine = makeEngine(maxConsecutivePollFailures: 3);
        final newsPath = await makeFile('news.mp4');

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 5,
        );
        await settle();
        expect(engine.isActive, isTrue);

        // The server goes dark: every poll throws.
        broadcast.failStatusCalls = true;
        final callsBefore = broadcast.statusCalls;
        await settle(1500);

        expect(engine.error, contains('Dashboard'));
        // The loop stopped: no more polls after the error surfaced.
        final callsAtError = broadcast.statusCalls;
        expect(callsAtError, greaterThan(callsBefore));
        await settle(800);
        expect(broadcast.statusCalls, callsAtError);
        engine.dispose();
      });

      test('v1.0.2: after a stop the engine reports the resume '
          'point from the server', () async {
        // Playlist videos with cloud ids, so the label can resolve
        // the title.
        final p1 = await makeFile('p1.mp4');
        final p2 = await makeFile('p2.mp4');
        await playlist.addVideos([
          _video('p1', p1, cloudMediaId: 'media-p1'),
          _video('p2', p2, cloudMediaId: 'media-p2'),
        ]);
        await settle();
        expect(playlist.isPlaying, isTrue);

        final engine = makeEngine();
        final newsPath = await makeFile('news.mp4');
        broadcast.resumePosition = {
          'mediaId': 'media-p1',
          'offsetSec': 83,
        };

        await engine.startBreakingNews(
          video: _video('news', newsPath, cloudMediaId: 'media-news'),
          repeat: 1,
        );
        await settle();
        expect(engine.isActive, isTrue);

        await engine.finishBreakingNews();
        await settle();

        expect(engine.resumePosition?.mediaId, 'media-p1');
        expect(engine.resumePosition?.offsetSec, 83);
        expect(engine.resumeLabel, 'Resumes at Video p1 1:23');
        engine.dispose();
      });
    },
    // Cloud mode only engages when a server is configured.
    skip: !AppConfig.isConfigured
        ? 'Requires --dart-define=API_BASE_URL=http://localhost:18099'
        : null,
  );
}
