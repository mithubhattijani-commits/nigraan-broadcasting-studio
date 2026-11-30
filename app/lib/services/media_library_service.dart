import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/news_video.dart';

class MediaLibraryService {
  static const String storageKey = 'nigraan_news_media';

  Future<List<NewsVideo>> getVideos() async {
    final prefs = await SharedPreferences.getInstance();
    final data = prefs.getString(storageKey);

    if (data == null) return [];

    final List<dynamic> decoded = jsonDecode(data);

    return decoded
        .map((item) => NewsVideo.fromJson(item))
        .toList();
  }

  Future<void> saveVideos(List<NewsVideo> videos) async {
    final prefs = await SharedPreferences.getInstance();

    final data = jsonEncode(
      videos.map((video) => video.toJson()).toList(),
    );

    await prefs.setString(storageKey, data);
  }

  Future<void> addVideo(NewsVideo video) async {
    final videos = await getVideos();
    videos.insert(0, video);
    await saveVideos(videos);
  }

  Future<void> deleteVideo(String id) async {
    final videos = await getVideos();
    videos.removeWhere((video) => video.id == id);
    await saveVideos(videos);
  }

  Future<void> updateVideo(NewsVideo updated) async {
    final videos = await getVideos();

    final index = videos.indexWhere(
      (video) => video.id == updated.id,
    );

    if (index != -1) {
      videos[index] = updated;
      await saveVideos(videos);
    }
  }
}
