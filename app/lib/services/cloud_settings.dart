import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import 'token_storage.dart';

/// Runtime cloud-server settings (Phase 8 wiring, v1.0.2 contract §8).
///
/// The server URL is persisted in SharedPreferences (not a secret).
/// The API token is persisted in secure storage
/// ([TokenStorage] — Android Keystore / iOS Keychain), NEVER in
/// plaintext SharedPreferences. On first launch after the upgrade,
/// a token left in SharedPreferences by v1.0.1 is migrated once
/// (moved to secure storage, plaintext copy deleted).
///
/// The build-time dart-define URL stays the DEFAULT — a Settings
/// value only overrides it when the user has actually saved one.
/// Nothing is ever hardcoded: no URL and no token live in the APK
/// source.
///
/// Auth is two tokens on the server (operator + read-only). This
/// app stores whichever token the user typed; the role is learned
/// from the server's answers — a 403 on a write proves read-only,
/// a successful write proves operator — and shown read-only in
/// Settings ([tokenRole]).
class CloudSettings {
  CloudSettings({TokenStorage? tokenStorage})
      : _tokenStorage = tokenStorage ?? SecureTokenStorage();

  static const String baseUrlKey = 'nbs_cloud_base_url';

  /// Legacy v1.0.1 token key in SharedPreferences — read ONCE for
  /// the migration, then deleted. Never written again.
  static const String legacyApiTokenKey = 'nbs_cloud_api_token';

  final TokenStorage _tokenStorage;

  String? _savedBaseUrl;
  String? _savedApiToken;
  bool _loaded = false;

  /// Token role as proven by the server so far: `'operator'`,
  /// `'read-only'`, or null when no write has been attempted yet.
  /// Persisted in SharedPreferences (not a secret — just the role).
  static const String _tokenRoleKey = 'nbs_cloud_token_role';
  String? _tokenRole;

  bool get isLoaded => _loaded;

  /// The URL the user saved in Settings (null = none saved).
  String? get savedBaseUrl => _savedBaseUrl;

  /// The token the user saved in Settings (null = none saved).
  /// Only ever pre-fills the obscured Settings field — never logged
  /// or displayed.
  String? get savedApiToken => _savedApiToken;

  /// Whether the user has saved an API token.
  bool get hasSavedToken => (_savedApiToken ?? '').isNotEmpty;

  /// Proven token role (`'operator'` / `'read-only'` / null =
  /// not yet proven by a write attempt).
  String? get tokenRole => _tokenRole;

  /// The URL rule is the same one AppConfig enforces: https://, or
  /// http://localhost for local testing.
  static bool isValidBaseUrl(String url) =>
      url.startsWith('https://') || url.startsWith('http://localhost');

  /// Loads the saved values and applies the saved URL to AppConfig.
  /// Call once at startup, before any cloud call. Idempotent —
  /// Settings calls it again before filling its fields, which is
  /// what fixes the v1.0.1 race (audit 1.5): fields are only built
  /// from loaded values, never from blanks.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _savedBaseUrl = prefs.getString(baseUrlKey);
    _tokenRole = prefs.getString(_tokenRoleKey);
    _savedApiToken = await _tokenStorage.readToken();
    if (_savedApiToken == null || _savedApiToken!.isEmpty) {
      // One-time migration from the v1.0.1 plaintext copy.
      final legacy = prefs.getString(legacyApiTokenKey);
      if (legacy != null && legacy.isNotEmpty) {
        await _tokenStorage.writeToken(legacy);
        _savedApiToken = legacy;
      }
      // The plaintext copy is deleted whether or not it held a
      // token — it must never survive the migration.
      await prefs.remove(legacyApiTokenKey);
    }
    _loaded = true;
    _applyUrl();
  }

  /// Saves a new URL + token. An empty URL clears the override and
  /// the app falls back to the dart-define default. An empty token
  /// clears the stored token. Throws [ArgumentError] for an invalid
  /// non-empty URL.
  ///
  /// The v1.0.1 race (audit 1.5) — saving blanks over a stored
  /// token because Settings had not finished loading — is fixed in
  /// the Settings screen, which only enables Save after [load]
  /// completes and the fields are filled from the loaded values.
  /// A blank token reaching here is therefore a deliberate clear.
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
      await _tokenStorage.deleteToken();
      _savedApiToken = null;
      _tokenRole = null;
      await prefs.remove(_tokenRoleKey);
    } else {
      await _tokenStorage.writeToken(token);
      _savedApiToken = token;
      // A new token has no proven role yet.
      _tokenRole = null;
      await prefs.remove(_tokenRoleKey);
    }
    _applyUrl();
  }

  /// Clears both saved values (back to the dart-define default, no
  /// token).
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(baseUrlKey);
    await prefs.remove(legacyApiTokenKey);
    await prefs.remove(_tokenRoleKey);
    await _tokenStorage.deleteToken();
    _savedBaseUrl = null;
    _savedApiToken = null;
    _tokenRole = null;
    _applyUrl();
  }

  /// Records that a write succeeded — the token is an operator
  /// token (a read-only token gets 403 on writes).
  Future<void> markOperator() async {
    if (_tokenRole == 'operator') return;
    _tokenRole = 'operator';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenRoleKey, 'operator');
  }

  /// Records that a write was refused with 403 — the token is
  /// read-only.
  Future<void> markReadOnly() async {
    if (_tokenRole == 'read-only') return;
    _tokenRole = 'read-only';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenRoleKey, 'read-only');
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
