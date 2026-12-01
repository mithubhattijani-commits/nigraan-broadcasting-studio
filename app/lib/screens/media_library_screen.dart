import 'dart:async';

import 'package:flutter/material.dart';
import '../config/app_config.dart';
import '../models/news_video.dart';
import '../services/cloud_error.dart';
import '../services/cloud_media_service.dart';
import '../services/media_library_service.dart';
import 'news_upload_screen.dart';

class MediaLibraryScreen extends StatefulWidget {
  /// [cloudMediaService] is null when the app was built without
  /// cloud services — the Cloud tab then explains that instead of
  /// faking a library.
  const MediaLibraryScreen({super.key, this.cloudMediaService});

  final CloudMediaService? cloudMediaService;

  @override
  State<MediaLibraryScreen> createState() =>
      _MediaLibraryScreenState();
}

class _MediaLibraryScreenState extends State<MediaLibraryScreen> {
  final MediaLibraryService service = MediaLibraryService();

  List<NewsVideo> videos = [];
  bool loading = true;
  String search = '';

  /// Local vs cloud library (v1.0.2 contract §6/§9).
  bool _showCloud = false;

  List<Map<String, dynamic>> _cloudVideos = [];
  Map<String, dynamic>? _cloudStorage;
  bool _cloudLoading = false;
  String? _cloudError;

  @override
  void initState() {
    super.initState();
    loadVideos();
  }

  Future<void> loadVideos() async {
    try {
      final result = await service.getVideos();
      if (!mounted) return;
      setState(() {
        videos = result;
        loading = false;
      });
    } catch (_) {
      // A corrupt library never kills the screen (audit 1.7);
      // the service already skips bad entries, this is belt
      // and braces for an unexpected failure.
      if (!mounted) return;
      setState(() => loading = false);
    }
  }

  Future<void> _loadCloud() async {
    final cloud = widget.cloudMediaService;
    if (cloud == null || !AppConfig.isConfigured) {
      setState(() {
        _cloudVideos = [];
        _cloudStorage = null;
        _cloudError = AppConfig.isConfigured
            ? 'Cloud library unavailable.'
            : 'Cloud server not configured — set the server URL and '
                'token in Settings.';
      });
      return;
    }
    setState(() {
      _cloudLoading = true;
      _cloudError = null;
    });
    try {
      final library = await cloud.getMediaLibrary();
      if (!mounted) return;
      setState(() {
        _cloudVideos = library.media;
        _cloudStorage = library.storage;
        _cloudLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _cloudLoading = false;
        _cloudError = friendlyCloudError(e);
      });
    }
  }

  Future<void> openUpload() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const NewsUploadScreen(),
      ),
    );

    await loadVideos();
    if (_showCloud) await _loadCloud();
  }

  Future<void> deleteVideo(NewsVideo video) async {
    await service.deleteVideo(video.id);
    await loadVideos();
  }

  /// Real cloud delete (v1.0.2 contract §6): confirmation dialog
  /// → DELETE /api/media/:id. A 409 `in_playlist` is reported
  /// honestly ("remove from playlist first") instead of pretending
  /// the video is gone.
  Future<void> _deleteCloudVideo(Map<String, dynamic> item) async {
    final cloud = widget.cloudMediaService;
    if (cloud == null) return;
    final id = item['id']?.toString() ?? '';
    final title = item['title']?.toString() ?? 'this video';
    if (id.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete from cloud?'),
        content: Text(
          'Delete "$title" from the cloud server? The file is '
          'removed from the server library.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await cloud.deleteMedia(id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Deleted "$title" from the cloud.')),
      );
      await _loadCloud();
    } on MediaInPlaylistException {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(MediaInPlaylistException.message),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyCloudError(e))),
      );
    }
  }

  static String _formatBytes(num? bytes) {
    if (bytes == null) return '—';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(1)} GB';
    }
    return '${(bytes / mb).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final filtered = videos.where((video) {
      return video.title.toLowerCase().contains(
            search.toLowerCase(),
          );
    }).toList();

    return Scaffold(
      backgroundColor: const Color(0xFF090D16),
      appBar: AppBar(
        title: const Text('News Media Library'),
        backgroundColor: const Color(0xFF151D2B),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: openUpload,
        backgroundColor: const Color(0xFFE50925),
        icon: const Icon(Icons.upload),
        label: const Text('Upload News'),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(
                  value: false,
                  label: Text('On this device'),
                ),
                ButtonSegment(
                  value: true,
                  label: Text('Cloud server'),
                ),
              ],
              selected: {_showCloud},
              onSelectionChanged: (selection) {
                setState(() => _showCloud = selection.first);
                if (selection.first) unawaited(_loadCloud());
              },
            ),
          ),
          if (!_showCloud) ...[
            Padding(
              padding: const EdgeInsets.all(16),
              child: TextField(
                onChanged: (value) {
                  setState(() => search = value);
                },
                decoration: InputDecoration(
                  hintText: 'Search news videos...',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: const Color(0xFF151D2B),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            Expanded(
              child: loading
                  ? const Center(child: CircularProgressIndicator())
                  : filtered.isEmpty
                      ? const Center(
                          child: Text(
                            'No news videos found',
                            style: TextStyle(color: Colors.white54),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.all(12),
                          itemCount: filtered.length,
                          itemBuilder: (context, index) {
                            final video = filtered[index];

                            return Card(
                              color: const Color(0xFF151D2B),
                              margin:
                                  const EdgeInsets.only(bottom: 10),
                              child: ListTile(
                                leading: const CircleAvatar(
                                  backgroundColor: Color(0xFF263449),
                                  child: Icon(
                                    Icons.video_file,
                                    color: Colors.white,
                                  ),
                                ),
                                title: Text(
                                  video.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                subtitle: Text(
                                  '${video.category} • '
                                  '${(video.fileSize / 1048576).toStringAsFixed(1)} MB'
                                  '${video.durationSec != null ? ' • ${CloudMediaService.formatDurationSec(video.durationSec)}' : ''}',
                                ),
                                trailing: IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    color: Colors.redAccent,
                                  ),
                                  onPressed: () => deleteVideo(video),
                                ),
                              ),
                            );
                          },
                        ),
            ),
          ] else
            Expanded(child: _buildCloudTab()),
        ],
      ),
    );
  }

  Widget _buildCloudTab() {
    if (_cloudLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_cloudError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                _cloudError!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.orangeAccent),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _loadCloud,
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }
    final used = _cloudStorage?['usedBytes'] is num
        ? (_cloudStorage!['usedBytes'] as num).toDouble()
        : null;
    final quota = _cloudStorage?['quotaBytes'] is num
        ? (_cloudStorage!['quotaBytes'] as num).toDouble()
        : null;
    final fraction = used != null && quota != null && quota > 0
        ? (used / quota).clamp(0.0, 1.0)
        : null;
    return Column(
      children: [
        if (_cloudStorage != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'SERVER STORAGE',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.white70,
                      ),
                    ),
                    Text(
                      'Used ${_formatBytes(used)}'
                      '${quota != null ? ' of ${_formatBytes(quota)}' : ''}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.white54,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: fraction,
                  backgroundColor: const Color(0xFF263449),
                  color: (fraction ?? 0) > 0.9
                      ? Colors.redAccent
                      : const Color(0xFF19B77A),
                ),
              ],
            ),
          ),
        Expanded(
          child: _cloudVideos.isEmpty
              ? const Center(
                  child: Text(
                    'No videos on the cloud server yet',
                    style: TextStyle(color: Colors.white54),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _loadCloud,
                  child: ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _cloudVideos.length,
                    itemBuilder: (context, index) {
                      final item = _cloudVideos[index];
                      final size = item['size'] is num
                          ? (item['size'] as num)
                          : item['fileSize'] is num
                              ? (item['fileSize'] as num)
                              : null;
                      return Card(
                        color: const Color(0xFF151D2B),
                        margin: const EdgeInsets.only(bottom: 10),
                        child: ListTile(
                          leading: const CircleAvatar(
                            backgroundColor: Color(0xFF263449),
                            child: Icon(
                              Icons.cloud_done,
                              color: Colors.white,
                            ),
                          ),
                          title: Text(
                            item['title']?.toString() ?? 'Untitled',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${CloudMediaService.formatDurationSec(item['durationSec'] is num ? (item['durationSec'] as num) : null)}'
                            ' • ${_formatBytes(size)}'
                            '${item['width'] != null && item['height'] != null ? ' • ${item['width']}×${item['height']}' : ''}',
                          ),
                          trailing: IconButton(
                            icon: const Icon(
                              Icons.delete_outline,
                              color: Colors.redAccent,
                            ),
                            onPressed: () => _deleteCloudVideo(item),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}
