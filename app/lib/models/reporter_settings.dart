/// Reporter settings — the `reporter` object of PUT/GET
/// `/api/graphics` (v1.0.1, contract §2.2), field-for-field.
///
/// The server stores this in `data/graphics/reporter.json`; the
/// legacy `reporter`/`location` strings in `reporter.txt` /
/// `location.txt` are kept in sync by the server. `position.x`/`y`
/// are ABSOLUTE fractions of the frame width/height (top-left
/// corner of the photo) — NOT Jaani `ElementOverride.dx`/`dy`
/// offsets; see [fromJaaniOffset] for the conversion.
library;

import '../news/element_override.dart';

/// Default reporter-block position (contract §1.6 reference
/// geometry: 18/1280, 90/720).
const double kReporterDefaultX = 0.014;
const double kReporterDefaultY = 0.125;

/// Allowed `bgMode` values (contract §2.2). Anything else is
/// rejected — never silently stored.
const List<String> kReporterBgModes = ['none', 'remove', 'replace', 'chroma'];

/// Metadata of the stored reporter photo (contract §1.3 shape).
class ReporterPhotoMeta {
  const ReporterPhotoMeta({
    required this.fileName,
    required this.width,
    required this.height,
    required this.size,
    required this.hasAlpha,
    required this.uploadedAt,
  });

  final String fileName;
  final int width;
  final int height;
  final int size;
  final bool hasAlpha;
  final String uploadedAt;

  Map<String, dynamic> toJson() => {
        'fileName': fileName,
        'width': width,
        'height': height,
        'size': size,
        'hasAlpha': hasAlpha,
        'uploadedAt': uploadedAt,
      };

  static ReporterPhotoMeta fromJson(Map<String, dynamic> json) {
    return ReporterPhotoMeta(
      fileName: (json['fileName'] as String?) ?? '',
      width: (json['width'] as num?)?.toInt() ?? 0,
      height: (json['height'] as num?)?.toInt() ?? 0,
      size: (json['size'] as num?)?.toInt() ?? 0,
      hasAlpha: (json['hasAlpha'] as bool?) ?? false,
      uploadedAt: (json['uploadedAt'] as String?) ?? '',
    );
  }
}

class ReporterSettings {
  const ReporterSettings({
    this.name = '',
    this.location = '',
    this.photo,
    this.bgRemoved = false,
    this.bgMode = 'none',
    this.replaceColor,
    this.keyColor,
    this.keyTolerance = 0.30,
    this.positionX = kReporterDefaultX,
    this.positionY = kReporterDefaultY,
    this.scale = 1.0,
    this.hidden = false,
    this.fontId = 'jameel_kasheeda',
    this.showName = true,
  });

  final String name;
  final String location;
  final ReporterPhotoMeta? photo;
  final bool bgRemoved;
  final String bgMode;
  final String? replaceColor;
  final int? keyColor;
  final double keyTolerance;
  final double positionX;
  final double positionY;
  final double scale;
  final bool hidden;
  final String fontId;
  final bool showName;

  static const ReporterSettings defaults = ReporterSettings();

  ReporterSettings copyWith({
    String? name,
    String? location,
    ReporterPhotoMeta? photo,
    bool clearPhoto = false,
    bool? bgRemoved,
    String? bgMode,
    String? replaceColor,
    bool clearReplaceColor = false,
    int? keyColor,
    bool clearKeyColor = false,
    double? keyTolerance,
    double? positionX,
    double? positionY,
    double? scale,
    bool? hidden,
    String? fontId,
    bool? showName,
  }) {
    return ReporterSettings(
      name: name ?? this.name,
      location: location ?? this.location,
      photo: clearPhoto ? null : (photo ?? this.photo),
      bgRemoved: bgRemoved ?? this.bgRemoved,
      bgMode: bgMode ?? this.bgMode,
      replaceColor:
          clearReplaceColor ? null : (replaceColor ?? this.replaceColor),
      keyColor: clearKeyColor ? null : (keyColor ?? this.keyColor),
      keyTolerance: keyTolerance ?? this.keyTolerance,
      positionX: positionX ?? this.positionX,
      positionY: positionY ?? this.positionY,
      scale: scale ?? this.scale,
      hidden: hidden ?? this.hidden,
      fontId: fontId ?? this.fontId,
      showName: showName ?? this.showName,
    );
  }

  /// Jaani `ElementOverride.dx`/`dy` (offsets from the designed
  /// position) → absolute contract `position.x`/`y`, clamped to
  /// `0.0–1.0` (contract §2.4).
  static ({double x, double y}) fromJaaniOffset(ElementOverride o) {
    return (
      x: (kReporterDefaultX + o.dx).clamp(0.0, 1.0),
      y: (kReporterDefaultY + o.dy).clamp(0.0, 1.0),
    );
  }

  /// Absolute contract position → Jaani-style offsets (for the
  /// editor sliders, which work in ±0.3 offsets).
  static ({double dx, double dy}) toJaaniOffset(double x, double y) {
    return (
      dx: (x - kReporterDefaultX).clamp(-0.3, 0.3),
      dy: (y - kReporterDefaultY).clamp(-0.3, 0.3),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'location': location,
        'photo': photo?.toJson(),
        'bgRemoved': bgRemoved,
        'bgMode': bgMode,
        'replaceColor': replaceColor,
        'keyColor': keyColor,
        'keyTolerance': keyTolerance,
        'position': {'x': positionX, 'y': positionY},
        'scale': scale,
        'hidden': hidden,
        'fontId': fontId,
        'showName': showName,
      };

  /// Parses the server's `reporterSettings` object. Missing keys
  /// fill in with defaults. An unknown `bgMode` is REJECTED
  /// (throws [FormatException]) — never silently stored.
  static ReporterSettings fromJson(Map<String, dynamic>? json) {
    if (json == null) return defaults;
    final bgMode = (json['bgMode'] as String?) ?? 'none';
    if (!kReporterBgModes.contains(bgMode)) {
      throw FormatException('Unknown reporter bgMode: $bgMode');
    }
    final position = json['position'];
    final posMap = position is Map
        ? Map<String, dynamic>.from(position)
        : <String, dynamic>{};
    final photoJson = json['photo'];
    return ReporterSettings(
      name: (json['name'] as String?) ?? '',
      location: (json['location'] as String?) ?? '',
      photo: photoJson is Map
          ? ReporterPhotoMeta.fromJson(
              Map<String, dynamic>.from(photoJson),
            )
          : null,
      bgRemoved: (json['bgRemoved'] as bool?) ?? false,
      bgMode: bgMode,
      replaceColor: json['replaceColor'] as String?,
      keyColor: (json['keyColor'] as num?)?.toInt(),
      keyTolerance: ((json['keyTolerance'] as num?)?.toDouble() ?? 0.30)
          .clamp(0.05, 0.60),
      positionX: ((posMap['x'] as num?)?.toDouble() ?? kReporterDefaultX)
          .clamp(0.0, 1.0),
      positionY: ((posMap['y'] as num?)?.toDouble() ?? kReporterDefaultY)
          .clamp(0.0, 1.0),
      scale: ((json['scale'] as num?)?.toDouble() ?? 1.0).clamp(0.2, 4.0),
      hidden: (json['hidden'] as bool?) ?? false,
      fontId: (json['fontId'] as String?) ?? 'jameel_kasheeda',
      showName: (json['showName'] as bool?) ?? true,
    );
  }
}
