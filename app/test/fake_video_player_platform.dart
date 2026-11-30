// Fake video_player platform for engine tests.
//
// The real video_player talks to native code through method channels, so
// in flutter_test playback can never start. This fake implements the
// VideoPlayerPlatform contract in memory: a fake video is 10 seconds
// long, its position advances 100ms per getPosition() poll while playing
// (matching the controller's 100ms position timer), and tests drive
// completion explicitly with complete().
import 'dart:async';
import 'dart:ui' as ui;

import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class FakeVideoPlayerPlatform extends VideoPlayerPlatform {
  int _nextId = 1;
  final Map<int, _FakePlayer> _players = {};

  /// Emit a completed event for the given player.
  void complete(int playerId) {
    _players[playerId]?.complete();
  }

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async {
    return _createPlayer();
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    return _createPlayer();
  }

  int _createPlayer() {
    final id = _nextId++;
    _players[id] = _FakePlayer();
    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    final player = _players[playerId];
    if (player == null) return const Stream<VideoEvent>.empty();
    return player.events;
  }

  @override
  Future<void> dispose(int playerId) async {
    await _players.remove(playerId)?.dispose();
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    _players[playerId]?.play();
  }

  @override
  Future<void> pause(int playerId) async {
    _players[playerId]?.pause();
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    _players[playerId]?.seekTo(position);
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async {
    return _players[playerId]?.position ?? Duration.zero;
  }

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setAllowBackgroundPlayback(
    bool allowBackgroundPlayback,
  ) async {}

  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    int playerId,
    bool prevent,
  ) async {}
}

class _FakePlayer {
  static const Duration fakeDuration = Duration(seconds: 10);

  // Async broadcast (default): events are delivered via microtasks.
  // A sync controller cannot be used here — the VideoPlayerController
  // reacts to the initialized event by calling platform methods that
  // emit further events, and re-entrant add() on a sync controller
  // throws "Cannot fire new event".
  final StreamController<VideoEvent> _events =
      StreamController<VideoEvent>.broadcast();

  Duration _position = Duration.zero;
  bool _playing = false;

  Stream<VideoEvent> get events {
    // The controller waits for exactly one initialized event.
    _events.onListen = () {
      scheduleMicrotask(() {
        if (!_events.isClosed) {
          _events.add(
            VideoEvent(
              eventType: VideoEventType.initialized,
              duration: fakeDuration,
              size: const ui.Size(640, 360),
            ),
          );
        }
      });
    };
    return _events.stream;
  }

  /// Position advances 100ms per poll while playing (the controller
  /// polls getPosition() every 100ms while playing).
  Duration get position {
    if (_playing) {
      _position += const Duration(milliseconds: 100);
      if (_position > fakeDuration) _position = fakeDuration;
    }
    return _position;
  }

  void play() {
    _playing = true;
    if (!_events.isClosed) {
      _events.add(
        VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate,
          isPlaying: true,
        ),
      );
    }
  }

  void pause() {
    _playing = false;
    if (!_events.isClosed) {
      _events.add(
        VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate,
          isPlaying: false,
        ),
      );
    }
  }

  void seekTo(Duration position) {
    if (position > fakeDuration) {
      _position = fakeDuration;
    } else if (position < Duration.zero) {
      _position = Duration.zero;
    } else {
      _position = position;
    }
  }

  void complete() {
    _playing = false;
    if (!_events.isClosed) {
      _events.add(
        VideoEvent(eventType: VideoEventType.completed),
      );
    }
  }

  Future<void> dispose() async {
    await _events.close();
  }
}
