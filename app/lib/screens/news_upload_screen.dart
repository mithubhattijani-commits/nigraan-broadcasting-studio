import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import '../models/news_video.dart';
import '../services/media_library_service.dart';

class NewsUploadScreen extends StatefulWidget {
  const NewsUploadScreen({super.key});

  @override
  State<NewsUploadScreen> createState() =>
      _NewsUploadScreenState();
}

class _NewsUploadScreenState extends State<NewsUploadScreen> {
  final MediaLibraryService service = MediaLibraryService();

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

    try {
      for (final video in selectedVideos) {
        await service.addVideo(video);
      }

      if (!mounted) return;

      setState(() {
        selectedVideos.clear();
        saving = false;
      });

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('News videos saved successfully'),
        ),
      );

      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => saving = false);

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save failed: $e')),
      );
    }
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
                onPressed: saving ? null : saveVideos,
                icon: saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                        ),
                      )
                    : const Icon(Icons.save),
                label: Text(
                  saving ? 'SAVING...' : 'SAVE SELECTED NEWS',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
