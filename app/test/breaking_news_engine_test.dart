// Phase 4 tests — BreakingNewsEngine scenarios.
//
// Playback runs against FakeVideoPlayerPlatform (in-memory video
// platform): a fake video is 10s long and its position advances 100ms
// per timer poll while playing. Tests drive completion explicitly.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/engines/breaking_news_engine.dart';
import 'package:nigraan_broadcasting_studio/engines/playlist_engine.dart';
import 'package:nigraan_broadcasting_studio/models/news_video.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'fake_video_player_platform.dart';

NewsVideo _video(String id, String path) => NewsVideo(
      id: id,
      title: 'Video $id',
      category: 'Pakistan',
      description: '',
      filePath: path,
      fileSize: 1024,
      createdAt: DateTime(2026, 1, 1),
    );

void main() {
  late FakeVideoPlayerPlatform fake;
  late Directory tmp;
  late PlaylistEngine playlist;
  late BreakingNewsEngine breaking;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    fake = FakeVideoPlayerPlatform();
    VideoPlayerPlatform.instance = fake;
    tmp = await Directory.systemTemp.createTemp('breaking_test_');
    playlist = PlaylistEngine();
    breaking = BreakingNewsEngine(playlistEngine: playlist);
  });

  tearDown(() async {
    breaking.dispose();
    playlist.dispose();
    await tmp.delete(recursive: true);
  });

  Future<String> makeFile(String name) async {
    final file = File('${tmp.path}/$name');
    await file.writeAsString('fake video bytes');
    return file.path;
  }

  // Let real time pass so timers, stream events and async engine
  // steps can run. (testWidgets fake time hangs VideoPlayerController
  // initialization, so these are plain test() with real async.)
  Future<void> settle([int ms = 300]) async {
    await Future<void>.delayed(Duration(milliseconds: ms));
  }

  Future<void> startPlaylist() async {
    final p1 = await makeFile('p1.mp4');
    final p2 = await makeFile('p2.mp4');
    await playlist.addVideos([_video('p1', p1), _video('p2', p2)]);
    await settle();
    expect(playlist.isPlaying, isTrue);
    expect(playlist.currentIndex, 0);
  }

  test('interrupt a playing playlist, then resume it', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 1,
    );
    await settle();

    // Playlist is paused, breaking is playing.
    expect(playlist.isPlaying, isFalse);
    expect(breaking.isActive, isTrue);
    expect(breaking.status, BreakingStatus.playingNews);
    expect(breaking.currentRepeat, 1);

    // Breaking video finishes -> playlist resumes.
    fake.complete(breaking.controller!.playerId);
    await settle();

    expect(breaking.status, BreakingStatus.completed);
    expect(breaking.isActive, isFalse);
    expect(playlist.currentIndex, 0);
    expect(playlist.currentVideo?.id, 'p1');
    expect(playlist.isPlaying, isTrue);
  });

  test('playlist resumes at the same video and timestamp', () async {
    await startPlaylist();
    // Let the playlist play ~0.5s so the saved position is non-zero.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final savedPosition =
        playlist.controller!.value.position;
    expect(savedPosition, greaterThan(Duration.zero));

    final newsPath = await makeFile('news.mp4');
    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 1,
    );
    await settle();

    fake.complete(breaking.controller!.playerId);
    await settle();

    expect(playlist.currentIndex, 0);
    expect(playlist.isPlaying, isTrue);
    final restoredPosition =
        playlist.controller!.value.position;
    // Restored to the saved position, then playback kept advancing.
    expect(restoredPosition, greaterThanOrEqualTo(savedPosition));
    expect(
      restoredPosition,
      lessThanOrEqualTo(savedPosition + const Duration(seconds: 2)),
    );
  });

  test('intro plays first, then the breaking video', () async {
    await startPlaylist();
    final introPath = await makeFile('intro.mp4');
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      introVideoPath: introPath,
      repeat: 1,
    );
    await settle();

    // Intro is playing; the news has NOT started yet (repeat 0).
    expect(breaking.status, BreakingStatus.playingIntro);
    expect(breaking.currentRepeat, 0);
    expect(breaking.isActive, isTrue);
    expect(playlist.isPlaying, isFalse);

    // Intro finishes -> news starts.
    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.status, BreakingStatus.playingNews);
    expect(breaking.currentRepeat, 1);

    // News finishes -> playlist resumes.
    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.status, BreakingStatus.completed);
    expect(playlist.currentIndex, 0);
    expect(playlist.isPlaying, isTrue);
  });

  test('breaking video repeats the selected number of times', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 3,
    );
    await settle();
    expect(breaking.currentRepeat, 1);

    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.currentRepeat, 2);
    expect(breaking.status, BreakingStatus.playingNews);

    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.currentRepeat, 3);

    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.status, BreakingStatus.completed);
    expect(playlist.isPlaying, isTrue);
  });

  test('interruption while paused keeps the playlist paused', () async {
    await startPlaylist();
    await playlist.pause();
    expect(playlist.isPlaying, isFalse);

    final newsPath = await makeFile('news.mp4');
    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 1,
    );
    await settle();

    fake.complete(breaking.controller!.playerId);
    await settle();

    expect(breaking.status, BreakingStatus.completed);
    expect(playlist.currentIndex, 0);
    expect(playlist.isPlaying, isFalse);
  });

  test('missing intro file is skipped, breaking still plays', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      introVideoPath: '${tmp.path}/no-such-intro.mp4',
      repeat: 1,
    );
    await settle();

    // No intro to play: straight to the news (not an error).
    expect(breaking.status, BreakingStatus.playingNews);
    expect(breaking.currentRepeat, 1);
    expect(breaking.error, isNull);
  });

  test('missing breaking video file errors, playlist untouched', () async {
    await startPlaylist();

    await breaking.startBreakingNews(
      video: _video('gone', '${tmp.path}/gone.mp4'),
      repeat: 1,
    );
    await settle();

    expect(breaking.status, BreakingStatus.error);
    expect(breaking.error, contains('not found'));
    expect(breaking.isActive, isFalse);
    // Playlist was never paused and its position is unchanged.
    expect(playlist.currentIndex, 0);
    expect(playlist.isPlaying, isTrue);
  });

  test('manual stop restores the playlist', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 5,
    );
    await settle();
    expect(breaking.isActive, isTrue);

    await breaking.finishBreakingNews();
    await settle();

    expect(breaking.status, BreakingStatus.completed);
    expect(breaking.isActive, isFalse);
    expect(playlist.currentIndex, 0);
    expect(playlist.isPlaying, isTrue);
  });

  test('no simultaneous breaking sessions', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');
    final news = _video('news', newsPath);

    final first = breaking.startBreakingNews(video: news, repeat: 1);
    final second = breaking.startBreakingNews(video: news, repeat: 1);
    await second;
    expect(breaking.error, contains('already active'));

    await first;
    await settle();
    // The first session is the one that is actually playing.
    expect(breaking.status, BreakingStatus.playingNews);
    expect(breaking.currentRepeat, 1);
  });

  test('duplicate completion advances the sequence only once', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 2,
    );
    await settle();
    expect(breaking.currentRepeat, 1);

    // Two completion events for the same playback must not start
    // two overlapping sequences.
    final playerId = breaking.controller!.playerId;
    fake.complete(playerId);
    fake.complete(playerId);
    await settle();

    expect(breaking.currentRepeat, 2);
    expect(breaking.status, BreakingStatus.playingNews);

    fake.complete(breaking.controller!.playerId);
    await settle();
    expect(breaking.status, BreakingStatus.completed);
    expect(playlist.isPlaying, isTrue);
  });

  test('repeat count outside 1-10 is rejected', () async {
    await startPlaylist();
    final newsPath = await makeFile('news.mp4');

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 0,
    );
    expect(breaking.error, contains('between 1 and 10'));
    expect(breaking.isActive, isFalse);

    await breaking.startBreakingNews(
      video: _video('news', newsPath),
      repeat: 11,
    );
    expect(breaking.error, contains('between 1 and 10'));
    expect(playlist.isPlaying, isTrue);
  });
}
