class AppConfig {
  AppConfig._();

  static const String appName =
      'Nigraan Broadcasting Studio';

  static const String apiBaseUrl =
      String.fromEnvironment('API_BASE_URL');

  static const Duration requestTimeout =
      Duration(seconds: 30);

  static const Duration statusRefreshInterval =
      Duration(seconds: 10);

  static bool get isConfigured =>
      apiBaseUrl.isNotEmpty &&
      (apiBaseUrl.startsWith('https://') ||
       apiBaseUrl.startsWith('http://localhost'));
}
