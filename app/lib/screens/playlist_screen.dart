// Playlist screen — Phase 3.
// Built per the integration requirements (no Playlist screen file was
// supplied by the user). The shared PlaylistEngine is the single source
// of truth; this screen only drives it — no duplicate playback logic.
// On-device playback only: this playlist plays on this phone. Cloud
// playout (broadcast while the phone is off) is a later phase.
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../engines/playlist_engine.dart';
import '../models/news_video.dart';
import '../services/media_library_service.dart';

const Color _bgColor = Color(0xFF090D16);
const Color _cardColor = Color(0xFF151D2B);
const Color _redColor = Color(0xFFE50925);
const Color _blueColor = Color(0xFF2678E8);
const Color _greenColor = Color(0xFF19B77A);

class PlaylistScreen extends StatefulWidget {
  final PlaylistEngine engine;

  const PlaylistScreen({super.key, required this.engine});

  @override
  State<PlaylistScreen> createState() => _PlaylistScreenState();
}

class _PlaylistScreenState extends State<PlaylistScreen> {
  PlaylistEngine get _engine => widget.engine;

  @override
  void initState() {
    super.initState();
    _engine.addListener(_refresh);
    _engine.initialize();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    // Listener only — the shared engine is owned by MainNavigation
    // and disposed there.
    _engine.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _addFromLibrary() async {
    final selected = await showDialog<List<NewsVideo>>(
      context: context,
      builder: (_) => const _LibraryPickerDialog(),
    );

    if (selected == null || selected.isEmpty) return;

    final added = await _engine.addVideos(selected);

    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          added > 0
              ? '$added video(s) added to playlist'
              : 'Videos already in playlist',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final engine = _engine;
    final queue = engine.queue;
    final current = engine.currentVideo;
    final controller = engine.controller;

    return Scaffold(
      backgroundColor: _bgColor,
      appBar: AppBar(
        title: const Text('News Playlist'),
        backgroundColor: _cardColor,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Now playing preview.
            AspectRatio(
              aspectRatio: 16 / 9,
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF05070C),
                  borderRadius: BorderRadius.circular(12),
                ),
                alignment: Alignment.center,
                child: engine.isLoading
                    ? const CircularProgressIndicator()
                    : controller != null &&
                            controller.value.isInitialized
                        ? ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: VideoPlayer(controller),
                          )
                        : const Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.queue_music,
                                  size: 42, color: Colors.white24),
                              SizedBox(height: 8),
                              Text('NO VIDEO PLAYING',
                                  style: TextStyle(color: Colors.white38)),
                            ],
                          ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              current?.title ?? 'Nothing in the playlist yet',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              queue.isEmpty
                  ? 'Add videos from the Media Library to start.'
                  : 'Video ${engine.currentIndex + 1} of ${queue.length}'
                      ' • ${engine.isPlaying ? 'Playing' : 'Paused'}',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
            if (engine.error != null) ...[
              const SizedBox(height: 8),
              Text(
                engine.error!,
                style: const TextStyle(color: Colors.redAccent),
              ),
            ],
            const SizedBox(height: 14),

            // Transport controls.
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  iconSize: 34,
                  onPressed:
                      queue.isEmpty ? null : () => engine.previous(),
                  icon: const Icon(Icons.skip_previous),
                  tooltip: 'Previous',
                ),
                const SizedBox(width: 12),
                CircleAvatar(
                  radius: 30,
                  backgroundColor: _redColor,
                  child: IconButton(
                    iconSize: 32,
                    onPressed: queue.isEmpty
                        ? null
                        : () => engine.togglePlayback(),
                    icon: Icon(
                      engine.isPlaying ? Icons.pause : Icons.play_arrow,
                      color: Colors.white,
                    ),
                    tooltip: engine.isPlaying ? 'Pause' : 'Play',
                  ),
                ),
                const SizedBox(width: 12),
                IconButton(
                  iconSize: 34,
                  onPressed: queue.isEmpty ? null : () => engine.next(),
                  icon: const Icon(Icons.skip_next),
                  tooltip: 'Next',
                ),
              ],
            ),
            const SizedBox(height: 8),

            // Repeat + add from library.
            Row(
              children: [
                const Icon(Icons.repeat, color: Colors.white70),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('Repeat playlist',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                ),
                Switch(
                  value: engine.repeatPlaylist,
                  activeThumbColor: _greenColor,
                  onChanged: (value) => engine.setRepeat(value),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: ElevatedButton.icon(
                onPressed: _addFromLibrary,
                icon: const Icon(Icons.video_library),
                label: const Text('ADD FROM MEDIA LIBRARY'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _blueColor,
                  foregroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 20),

            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'PLAYLIST QUEUE',
                  style: TextStyle(
                      fontSize: 16, fontWeight: FontWeight.bold),
                ),
                if (queue.isNotEmpty)
                  Text(
                    '${queue.length} video(s)',
                    style: const TextStyle(
                        color: Colors.white54, fontSize: 12),
                  ),
              ],
            ),
            const SizedBox(height: 10),

            if (queue.isEmpty)
              const Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    'Playlist is empty',
                    style: TextStyle(color: Colors.white54),
                  ),
                ),
              )
            else
              ReorderableListView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: queue.length,
                // NOTE: onReorderItem passes an already-adjusted newIndex,
                // but PlaylistEngine.reorder() does its own
                // (newIndex > oldIndex) adjustment; switching would
                // double-adjust downward moves.
                // ignore: deprecated_member_use
                onReorder: (oldIndex, newIndex) =>
                    engine.reorder(oldIndex, newIndex),
                itemBuilder: (context, index) {
                  final video = queue[index];
                  final isCurrent = index == engine.currentIndex;

                  return Card(
                    key: ValueKey(video.id),
                    color: isCurrent
                        ? const Color(0xFF263449)
                        : _cardColor,
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: Icon(
                        isCurrent
                            ? Icons.play_circle_filled
                            : Icons.video_file,
                        color:
                            isCurrent ? _greenColor : Colors.white70,
                      ),
                      title: Text(
                        video.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: isCurrent
                              ? FontWeight.bold
                              : FontWeight.normal,
                        ),
                      ),
                      subtitle: Text(
                        '${video.category} • '
                        '${(video.fileSize / 1048576).toStringAsFixed(1)} MB',
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isCurrent)
                            const Padding(
                              padding: EdgeInsets.only(right: 4),
                              child: Text(
                                'NOW',
                                style: TextStyle(
                                  color: _greenColor,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 10,
                                ),
                              ),
                            ),
                          IconButton(
                            icon: const Icon(
                              Icons.delete_outline,
                              color: Colors.redAccent,
                            ),
                            onPressed: () => engine.removeAt(index),
                            tooltip: 'Remove from playlist',
                          ),
                          const Icon(Icons.drag_handle,
                              color: Colors.white38),
                        ],
                      ),
                      onTap: () => engine.playAt(index),
                    ),
                  );
                },
              ),
            const SizedBox(height: 16),
            const Text(
              'On-device playback only — this playlist plays on this '
              'phone. Cloud playout (broadcast while the phone is off) '
              'comes in a later phase.',
              style: TextStyle(color: Colors.white38, fontSize: 11),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

// Multi-select picker: choose videos already in the Media Library and
// add them to the playlist via PlaylistEngine.addVideos().
class _LibraryPickerDialog extends StatefulWidget {
  const _LibraryPickerDialog();

  @override
  State<_LibraryPickerDialog> createState() =>
      _LibraryPickerDialogState();
}

class _LibraryPickerDialogState extends State<_LibraryPickerDialog> {
  final MediaLibraryService _service = MediaLibraryService();
  List<NewsVideo> _videos = [];
  final Set<String> _selectedIds = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final videos = await _service.getVideos();
    if (!mounted) return;
    setState(() {
      _videos = videos;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add from Media Library'),
      content: SizedBox(
        width: double.maxFinite,
        child: _loading
            ? const SizedBox(
                height: 120,
                child: Center(child: CircularProgressIndicator()),
              )
            : _videos.isEmpty
                ? const SizedBox(
                    height: 120,
                    child: Center(
                      child: Text(
                        'Media Library is empty.\nUpload videos first.',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: _videos.length,
                    itemBuilder: (context, index) {
                      final video = _videos[index];
                      final selected =
                          _selectedIds.contains(video.id);

                      return CheckboxListTile(
                        value: selected,
                        title: Text(
                          video.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${video.category} • '
                          '${(video.fileSize / 1048576).toStringAsFixed(1)} MB',
                        ),
                        onChanged: (value) {
                          setState(() {
                            if (value == true) {
                              _selectedIds.add(video.id);
                            } else {
                              _selectedIds.remove(video.id);
                            }
                          });
                        },
                      );
                    },
                  ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('CANCEL'),
        ),
        ElevatedButton(
          onPressed: _selectedIds.isEmpty
              ? null
              : () {
                  final selected = _videos
                      .where((v) => _selectedIds.contains(v.id))
                      .toList();
                  Navigator.pop(context, selected);
                },
          child: Text('ADD (${_selectedIds.length})'),
        ),
      ],
    );
  }
}
