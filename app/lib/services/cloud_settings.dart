import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';

/// Runtime cloud-server settings (Phase 8 wiring).
///
/// The server URL + API token the user types in Settings, persisted in
/// SharedPreferences. The build-time dart-define URL stays the DEFAULT
/// — a Settings value only overrides it when the user has actually
/// saved one. Nothing is ever hardcoded: no URL and no token live in
/// the APK source.
///
/// The shared API_TOKEN is test-only (Phase 6 spec): production auth
/// is individual login + short-lived credentials — TODO, no auth
/// system is invented here.
class CloudSettings {
  static const String baseUrlKey = 'nbs_cloud_base_url';
  static const String apiTokenKey = 'nbs_cloud_api_token';

  String? _savedBaseUrl;
  String? _savedApiToken;
  bool _loaded = false;

  bool get isLoaded => _loaded;

  /// The URL the user saved in Settings (null = none saved).
  String? get savedBaseUrl => _savedBaseUrl;

  /// The token the user saved in Settings (null = none saved).
  /// Only ever pre-fills the obscured Settings field — never logged
  /// or displayed.
  String? get savedApiToken => _savedApiToken;

  /// Whether the user has saved an API token.
  bool get hasSavedToken => (_savedApiToken ?? '').isNotEmpty;

  /// The URL rule is the same one AppConfig enforces: https://, or
  /// http://localhost for local testing.
  static bool isValidBaseUrl(String url) =>
      url.startsWith('https://') || url.startsWith('http://localhost');

  /// Loads the saved values and applies the saved URL to AppConfig.
  /// Call once at startup, before any cloud call.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _savedBaseUrl = prefs.getString(baseUrlKey);
    _savedApiToken = prefs.getString(apiTokenKey);
    _loaded = true;
    _applyUrl();
  }

  /// Saves a new URL + token. An empty URL clears the override and
  /// the app falls back to the dart-define default. Throws
  /// [ArgumentError] for an invalid non-empty URL.
  Future<void> save({
    required String baseUrl,
    required String apiToken,
  }) async {
    final url = baseUrl.trim();
    if (url.isNotEmpty && !isValidBaseUrl(url)) {
      throw ArgumentError(
        'Server URL must start with https:// '
        '(or http://localhost for testing).',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    if (url.isEmpty) {
      await prefs.remove(baseUrlKey);
      _savedBaseUrl = null;
    } else {
      await prefs.setString(baseUrlKey, url);
      _savedBaseUrl = url;
    }
    final token = apiToken.trim();
    if (token.isEmpty) {
      await prefs.remove(apiTokenKey);
      _savedApiToken = null;
    } else {
      await prefs.setString(apiTokenKey, token);
      _savedApiToken = token;
    }
    _applyUrl();
  }

  /// Clears both saved values (back to the dart-define default, no
  /// token).
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(baseUrlKey);
    await prefs.remove(apiTokenKey);
    _savedBaseUrl = null;
    _savedApiToken = null;
    _applyUrl();
  }

  /// Auth headers for the stored token (empty map when no token is
  /// saved — the server then answers 401, honestly).
  Future<Map<String, String>> authHeaders() async {
    final token = _savedApiToken ?? '';
    if (token.isEmpty) return const {};
    return {'Authorization': 'Bearer $token'};
  }

  void _applyUrl() {
    AppConfig.runtimeBaseUrl =
        (_savedBaseUrl != null && _savedBaseUrl!.isNotEmpty)
            ? _savedBaseUrl
            : null;
  }
}
