import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../config/app_config.dart';
import '../models/news_video.dart';
import '../services/api_client.dart';
import '../services/cloud_error.dart';
import '../services/cloud_media_service.dart';
import '../services/cloud_settings.dart';
import '../services/media_library_service.dart';
import '../services/multipart_upload.dart';

class NewsUploadScreen extends StatefulWidget {
  const NewsUploadScreen({super.key});

  @override
  State<NewsUploadScreen> createState() =>
      _NewsUploadScreenState();
}

class _NewsUploadScreenState extends State<NewsUploadScreen> {
  final MediaLibraryService service = MediaLibraryService();

  // Cloud upload (Phase 8): built once the saved Settings are loaded.
  // Null while loading; the local save never waits for it.
  final CloudSettings _cloudSettings = CloudSettings();
  CloudMediaService? _cloudMedia;

  final List<NewsVideo> selectedVideos = [];

  final List<String> categories = [
    'Pakistan',
    'International',
    'Politics',
    'Sports',
    'Business',
    'Technology',
    'Weather',
    'Breaking News',
    'Other',
  ];

  String selectedCategory = 'Pakistan';
  bool saving = false;
  bool _uploadingCloud = false;
  String _cloudProgress = '';

  /// Byte progress for the file currently uploading (v1.0.2,
  /// audit 1.48) + the in-flight send, so Cancel can abort it.
  int _uploadSentBytes = 0;
  int _uploadTotalBytes = 0;
  MultipartUpload? _currentUpload;
  bool _cancelRequested = false;

  @override
  void initState() {
    super.initState();
    _initCloud();
  }

  Future<void> _initCloud() async {
    await _cloudSettings.load();
    if (!mounted) return;
    setState(() {
      _cloudMedia = CloudMediaService(
        ApiClient(authHeaders: _cloudSettings.authHeaders),
        _cloudSettings,
      );
    });
  }

  Future<void> selectVideos() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.video,
      allowMultiple: true,
    );

    if (result == null) return;

    for (final file in result.files) {
      if (file.path == null) continue;

      final video = NewsVideo(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        title: file.name,
        category: selectedCategory,
        description: '',
        filePath: file.path!,
        fileSize: file.size,
        createdAt: DateTime.now(),
      );

      selectedVideos.add(video);
    }

    if (mounted) setState(() {});
  }

  Future<void> saveVideos() async {
    if (selectedVideos.isEmpty || saving) return;

    setState(() => saving = true);

    // 1. Local save first — the on-device library stays the source of
    // truth; a cloud failure never loses the local video.
    try {
      for (final video in selectedVideos) {
        await service.addVideo(video);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => saving = false);

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save failed: $e')),
      );
      return;
    }

    // 2. Cloud upload alongside it (POST /api/media/upload). The
    // server-generated media id is stored on the local record so the
    // cloud playlist can reference it later. Each file gets the
    // 10 min per-upload timeout with byte progress + a Cancel
    // button (v1.0.2, audit 1.4/1.48) — never the 30 s cap.
    var uploaded = 0;
    var failed = 0;
    var cancelled = false;
    String? firstFailure;
    final cloud = _cloudMedia;
    if (cloud != null && AppConfig.isConfigured) {
      _cancelRequested = false;
      setState(() {
        _uploadingCloud = true;
        _cloudProgress = 'Uploading to cloud 1/${selectedVideos.length}…';
      });
      for (var i = 0; i < selectedVideos.length; i++) {
        final video = selectedVideos[i];
        if (!mounted || _cancelRequested) break;
        setState(() {
          _cloudProgress =
              'Uploading to cloud ${i + 1}/${selectedVideos.length}…';
          _uploadSentBytes = 0;
          _uploadTotalBytes = video.fileSize;
        });
        final upload = MultipartUpload();
        _currentUpload = upload;
        try {
          final mediaId = await cloud.uploadVideo(
            File(video.filePath),
            title: video.title,
            upload: upload,
            onProgress: (sent, total) {
              if (!mounted) return;
              setState(() {
                _uploadSentBytes = sent;
                _uploadTotalBytes = total;
              });
            },
          );
          await service.updateVideo(
            video.copyWith(cloudMediaId: mediaId),
          );
          uploaded++;
        } catch (e) {
          if (_cancelRequested) {
            cancelled = true;
            break;
          }
          failed++;
          firstFailure ??= friendlyCloudError(e);
        } finally {
          if (_currentUpload == upload) _currentUpload = null;
        }
      }
      if (mounted) {
        setState(() => _uploadingCloud = false);
      }
    }

    if (!mounted) return;

    setState(() {
      selectedVideos.clear();
      saving = false;
    });

    final cloudPart = cloud == null || !AppConfig.isConfigured
        ? 'Saved on this device only — cloud server not configured.'
        : cancelled
            ? 'Cloud upload cancelled ($uploaded uploaded).'
            : failed == 0
                ? 'Cloud: $uploaded uploaded.'
                : 'Cloud: $uploaded uploaded, $failed failed'
                    '${firstFailure != null ? ' ($firstFailure)' : '.'}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('News videos saved successfully. $cloudPart'),
        duration: const Duration(seconds: 5),
      ),
    );

    Navigator.pop(context, true);
  }

  /// Cancels the in-flight cloud upload (v1.0.2, audit 1.48).
  /// The current file fails as cancelled; the remaining files are
  /// not started. The local save already happened — nothing is lost.
  void _cancelCloudUpload() {
    _cancelRequested = true;
    _currentUpload?.cancel();
    setState(() {
      _cloudProgress = 'Cancelling upload…';
    });
  }

  static String _formatMb(int bytes) =>
      '${(bytes / 1048576).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF090D16),
      appBar: AppBar(
        title: const Text('Upload News Videos'),
        backgroundColor: const Color(0xFF151D2B),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            DropdownButtonFormField<String>(
              initialValue: selectedCategory,
              decoration: const InputDecoration(
                labelText: 'News Category',
                border: OutlineInputBorder(),
              ),
              items: categories.map((category) {
                return DropdownMenuItem(
                  value: category,
                  child: Text(category),
                );
              }).toList(),
              onChanged: (value) {
                if (value != null) {
                  setState(() => selectedCategory = value);
                }
              },
            ),
            if (_uploadingCloud) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '$_cloudProgress'
                          '${_uploadTotalBytes > 0 ? ' — ${((_uploadSentBytes / _uploadTotalBytes) * 100).round()}% (${_formatMb(_uploadSentBytes)} of ${_formatMb(_uploadTotalBytes)})' : ''}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: _uploadTotalBytes > 0
                              ? (_uploadSentBytes / _uploadTotalBytes)
                                  .clamp(0.0, 1.0)
                              : null,
                          backgroundColor: const Color(0xFF263449),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  OutlinedButton.icon(
                    onPressed: _cancelCloudUpload,
                    icon: const Icon(Icons.close, size: 18),
                    label: const Text('Cancel'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: ElevatedButton.icon(
                onPressed: selectVideos,
                icon: const Icon(Icons.video_library),
                label: const Text('SELECT MULTIPLE VIDEOS'),
              ),
            ),
            const SizedBox(height: 15),
            Expanded(
              child: selectedVideos.isEmpty
                  ? const Center(
                      child: Text(
                        'No videos selected',
                        style: TextStyle(color: Colors.white54),
                      ),
                    )
                  : ListView.builder(
                      itemCount: selectedVideos.length,
                      itemBuilder: (context, index) {
                        final video = selectedVideos[index];

                        return Card(
                          color: const Color(0xFF151D2B),
                          child: ListTile(
                            leading: const Icon(
                              Icons.video_file,
                              color: Colors.red,
                            ),
                            title: Text(
                              video.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '${video.category} • '
                              '${(video.fileSize / 1048576).toStringAsFixed(1)} MB',
                            ),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () {
                                setState(() {
                                  selectedVideos.removeAt(index);
                                });
                              },
                            ),
                          ),
                        );
                      },
                    ),
            ),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: ElevatedButton.icon(
                onPressed:
                    (saving || _uploadingCloud) ? null : saveVideos,
                icon: (saving || _uploadingCloud)
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.save),
                label: Text(
                  _uploadingCloud
                      ? _cloudProgress
                      : saving
                          ? 'SAVING...'
                          : 'SAVE SELECTED NEWS',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
