/// Live preview box (v1.0.2, contract §3).
///
/// Shows the real program-output snapshot from GET
/// /api/broadcast/preview — fetched via [BroadcastService] with
/// the Bearer token, refreshed every ~5 s while [polling] is true
/// and the app is in the foreground. The box shows the image with
/// a timestamp + LIVE / NOT LIVE label; on error it shows the
/// honest error, never a stale picture or the old static panel.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../config/app_config.dart';
import '../services/broadcast_service.dart';
import '../services/cloud_error.dart';

class LivePreviewBox extends StatefulWidget {
  const LivePreviewBox({
    super.key,
    required this.service,
    required this.polling,
  });

  /// Null = no cloud service (local-only mode) — the box then
  /// says so honestly instead of faking a preview.
  final BroadcastService? service;

  /// Poll while true (Dashboard visible / Breaking screen open in
  /// cloud mode). Pauses when false or the app is backgrounded.
  final bool polling;

  @override
  State<LivePreviewBox> createState() => _LivePreviewBoxState();
}

class _LivePreviewBoxState extends State<LivePreviewBox>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _fetching = false;

  Uint8List? _bytes;
  String? _capturedAt;
  String? _previewState;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _maybeStart();
  }

  @override
  void didUpdateWidget(LivePreviewBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    _maybeStart();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _maybeStart();
  }

  bool get _inForeground {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  void _maybeStart() {
    final shouldPoll = widget.polling &&
        widget.service != null &&
        AppConfig.isConfigured &&
        _inForeground;
    if (shouldPoll && _timer == null) {
      unawaited(_fetch());
      _timer = Timer.periodic(
        AppConfig.previewRefreshInterval,
        (_) => unawaited(_fetch()),
      );
    } else if (!shouldPoll && _timer != null) {
      _timer!.cancel();
      _timer = null;
    }
  }

  Future<void> _fetch() async {
    if (_fetching || widget.service == null) return;
    _fetching = true;
    try {
      final preview = await widget.service!.getPreview();
      if (!mounted) return;
      setState(() {
        _bytes = preview.bytes;
        _capturedAt = preview.capturedAt;
        _previewState = preview.state;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = friendlyCloudError(e));
    } finally {
      _fetching = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  String _timeLabel() {
    final at = _capturedAt;
    if (at == null || at.isEmpty) return '';
    final parsed = DateTime.tryParse(at);
    if (parsed == null) return at;
    final local = parsed.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    final s = local.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final isLive = _previewState == 'live';
    return Container(
      width: double.infinity,
      height: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF05070C),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: _bytes != null
            ? Stack(
                fit: StackFit.expand,
                children: [
                  Image.memory(_bytes!, fit: BoxFit.cover),
                  Positioned(
                    left: 8,
                    top: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        isLive ? '● LIVE' : 'NOT LIVE',
                        style: TextStyle(
                          color: isLive
                              ? Colors.redAccent
                              : Colors.white70,
                          fontWeight: FontWeight.bold,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                  if (_timeLabel().isNotEmpty)
                    Positioned(
                      right: 8,
                      top: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          _timeLabel(),
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ),
                  if (_error != null)
                    Positioned(
                      left: 8,
                      right: 8,
                      bottom: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          'Preview refresh failed: $_error',
                          style: const TextStyle(
                            color: Colors.orangeAccent,
                            fontSize: 10,
                          ),
                        ),
                      ),
                    ),
                ],
              )
            : Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.live_tv,
                    size: 48,
                    color: Colors.white24,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    widget.service == null || !AppConfig.isConfigured
                        ? 'LIVE PREVIEW UNAVAILABLE — CLOUD SERVER '
                            'NOT CONFIGURED'
                        : (_error ??
                            'LOADING LIVE PREVIEW…'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 11,
                      color: Colors.white54,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
