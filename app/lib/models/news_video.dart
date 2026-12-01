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

  /// Server media fields (v1.0.2 contract §9): ffprobe values the
  /// server stores at upload. Null on local-only records that were
  /// never probed by the server.
  final double? durationSec;
  final int? width;
  final int? height;
  final double? fps;
  final String? codec;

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
    this.durationSec,
    this.width,
    this.height,
    this.fps,
    this.codec,
  });

  NewsVideo copyWith({
    String? title,
    String? category,
    String? description,
    String? cloudUrl,
    String? cloudMediaId,
    double? durationSec,
    int? width,
    int? height,
    double? fps,
    String? codec,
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
      durationSec: durationSec ?? this.durationSec,
      width: width ?? this.width,
      height: height ?? this.height,
      fps: fps ?? this.fps,
      codec: codec ?? this.codec,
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
    'durationSec': durationSec,
    'width': width,
    'height': height,
    'fps': fps,
    'codec': codec,
  };

  /// Parses a stored record defensively (audit 1.8): every field
  /// has null/type/default handling, so one legacy, hand-edited or
  /// partially-written record can never crash the Library or the
  /// playlist load. Unknown/mistyped values fall back to defaults;
  /// callers that must skip a bad entry do that in
  /// [MediaLibraryService] instead.
  ///
  /// Note: numeric fields check `is num` first — a plain
  /// `as num?` cast THROWS when the value is a String.
  factory NewsVideo.fromJson(Map<String, dynamic> json) {
    return NewsVideo(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      category: json['category']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      filePath: json['filePath']?.toString() ?? '',
      cloudUrl: json['cloudUrl']?.toString(),
      cloudMediaId: json['cloudMediaId']?.toString(),
      fileSize:
          json['fileSize'] is num ? (json['fileSize'] as num).toInt() : 0,
      createdAt: DateTime.tryParse(
            json['createdAt']?.toString() ?? '',
          ) ??
          DateTime.fromMillisecondsSinceEpoch(0),
      durationSec: json['durationSec'] is num
          ? (json['durationSec'] as num).toDouble()
          : null,
      width: json['width'] is num ? (json['width'] as num).toInt() : null,
      height:
          json['height'] is num ? (json['height'] as num).toInt() : null,
      fps: json['fps'] is num ? (json['fps'] as num).toDouble() : null,
      codec: json['codec']?.toString(),
    );
  }
}
