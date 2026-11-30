import 'package:flutter/material.dart';
import '../models/news_video.dart';
import '../services/media_library_service.dart';
import 'news_upload_screen.dart';

class MediaLibraryScreen extends StatefulWidget {
  const MediaLibraryScreen({super.key});

  @override
  State<MediaLibraryScreen> createState() =>
      _MediaLibraryScreenState();
}

class _MediaLibraryScreenState extends State<MediaLibraryScreen> {
  final MediaLibraryService service = MediaLibraryService();

  List<NewsVideo> videos = [];
  bool loading = true;
  String search = '';

  @override
  void initState() {
    super.initState();
    loadVideos();
  }

  Future<void> loadVideos() async {
    final result = await service.getVideos();

    if (!mounted) return;

    setState(() {
      videos = result;
      loading = false;
    });
  }

  Future<void> openUpload() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => const NewsUploadScreen(),
      ),
    );

    await loadVideos();
  }

  Future<void> deleteVideo(NewsVideo video) async {
    await service.deleteVideo(video.id);
    await loadVideos();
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
                            margin: const EdgeInsets.only(bottom: 10),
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
                                '${(video.fileSize / 1048576).toStringAsFixed(1)} MB',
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
        ],
      ),
    );
  }
}
