// Phase 3 tests — PlaylistEngine (single source of truth).
//
// Playback runs against FakeVideoPlayerPlatform (in-memory video
// platform): a fake video is 10s long and its position advances 100ms
// per timer poll while playing. Tests drive completion explicitly.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
  late PlaylistEngine engine;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    fake = FakeVideoPlayerPlatform();
    VideoPlayerPlatform.instance = fake;
    tmp = await Directory.systemTemp.createTemp('playlist_test_');
    engine = PlaylistEngine();
  });

  tearDown(() async {
    engine.dispose();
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

  test('initialize loads an empty playlist when nothing is saved', () async {
    await engine.initialize();
    expect(engine.queue, isEmpty);
    expect(engine.currentIndex, -1);
    expect(engine.currentVideo, isNull);
    expect(engine.isLoading, isFalse);
    expect(engine.error, isNull);
  });

  test('addVideo adds and auto-plays the first video', () async {
    final path = await makeFile('v1.mp4');
    final added = await engine.addVideo(_video('v1', path));
    await settle();

    expect(added, isTrue);
    expect(engine.queue.length, 1);
    expect(engine.currentVideo?.id, 'v1');
    expect(engine.currentIndex, 0);
    expect(engine.isPlaying, isTrue);
    expect(engine.error, isNull);
  });

  test('addVideo dedupes by id', () async {
    final path = await makeFile('v1.mp4');
    expect(await engine.addVideo(_video('v1', path)), isTrue);
    expect(await engine.addVideo(_video('v1', path)), isFalse);
    expect(engine.queue.length, 1);
  });

  test('addVideos adds many and skips duplicates', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    final added = await engine.addVideos([
      _video('v1', p1),
      _video('v2', p2),
      _video('v1', p1),
    ]);
    await settle();

    expect(added, 2);
    expect(engine.queue.length, 2);
    expect(engine.currentVideo?.id, 'v1');
  });

  test('playAt with a missing file sets an error, no crash', () async {
    final p1 = await makeFile('v1.mp4');
    await engine.addVideo(_video('v1', p1));
    await settle();

    await engine.playAt(0);
    // The file exists here, so this plays. Now try a missing file.
    await engine.addVideo(_video('gone', '${tmp.path}/gone.mp4'));
    await engine.playAt(1);

    expect(engine.error, contains('not found'));
    expect(engine.isPlaying, isFalse);
    expect(engine.currentIndex, 1);
  });

  test('next and previous move currentIndex, repeat wraps', () async {
    final paths = <String>[];
    for (final name in ['v1.mp4', 'v2.mp4', 'v3.mp4']) {
      paths.add(await makeFile(name));
    }
    await engine.addVideos([
      _video('v1', paths[0]),
      _video('v2', paths[1]),
      _video('v3', paths[2]),
    ]);
    await settle();
    expect(engine.currentIndex, 0);

    await engine.next();
    expect(engine.currentIndex, 1);
    await engine.next();
    expect(engine.currentIndex, 2);
    await engine.next(); // repeat on: wraps to 0
    expect(engine.currentIndex, 0);
    await engine.previous(); // repeat on: wraps to last
    expect(engine.currentIndex, 2);
    await engine.previous();
    expect(engine.currentIndex, 1);
  });

  test('togglePlayback pauses and resumes', () async {
    final path = await makeFile('v1.mp4');
    await engine.addVideo(_video('v1', path));
    await settle();
    expect(engine.isPlaying, isTrue);

    await engine.togglePlayback();
    expect(engine.isPlaying, isFalse);

    await engine.togglePlayback();
    expect(engine.isPlaying, isTrue);
  });

  test('reorder moves a video and fixes currentIndex', () async {
    final paths = <String>[];
    for (final name in ['v1.mp4', 'v2.mp4', 'v3.mp4']) {
      paths.add(await makeFile(name));
    }
    await engine.addVideos([
      _video('v1', paths[0]),
      _video('v2', paths[1]),
      _video('v3', paths[2]),
    ]);
    await engine.playAt(1); // v2 is current
    await settle();

    await engine.reorder(0, 3); // move v1 to the end
    expect(engine.queue.map((v) => v.id).toList(), ['v2', 'v3', 'v1']);
    expect(engine.currentIndex, 0);
    expect(engine.currentVideo?.id, 'v2');
  });

  test('removeAt advances when the current video is removed', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    await engine.addVideos([_video('v1', p1), _video('v2', p2)]);
    await settle();
    expect(engine.currentVideo?.id, 'v1');

    await engine.removeAt(0);
    await settle();

    expect(engine.queue.map((v) => v.id).toList(), ['v2']);
    expect(engine.currentVideo?.id, 'v2');
    expect(engine.isPlaying, isTrue);
  });

  test('setRepeat toggles playlist repeat', () async {
    expect(engine.repeatPlaylist, isTrue);
    engine.setRepeat(false);
    expect(engine.repeatPlaylist, isFalse);
    engine.setRepeat(true);
    expect(engine.repeatPlaylist, isTrue);
  });

  test('auto-advance moves to the next video on completion', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    await engine.addVideos([_video('v1', p1), _video('v2', p2)]);
    await settle();
    expect(engine.currentIndex, 0);

    fake.complete(engine.controller!.playerId);
    await settle();

    expect(engine.currentIndex, 1);
    expect(engine.currentVideo?.id, 'v2');
    expect(engine.isPlaying, isTrue);
  });

  test('repeat wraps to the first video at the end', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    await engine.addVideos([_video('v1', p1), _video('v2', p2)]);
    await engine.playAt(1);
    await settle();

    fake.complete(engine.controller!.playerId);
    await settle();

    expect(engine.currentIndex, 0);
    expect(engine.isPlaying, isTrue);
  });

  test('no repeat stops at the end of the playlist', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    engine.setRepeat(false);
    await engine.addVideos([_video('v1', p1), _video('v2', p2)]);
    await engine.playAt(1);
    await settle();

    fake.complete(engine.controller!.playerId);
    await settle();

    expect(engine.currentIndex, 1);
    expect(engine.isPlaying, isFalse);
  });

  test('playlist persists and reloads', () async {
    final p1 = await makeFile('v1.mp4');
    final p2 = await makeFile('v2.mp4');
    await engine.addVideos([_video('v1', p1), _video('v2', p2)]);

    final reloaded = PlaylistEngine();
    await reloaded.initialize();
    expect(reloaded.queue.map((v) => v.id).toList(), ['v1', 'v2']);
    reloaded.dispose();
  });
}
