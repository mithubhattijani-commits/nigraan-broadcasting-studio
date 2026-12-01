class AppConfig {
  AppConfig._();

  static const String appName =
      'Nigraan Broadcasting Studio';

  /// Build-time default (dart-define). A Settings value overrides it
  /// at runtime via [runtimeBaseUrl] — see CloudSettings. Nothing is
  /// ever hardcoded in the APK source.
  static const String _dartDefineBaseUrl =
      String.fromEnvironment('API_BASE_URL');

  static String? _runtimeBaseUrl;

  /// Effective server URL: the Settings value when one was saved,
  /// otherwise the dart-define default. A trailing slash is trimmed
  /// (audit 1.27): a pasted `https://…xyz/` must not produce
  /// `//api/…` URLs.
  static String get apiBaseUrl {
    final raw = _runtimeBaseUrl ?? _dartDefineBaseUrl;
    return raw.endsWith('/') && raw.length > 1
        ? raw.substring(0, raw.length - 1)
        : raw;
  }

  /// Runtime override from Settings (null = use the dart-define).
  static set runtimeBaseUrl(String? value) => _runtimeBaseUrl = value;

  static const Duration requestTimeout =
      Duration(seconds: 30);

  /// Per-upload timeout (v1.0.2, audit 1.4): a multipart send gets
  /// 10 minutes, not the 30 s request timeout — a realistic news
  /// video cannot finish uploading in 30 s on a phone connection.
  static const Duration uploadTimeout =
      Duration(minutes: 10);

  static const Duration statusRefreshInterval =
      Duration(seconds: 10);

  /// Live-preview refresh while the Dashboard is visible (v1.0.2
  /// contract §3): ~5 s, matching the server's 5 s preview cache.
  static const Duration previewRefreshInterval =
      Duration(seconds: 5);

  static bool get isConfigured =>
      apiBaseUrl.isNotEmpty &&
      (apiBaseUrl.startsWith('https://') ||
       apiBaseUrl.startsWith('http://localhost'));
}
