import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import '../config/app_config.dart';
import '../models/news_video.dart';
import '../services/broadcast_service.dart';
import '../services/cloud_error.dart';
import '../services/graphics_service.dart';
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

  /// Cloud services (v1.0.1, contract §3.6). Null = local-only
  /// engine, exactly as before. Cloud mode is used only when a
  /// [broadcastService] is given AND [AppConfig.isConfigured]
  /// AND the breaking video has a non-empty `cloudMediaId`.
  final BroadcastService? broadcastService;

  /// Sets the breaking headline on the server before a cloud
  /// start (PUT /api/graphics `breaking`). Null = no headline
  /// call (local-only engine).
  final GraphicsService? graphicsService;

  /// Maps a local intro-video path to its cloud media id (the
  /// intro has a cloud id only if that video was uploaded).
  /// Null / returning null = no intro on the stream.
  final String? Function(String localPath)? introCloudMediaId;

  /// Cloud status-poll interval (contract: the existing 10 s
  /// status-refresh interval). Injectable so tests can shrink it.
  final Duration cloudPollInterval;

  /// Cloud breaking poll limits (v1.0.2, audit 1.14): the poll
  /// never runs forever. After [maxConsecutivePollFailures]
  /// failures in a row (with backoff), or [maxPollAttempts] polls
  /// with the server still reporting active, the loop stops and
  /// [_error] tells the operator to stop breaking from the
  /// Dashboard — the server session may still be live. Both caps
  /// are injectable so tests can shrink them; production uses 6
  /// failures / 180 polls.
  final int maxConsecutivePollFailures;
  final int maxPollAttempts;

  int _consecutivePollFailures = 0;
  int _pollAttempts = 0;

  /// Resume point the server reports after a stop (v1.0.2
  /// contract §7): `{mediaId, offsetSec}` — where the playlist
  /// resumes. Null when the server has not reported one.
  ({String mediaId, int offsetSec})? _resumePosition;

  ({String mediaId, int offsetSec})? get resumePosition =>
      _resumePosition;

  /// "Resumes at <title> 1:23" for the Breaking screen, from
  /// [resumePosition]. Null when no resume point is known.
  String? get resumeLabel {
    final resume = _resumePosition;
    if (resume == null) return null;
    var title = resume.mediaId;
    for (final video in playlistEngine.queue) {
      if (video.cloudMediaId == resume.mediaId) {
        title = video.title;
        break;
      }
    }
    final minutes = resume.offsetSec ~/ 60;
    final seconds = resume.offsetSec % 60;
    return 'Resumes at $title '
        '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  BreakingNewsEngine({
    required this.playlistEngine,
    this.broadcastService,
    this.graphicsService,
    this.introCloudMediaId,
    this.cloudPollInterval = const Duration(seconds: 10),
    this.maxConsecutivePollFailures = 6,
    this.maxPollAttempts = 180,
  });

  /// Exact refusal string (contract §3.6) when cloud mode is
  /// available but the video was never uploaded to the cloud.
  /// The engine must NOT fall back to local playback and pretend
  /// the stream is showing breaking news.
  static const String cloudVideoRequiredMessage =
      'Upload this video to the cloud first — breaking news on the '
      'live stream needs a cloud video.';

  /// True while a cloud breaking session is active.
  bool _cloudActive = false;

  bool get isCloudActive => _cloudActive;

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

    // Cloud mode (v1.0.1, contract §3.6): a broadcast service is
    // wired AND a cloud server is configured. A video with no
    // cloudMediaId is refused with the exact contract string —
    // never local playback pretending to be on the stream.
    final cloudCapable =
        broadcastService != null && AppConfig.isConfigured;
    if (cloudCapable) {
      final cloudId = video.cloudMediaId;
      if (cloudId == null || cloudId.isEmpty) {
        _status = BreakingStatus.error;
        _error = cloudVideoRequiredMessage;
        _notify();
        return;
      }
      await _startCloudBreaking(video: video, cloudMediaId: cloudId,
          introVideoPath: introVideoPath, repeat: repeat);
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

  /// Cloud breaking start (contract §3.6): set the breaking
  /// headline, POST /api/breaking/start, report `playingNews`
  /// locally, then poll GET /api/breaking/status until the server
  /// reports idle — then `completed` + the same local restore as
  /// the local path. A failed start restores the local playlist
  /// (never leave it paused because the server call failed).
  Future<void> _startCloudBreaking({
    required NewsVideo video,
    required String cloudMediaId,
    String? introVideoPath,
    required int repeat,
  }) async {
    if (_isProcessing || isActive) {
      _error = 'Another breaking news session is already active.';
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
      // Save + pause the local playlist exactly as the local path
      // does (the server resumes its own loop; the local one is
      // restored when breaking ends).
      _savedPlaylistIndex = playlistEngine.currentIndex;
      _wasPlaylistPlaying = playlistEngine.isPlaying;
      final normalController = playlistEngine.controller;
      if (normalController != null &&
          normalController.value.isInitialized) {
        _savedPlaylistPosition = normalController.value.position;
      } else {
        _savedPlaylistPosition = Duration.zero;
      }
      await playlistEngine.pause();
      if (_disposed) return;

      // 1. Headline on the server (the server never invents it).
      await graphicsService?.setBreakingHeadline(video.title);
      // 2. Start breaking on the stream. The intro has a cloud id
      // only if that video was uploaded — otherwise null, no intro.
      final introId = introVideoPath != null && introVideoPath.isNotEmpty
          ? introCloudMediaId?.call(introVideoPath)
          : null;
      await broadcastService!.startBreaking(
        mediaIds: [cloudMediaId],
        introMediaId: introId,
        repeat: repeat,
      );
      if (_disposed) return;
      _cloudActive = true;
      _status = BreakingStatus.playingNews;
      _currentRepeat = 1;
      _notify();
      // 3. Poll until the server reports idle, then complete.
      unawaited(_pollCloudBreaking());
    } catch (e) {
      _cloudActive = false;
      _status = BreakingStatus.error;
      _error = 'Breaking news failed: ${friendlyCloudError(e)}';
      _notify();
      await _restoreNormalPlaylist();
    } finally {
      _isProcessing = false;
    }
  }

  /// Polls GET /api/breaking/status every [cloudPollInterval]
  /// until `active == false`, then completes the session. A
  /// transient poll failure backs off (1x, 2x, 4x … capped at 60 s)
  /// and after [maxConsecutivePollFailures] failures in a row the
  /// loop STOPS and surfaces an error instead of polling forever
  /// (audit 1.14) — the session may still be live on the server,
  /// and the Dashboard STOP BREAKING button is the backstop.
  /// Likewise the loop gives up after [maxPollAttempts] polls with
  /// the server still reporting active. The loop also ends when
  /// the session is finished elsewhere or the engine is disposed.
  Future<void> _pollCloudBreaking() async {
    _consecutivePollFailures = 0;
    _pollAttempts = 0;
    var delay = cloudPollInterval;
    while (!_disposed && _cloudActive) {
      await Future.delayed(delay);
      if (_disposed || !_cloudActive) return;
      _pollAttempts++;
      try {
        final data = await broadcastService!.getBreakingStatus();
        _consecutivePollFailures = 0;
        delay = cloudPollInterval;
        final breaking = data['breaking'];
        final active = breaking is Map
            ? breaking['active'] == true
            : data['active'] == true;
        if (breaking is Map) _captureResumePosition(breaking);
        if (!active) {
          await finishBreakingNews();
          return;
        }
        if (_pollAttempts >= maxPollAttempts) {
          _error = 'Breaking news is still playing on the server '
              'after $_pollAttempts checks — stop it from the '
              'Dashboard.';
          _notify();
          return;
        }
      } catch (_) {
        _consecutivePollFailures++;
        if (_consecutivePollFailures >= maxConsecutivePollFailures) {
          _error = 'Lost contact with the server while breaking news '
              'was playing — it may still be live on the stream. '
              'Stop it from the Dashboard.';
          _notify();
          return;
        }
        // Back off: 1x, 2x, 4x … capped at 60 s. Milliseconds, so
        // a sub-second test interval still backs off instead of
        // collapsing to a zero delay.
        final backoffMs = cloudPollInterval.inMilliseconds *
            (1 << (_consecutivePollFailures - 1));
        delay = Duration(
          milliseconds: backoffMs > 60000 ? 60000 : backoffMs,
        );
      }
    }
  }

  /// Reads `resumePosition: {mediaId, offsetSec}` out of a
  /// breaking-status payload (v1.0.2 contract §7). Absent on older
  /// servers — then the resume point simply stays unknown.
  void _captureResumePosition(Map<dynamic, dynamic> data) {
    final resume = data['resumePosition'];
    if (resume is Map) {
      final mediaId = resume['mediaId']?.toString();
      final offset =
          resume['offsetSec'] is num ? (resume['offsetSec'] as num).toInt() : null;
      if (mediaId != null && mediaId.isNotEmpty && offset != null) {
        _resumePosition = (mediaId: mediaId, offsetSec: offset);
      }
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

  // Stop breaking news and resume normal playlist. In cloud mode
  // this POSTs /api/breaking/stop first; a failed stop still
  // restores the local playlist (never leave it paused because
  // the server call failed) and surfaces the error. After a
  // successful stop the breaking status is read once for the
  // resume point (contract §7) — best-effort, never fatal.
  //
  // No `_disposed` guard here on purpose: dispose() calls this
  // when the screen is popped, and the restore must still run.
  Future<void> finishBreakingNews() async {
    if (_cloudActive) {
      _cloudActive = false;
      try {
        await broadcastService!.stopBreaking();
        try {
          final data = await broadcastService!.getBreakingStatus();
          final breaking = data['breaking'];
          if (breaking is Map) _captureResumePosition(breaking);
        } catch (_) {
          // Resume point is best-effort — the stop already happened.
        }
      } catch (e) {
        _error = 'Breaking news failed: ${friendlyCloudError(e)}';
      }
    }

    await _disposeBreakingPlayer();

    _status = BreakingStatus.completed;
    _notify();

    await _restoreNormalPlaylist();
  }

  Future<void> _restoreNormalPlaylist() async {
    // No `_disposed` guard here on purpose (see finishBreakingNews):
    // the restore must still run when the engine was disposed by a
    // pop. `_notify` is already dispose-guarded, and the playlist
    // engine outlives this engine.
    if (_isRestoring) return;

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
      await _safeDispose(old);
    }
  }

  @override
  void dispose() {
    // Popping the screen must NOT strand a live breaking session
    // (audit 1.2): stop the cloud session and restore the playlist
    // even though the screen is going away. Fire-and-forget —
    // dispose cannot await — and it runs BEFORE `_disposed` is
    // set, so finishBreakingNews + the restore still run.
    if (_cloudActive || isActive) {
      unawaited(finishBreakingNews());
    }
    _disposed = true;

    final old = _breakingController;
    _breakingController = null;

    if (old != null) {
      old.removeListener(_handleVideoUpdate);
      // Tolerates a concurrent stop disposing the same controller.
      unawaited(_safeDispose(old));
    }

    super.dispose();
  }
}
