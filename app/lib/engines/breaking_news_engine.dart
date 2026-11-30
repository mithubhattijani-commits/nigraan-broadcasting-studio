import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import '../models/news_video.dart';
import 'playlist_engine.dart';

enum BreakingStatus {
  idle,
  playingIntro,
  playingNews,
  completed,
  error,
}

class BreakingNewsEngine extends ChangeNotifier {
  final PlaylistEngine playlistEngine;

  BreakingNewsEngine({
    required this.playlistEngine,
  });

  VideoPlayerController? _breakingController;

  BreakingStatus _status = BreakingStatus.idle;

  NewsVideo? _breakingVideo;

  String? _introPath;
  String? _error;

  int _repeatCount = 1;
  int _currentRepeat = 0;

  bool _isProcessing = false;
  bool _isRestoring = false;
  bool _disposed = false;

  int? _savedPlaylistIndex;
  Duration _savedPlaylistPosition = Duration.zero;
  bool _wasPlaylistPlaying = false;

  BreakingStatus get status => _status;

  NewsVideo? get breakingVideo => _breakingVideo;

  VideoPlayerController? get controller => _breakingController;

  String? get error => _error;

  int get repeatCount => _repeatCount;

  int get currentRepeat => _currentRepeat;

  bool get isActive =>
      _status == BreakingStatus.playingIntro ||
      _status == BreakingStatus.playingNews;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // Start breaking news.
  Future<void> startBreakingNews({
    required NewsVideo video,
    String? introVideoPath,
    int repeat = 1,
  }) async {
    if (_disposed) return;

    if (_isProcessing || isActive) {
      _error = 'Another breaking news session is already active.';
      _notify();
      return;
    }

    if (repeat < 1 || repeat > 10) {
      _error = 'Repeat count must be between 1 and 10.';
      _notify();
      return;
    }

    if (video.filePath.isEmpty ||
        !File(video.filePath).existsSync()) {
      _status = BreakingStatus.error;
      _error = 'Breaking news video file not found.';
      _notify();
      return;
    }

    _isProcessing = true;

    _breakingVideo = video;
    _introPath = introVideoPath;
    _repeatCount = repeat;
    _currentRepeat = 0;
    _error = null;

    try {
      // Save normal playlist playback position.
      final normalController = playlistEngine.controller;

      _savedPlaylistIndex = playlistEngine.currentIndex;
      _wasPlaylistPlaying = playlistEngine.isPlaying;

      if (normalController != null &&
          normalController.value.isInitialized) {
        _savedPlaylistPosition = normalController.value.position;
      } else {
        _savedPlaylistPosition = Duration.zero;
      }

      // Pause normal playlist.
      await playlistEngine.pause();

      if (_disposed) return;

      // Play intro first if supplied. The intro plays to completion and
      // the completion callback advances to the breaking video — do NOT
      // start the breaking video here, or the intro is cut off (its
      // controller is disposed by _playBreakingVideo's _playFile).
      final hasIntro = _introPath != null &&
          _introPath!.isNotEmpty &&
          File(_introPath!).existsSync();

      if (hasIntro) {
        _status = BreakingStatus.playingIntro;
        _notify();

        await _playFile(_introPath!);
      } else {
        if (_disposed) return;

        // No intro — play the breaking news video directly.
        await _playBreakingVideo();
      }
    } catch (e) {
      _status = BreakingStatus.error;
      _error = 'Breaking news failed: $e';
      _notify();
      // A failed start must not leave the normal playlist paused.
      await _restoreNormalPlaylist();
    } finally {
      _isProcessing = false;
    }
  }

  Future<void> _playBreakingVideo() async {
    if (_disposed || _breakingVideo == null) return;

    _status = BreakingStatus.playingNews;
    _currentRepeat++;

    _notify();

    await _playFile(_breakingVideo!.filePath);
  }

  Future<void> _playFile(String path) async {
    if (_disposed) return;

    final old = _breakingController;
    _breakingController = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      await old.dispose();
    }

    if (_disposed) return;

    final newController =
        VideoPlayerController.file(File(path));

    _breakingController = newController;

    try {
      await newController.initialize();

      if (_disposed || _breakingController != newController) {
        await _safeDispose(newController);
        return;
      }

      newController.addListener(_handleVideoUpdate);

      await newController.play();
      _notify();
    } catch (e) {
      if (_breakingController == newController) {
        newController.removeListener(_handleVideoUpdate);
        _breakingController = null;
      }

      await _safeDispose(newController);

      throw Exception('Unable to play media: $e');
    }
  }

  // Dispose tolerating a concurrent Stop (the controller may already
  // have been disposed by finishBreakingNews mid-initialization).
  Future<void> _safeDispose(VideoPlayerController controller) async {
    try {
      await controller.dispose();
    } catch (_) {
      // Already disposed — ignore.
    }
  }

  void _handleVideoUpdate() {
    if (_disposed) return;

    final active = _breakingController;

    if (active == null || !active.value.isInitialized) {
      return;
    }

    if (active.value.hasError) {
      _status = BreakingStatus.error;
      _error =
          active.value.errorDescription ?? 'Playback error.';
      _notify();
      _restoreNormalPlaylist();
      return;
    }

    if (active.value.isCompleted && !_isProcessing) {
      _continueBreakingSequence();
    }
  }

  Future<void> _continueBreakingSequence() async {
    if (_disposed || _isProcessing) return;

    _isProcessing = true;

    try {
      if (_status == BreakingStatus.playingIntro) {
        await _playBreakingVideo();
      } else if (_status == BreakingStatus.playingNews) {
        if (_currentRepeat < _repeatCount) {
          await _playBreakingVideo();
        } else {
          await finishBreakingNews();
        }
      }
    } catch (e) {
      _status = BreakingStatus.error;
      _error = 'Breaking sequence error: $e';
      _notify();
      await _restoreNormalPlaylist();
    } finally {
      _isProcessing = false;
    }
  }

  // Stop breaking news and resume normal playlist.
  Future<void> finishBreakingNews() async {
    if (_disposed) return;

    await _disposeBreakingPlayer();

    _status = BreakingStatus.completed;
    _notify();

    await _restoreNormalPlaylist();
  }

  Future<void> _restoreNormalPlaylist() async {
    if (_disposed || _isRestoring) return;

    // Guard against concurrent restores (e.g. Stop pressed while a
    // sequence is mid-flight) — a restore already in progress finishes
    // the job; a second one would restart the playlist a second time.
    _isRestoring = true;

    try {
      final savedIndex = _savedPlaylistIndex;
      final savedPosition = _savedPlaylistPosition;
      final shouldResume = _wasPlaylistPlaying;

      await _disposeBreakingPlayer();

      if (savedIndex != null &&
          savedIndex >= 0 &&
          savedIndex < playlistEngine.queue.length) {
        await playlistEngine.playAt(savedIndex);

        final normalController = playlistEngine.controller;

        if (normalController != null &&
            normalController.value.isInitialized) {
          final duration = normalController.value.duration;

          final safePosition = savedPosition > duration
              ? duration
              : savedPosition;

          await normalController.seekTo(safePosition);

          if (shouldResume) {
            await playlistEngine.resume();
          } else {
            await playlistEngine.pause();
          }
        }
      }

      _breakingVideo = null;
      _savedPlaylistIndex = null;
      _savedPlaylistPosition = Duration.zero;
      _wasPlaylistPlaying = false;

      _notify();
    } finally {
      _isRestoring = false;
    }
  }

  Future<void> _disposeBreakingPlayer() async {
    final old = _breakingController;
    _breakingController = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      await old.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;

    final old = _breakingController;
    _breakingController = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      old.dispose();
    }

    super.dispose();
  }
}
