import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import '../models/news_video.dart';
import '../services/playlist_service.dart';

class PlaylistEngine extends ChangeNotifier {
  final PlaylistService _storage = PlaylistService();

  final List<NewsVideo> _queue = [];

  VideoPlayerController? _controller;

  int _currentIndex = -1;

  bool _isLoading = false;
  bool _isPlaying = false;
  bool _repeatPlaylist = true;
  bool _isAdvancing = false;
  bool _disposed = false;

  String? _error;

  List<NewsVideo> get queue => List.unmodifiable(_queue);

  VideoPlayerController? get controller => _controller;

  int get currentIndex => _currentIndex;

  bool get isLoading => _isLoading;

  bool get isPlaying => _isPlaying;

  bool get repeatPlaylist => _repeatPlaylist;

  String? get error => _error;

  int get totalVideos => _queue.length;

  NewsVideo? get currentVideo {
    if (_currentIndex < 0 || _currentIndex >= _queue.length) {
      return null;
    }

    return _queue[_currentIndex];
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // Load previously saved playlist.
  Future<void> initialize() async {
    _isLoading = true;
    _notify();

    try {
      final saved = await _storage.getPlaylist();

      _queue
        ..clear()
        ..addAll(saved);

      _error = null;
    } catch (e) {
      _error = 'Playlist load failed: $e';
    }

    _isLoading = false;
    _notify();
  }

  // Save playlist.
  Future<void> save() async {
    try {
      await _storage.savePlaylist(_queue);
    } catch (e) {
      _error = 'Playlist save failed: $e';
      _notify();
    }
  }

  // Add one video.
  Future<bool> addVideo(NewsVideo video) async {
    final exists = _queue.any((item) => item.id == video.id);

    if (exists) return false;

    _queue.add(video);

    await save();
    _notify();

    if (_currentIndex == -1) {
      await playAt(0);
    }

    return true;
  }

  // Add multiple videos.
  Future<int> addVideos(List<NewsVideo> videos) async {
    int added = 0;

    for (final video in videos) {
      final exists = _queue.any((item) => item.id == video.id);

      if (!exists) {
        _queue.add(video);
        added++;
      }
    }

    if (added > 0) {
      await save();
      _notify();

      if (_currentIndex == -1 && _queue.isNotEmpty) {
        await playAt(0);
      }
    }

    return added;
  }

  // Play selected video.
  Future<void> playAt(int index) async {
    if (_disposed) return;

    if (index < 0 || index >= _queue.length) {
      _error = 'Invalid playlist position.';
      _notify();
      return;
    }

    final selectedVideo = _queue[index];

    if (selectedVideo.filePath.isEmpty ||
        !File(selectedVideo.filePath).existsSync()) {
      _error = 'Video file not found: ${selectedVideo.title}';
      _isPlaying = false;
      _isLoading = false;
      _currentIndex = index;
      _notify();
      return;
    }

    _isLoading = true;
    _error = null;
    _notify();

    final oldController = _controller;
    _controller = null;

    if (oldController != null) {
      oldController.removeListener(_handleVideoUpdate);
      await oldController.dispose();
    }

    if (_disposed) return;

    final newController =
        VideoPlayerController.file(File(selectedVideo.filePath));

    _controller = newController;
    _currentIndex = index;

    try {
      await newController.initialize();

      if (_disposed || _controller != newController) {
        await newController.dispose();
        return;
      }

      newController.addListener(_handleVideoUpdate);

      await newController.play();

      if (_disposed || _controller != newController) return;

      _isPlaying = true;
      _isLoading = false;
      _error = null;
      _notify();
    } catch (e) {
      if (_controller == newController) {
        newController.removeListener(_handleVideoUpdate);
        _controller = null;
      }

      await newController.dispose();

      _isPlaying = false;
      _isLoading = false;
      _error = 'Unable to play video: $e';
      _notify();
    }
  }

  // Detect video completion and errors.
  void _handleVideoUpdate() {
    if (_disposed) return;

    final active = _controller;

    if (active == null || !active.value.isInitialized) return;

    if (active.value.hasError) {
      _error = active.value.errorDescription ?? 'Video playback error.';
      _isPlaying = false;
      _notify();
      return;
    }

    if (active.value.isCompleted && !_isAdvancing) {
      _playNextAutomatically();
    }

    final playingNow = active.value.isPlaying;

    if (_isPlaying != playingNow) {
      _isPlaying = playingNow;
      _notify();
    }
  }

  Future<void> _playNextAutomatically() async {
    if (_disposed || _isAdvancing || _queue.isEmpty) return;

    _isAdvancing = true;

    try {
      final nextIndex = _currentIndex + 1;

      if (nextIndex < _queue.length) {
        await playAt(nextIndex);
      } else if (_repeatPlaylist) {
        await playAt(0);
      } else {
        _isPlaying = false;
        _notify();
      }
    } finally {
      _isAdvancing = false;
    }
  }

  // Manually play next video.
  Future<void> next() async {
    if (_queue.isEmpty) return;

    final nextIndex = _currentIndex + 1;

    if (nextIndex < _queue.length) {
      await playAt(nextIndex);
    } else if (_repeatPlaylist) {
      await playAt(0);
    } else {
      _isPlaying = false;
      _notify();
    }
  }

  // Manually play previous video.
  Future<void> previous() async {
    if (_queue.isEmpty) return;

    if (_currentIndex > 0) {
      await playAt(_currentIndex - 1);
    } else if (_repeatPlaylist) {
      await playAt(_queue.length - 1);
    }
  }

  // Pause playback.
  Future<void> pause() async {
    await _controller?.pause();

    _isPlaying = false;
    _notify();
  }

  // Resume playback.
  Future<void> resume() async {
    final active = _controller;

    if (active == null) {
      if (_queue.isNotEmpty) {
        await playAt(
          _currentIndex >= 0 ? _currentIndex : 0,
        );
      }
      return;
    }

    if (active.value.isInitialized) {
      if (active.value.isCompleted) {
        await next();
        return;
      }

      await active.play();

      _isPlaying = true;
      _notify();
    }
  }

  // Toggle play/pause.
  Future<void> togglePlayback() async {
    if (_isPlaying) {
      await pause();
    } else {
      await resume();
    }
  }

  // Enable or disable continuous playlist repeat.
  void setRepeat(bool enabled) {
    _repeatPlaylist = enabled;
    _notify();
  }

  // Change playlist order.
  Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex < 0 ||
        oldIndex >= _queue.length ||
        newIndex < 0 ||
        newIndex > _queue.length) {
      return;
    }

    if (newIndex > oldIndex) newIndex--;

    if (oldIndex == newIndex) return;

    final movingVideo = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, movingVideo);

    if (_currentIndex == oldIndex) {
      _currentIndex = newIndex;
    } else if (oldIndex < _currentIndex &&
        newIndex >= _currentIndex) {
      _currentIndex--;
    } else if (oldIndex > _currentIndex &&
        newIndex <= _currentIndex) {
      _currentIndex++;
    }

    await save();
    _notify();
  }

  // Remove a video from the playlist.
  Future<void> removeAt(int index) async {
    if (index < 0 || index >= _queue.length) return;

    final removingCurrent = index == _currentIndex;

    _queue.removeAt(index);

    if (_queue.isEmpty) {
      _currentIndex = -1;
      await _disposePlayer();
    } else if (removingCurrent) {
      final nextIndex =
          index >= _queue.length ? 0 : index;

      _currentIndex = -1;
      await playAt(nextIndex);
    } else if (index < _currentIndex) {
      _currentIndex--;
    }

    await save();
    _notify();
  }

  // Clear complete playlist.
  Future<void> clear() async {
    _queue.clear();
    _currentIndex = -1;

    await _disposePlayer();
    await _storage.clearPlaylist();

    _error = null;
    _notify();
  }

  Future<void> _disposePlayer() async {
    final old = _controller;
    _controller = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      await old.dispose();
    }

    _isPlaying = false;
    _isLoading = false;
  }

  @override
  void dispose() {
    _disposed = true;

    final old = _controller;
    _controller = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      old.dispose();
    }

    super.dispose();
  }
}
