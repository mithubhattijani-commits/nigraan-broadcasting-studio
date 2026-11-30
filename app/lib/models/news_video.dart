class NewsVideo {
  final String id;
  final String title;
  final String category;
  final String description;
  final String filePath;
  final String? cloudUrl;

  /// Server media id once this video has been uploaded to the cloud
  /// (POST /api/media/upload). Null = on-device only. The cloud
  /// playlist is built from these ids (PUT /api/playlist).
  final String? cloudMediaId;

  final int fileSize;
  final DateTime createdAt;

  const NewsVideo({
    required this.id,
    required this.title,
    required this.category,
    required this.description,
    required this.filePath,
    this.cloudUrl,
    this.cloudMediaId,
    required this.fileSize,
    required this.createdAt,
  });

  NewsVideo copyWith({
    String? title,
    String? category,
    String? description,
    String? cloudUrl,
    String? cloudMediaId,
  }) {
    return NewsVideo(
      id: id,
      title: title ?? this.title,
      category: category ?? this.category,
      description: description ?? this.description,
      filePath: filePath,
      cloudUrl: cloudUrl ?? this.cloudUrl,
      cloudMediaId: cloudMediaId ?? this.cloudMediaId,
      fileSize: fileSize,
      createdAt: createdAt,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'category': category,
    'description': description,
    'filePath': filePath,
    'cloudUrl': cloudUrl,
    'cloudMediaId': cloudMediaId,
    'fileSize': fileSize,
    'createdAt': createdAt.toIso8601String(),
  };

  factory NewsVideo.fromJson(Map<String, dynamic> json) {
    return NewsVideo(
      id: json['id'],
      title: json['title'],
      category: json['category'],
      description: json['description'] ?? '',
      filePath: json['filePath'],
      cloudUrl: json['cloudUrl'],
      cloudMediaId: json['cloudMediaId'] as String?,
      fileSize: json['fileSize'] ?? 0,
      createdAt: DateTime.parse(json['createdAt']),
    );
  }
}
