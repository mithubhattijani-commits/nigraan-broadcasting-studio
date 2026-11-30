import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../config/app_config.dart';
import '../models/news_video.dart';
import '../services/api_client.dart';
import '../services/cloud_media_service.dart';
import '../services/cloud_settings.dart';
import '../services/media_library_service.dart';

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
    // cloud playlist can reference it later.
    var uploaded = 0;
    var failed = 0;
    String? firstFailure;
    final cloud = _cloudMedia;
    if (cloud != null && AppConfig.isConfigured) {
      setState(() {
        _uploadingCloud = true;
        _cloudProgress = 'Uploading to cloud 1/${selectedVideos.length}…';
      });
      for (var i = 0; i < selectedVideos.length; i++) {
        final video = selectedVideos[i];
        if (!mounted) return;
        setState(() {
          _cloudProgress =
              'Uploading to cloud ${i + 1}/${selectedVideos.length}…';
        });
        try {
          final mediaId = await cloud.uploadVideo(
            File(video.filePath),
            title: video.title,
          );
          await service.updateVideo(
            video.copyWith(cloudMediaId: mediaId),
          );
          uploaded++;
        } catch (e) {
          failed++;
          firstFailure ??= e.toString();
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
