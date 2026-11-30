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
  /// otherwise the dart-define default.
  static String get apiBaseUrl => _runtimeBaseUrl ?? _dartDefineBaseUrl;

  /// Runtime override from Settings (null = use the dart-define).
  static set runtimeBaseUrl(String? value) => _runtimeBaseUrl = value;

  static const Duration requestTimeout =
      Duration(seconds: 30);

  static const Duration statusRefreshInterval =
      Duration(seconds: 10);

  static bool get isConfigured =>
      apiBaseUrl.isNotEmpty &&
      (apiBaseUrl.startsWith('https://') ||
       apiBaseUrl.startsWith('http://localhost'));
}
