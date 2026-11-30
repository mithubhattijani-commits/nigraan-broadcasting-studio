import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/news_video.dart';

class PlaylistService {
  static const String _playlistKey = 'nigraan_saved_playlist_v1';

  /// Load saved playlist from SharedPreferences.
  Future<List<NewsVideo>> getPlaylist() async {
    final prefs = await SharedPreferences.getInstance();

    final String? savedData = prefs.getString(_playlistKey);

    if (savedData == null || savedData.isEmpty) {
      return [];
    }

    try {
      final List<dynamic> decodedData = jsonDecode(savedData);

      return decodedData.map((item) {
        return NewsVideo.fromJson(
          Map<String, dynamic>.from(item as Map),
        );
      }).toList();
    } catch (e) {
      throw Exception('Failed to load playlist: $e');
    }
  }

  /// Save playlist to SharedPreferences.
  Future<void> savePlaylist(List<NewsVideo> videos) async {
    final prefs = await SharedPreferences.getInstance();

    final String encodedData = jsonEncode(
      videos.map((video) => video.toJson()).toList(),
    );

    final bool saved = await prefs.setString(
      _playlistKey,
      encodedData,
    );

    if (!saved) {
      throw Exception('Playlist could not be saved.');
    }
  }

  /// Clear saved playlist.
  Future<void> clearPlaylist() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.remove(_playlistKey);
  }
}
