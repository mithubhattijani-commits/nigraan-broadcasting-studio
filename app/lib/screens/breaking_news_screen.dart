import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../config/app_config.dart';
import '../engines/breaking_news_engine.dart';
import '../engines/playlist_engine.dart';
import '../models/news_video.dart';
import '../services/broadcast_service.dart';
import '../services/cloud_error.dart';
import '../services/graphics_service.dart';
import '../widgets/live_preview_box.dart';

class BreakingNewsScreen extends StatefulWidget {
  final PlaylistEngine playlistEngine;

  final Future<NewsVideo?> Function() selectBreakingVideo;

  final String? introVideoPath;

  /// Cloud services (v1.0.1). Null = local-only engine.
  /// [introCloudMediaId] maps a local intro path to its cloud
  /// media id (null = the intro was never uploaded, so no intro
  /// on the stream).
  final BroadcastService? broadcastService;
  final GraphicsService? graphicsService;
  final String? Function(String localPath)? introCloudMediaId;

  const BreakingNewsScreen({
    super.key,
    required this.playlistEngine,
    required this.selectBreakingVideo,
    this.introVideoPath,
    this.broadcastService,
    this.graphicsService,
    this.introCloudMediaId,
  });

  @override
  State<BreakingNewsScreen> createState() =>
      _BreakingNewsScreenState();
}

class _BreakingNewsScreenState
    extends State<BreakingNewsScreen> {
  late final BreakingNewsEngine _engine;

  int _repeat = 1;

  @override
  void initState() {
    super.initState();

    _engine = BreakingNewsEngine(
      playlistEngine: widget.playlistEngine,
      broadcastService: widget.broadcastService,
      graphicsService: widget.graphicsService,
      introCloudMediaId: widget.introCloudMediaId,
    );

    _engine.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _startBreaking() async {
    final video = await widget.selectBreakingVideo();

    if (!mounted || video == null) return;

    try {
      await _engine.startBreakingNews(
        video: video,
        introVideoPath: widget.introVideoPath,
        repeat: _repeat,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyCloudError(e))),
      );
    }
  }

  @override
  void dispose() {
    _engine.removeListener(_refresh);
    _engine.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _engine.controller;
    // Cloud mode = a broadcast service is wired AND a server is
    // configured (same gate as the engine, contract §3.6).
    final isCloudMode = widget.broadcastService != null &&
        AppConfig.isConfigured;

    return Scaffold(
      backgroundColor: const Color(0xFF10131B),
      appBar: AppBar(
        title: const Text('Breaking News Control'),
        backgroundColor: const Color(0xFF171D2A),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF29202A),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: Colors.redAccent),
            ),
            child: const Column(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  color: Colors.redAccent,
                  size: 42,
                ),
                SizedBox(height: 8),
                Text(
                  'BREAKING NEWS',
                  style: TextStyle(
                    color: Colors.redAccent,
                    fontWeight: FontWeight.bold,
                    fontSize: 23,
                  ),
                ),
                Text(
                  'NIGRAAN TV NEWS CONTROL',
                  style: TextStyle(color: Colors.white70),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            'Number of plays',
            style: TextStyle(color: Colors.white),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<int>(
            initialValue: _repeat,
            dropdownColor: const Color(0xFF202A3A),
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              filled: true,
              fillColor: Color(0xFF202A3A),
              border: OutlineInputBorder(),
            ),
            items: List.generate(
              10,
              (index) => DropdownMenuItem(
                value: index + 1,
                child: Text('${index + 1} times'),
              ),
            ),
            onChanged: _engine.isActive
                ? null
                : (value) {
                    if (value != null) {
                      setState(() => _repeat = value);
                    }
                  },
          ),
          const SizedBox(height: 16),
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Container(
              color: Colors.black,
              alignment: Alignment.center,
              // Cloud mode (v1.0.2 contract §3): the local player is
              // null here, so the preview comes from the same live
              // preview endpoint as the Dashboard.
              child: isCloudMode
                  ? LivePreviewBox(
                      service: widget.broadcastService,
                      polling: true,
                    )
                  : controller != null && controller.value.isInitialized
                      ? VideoPlayer(controller)
                      : const Text(
                          'BREAKING NEWS PREVIEW',
                          style: TextStyle(color: Colors.white70),
                        ),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            'Status: ${_engine.status.name}',
            style: const TextStyle(color: Colors.white),
          ),
          if (_engine.breakingVideo != null)
            Text(
              'News: ${_engine.breakingVideo!.title}',
              style: const TextStyle(color: Colors.white70),
            ),
          if (_engine.isActive)
            Text(
              'Play ${_engine.currentRepeat} of ${_engine.repeatCount}',
              style: const TextStyle(color: Colors.greenAccent),
            ),
          if (_engine.error != null)
            Text(
              _engine.error!,
              style: const TextStyle(color: Colors.redAccent),
            ),
          // Resume point after a stop (v1.0.2 contract §7):
          // where the playlist picks up again.
          if (_engine.resumeLabel != null)
            Text(
              _engine.resumeLabel!,
              style: const TextStyle(color: Colors.greenAccent),
            ),
          const SizedBox(height: 20),
          ElevatedButton.icon(
            onPressed: _engine.isActive ? null : _startBreaking,
            icon: const Icon(Icons.campaign),
            label: const Text('SELECT & PLAY BREAKING NEWS'),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.redAccent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.all(16),
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _engine.isActive
                ? _engine.finishBreakingNews
                : null,
            icon: const Icon(Icons.stop),
            label: const Text('STOP BREAKING NEWS'),
          ),
        ],
      ),
    );
  }
}
