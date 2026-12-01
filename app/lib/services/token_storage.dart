/// API-token storage (v1.0.2, contract §8).
///
/// The token lives in platform secure storage (Android Keystore /
/// iOS Keychain via flutter_secure_storage), never in plaintext
/// SharedPreferences. The interface exists so tests can inject an
/// in-memory store — production code always uses [SecureTokenStorage].
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

abstract class TokenStorage {
  Future<String?> readToken();
  Future<void> writeToken(String token);
  Future<void> deleteToken();
}

/// Production implementation: flutter_secure_storage.
class SecureTokenStorage implements TokenStorage {
  SecureTokenStorage({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const String key = 'nbs_cloud_api_token';

  /// A token that cannot be read (e.g. secure storage unavailable)
  /// is treated as absent — the user can re-enter it in Settings.
  /// Writes and deletes still throw, so a failed save is never
  /// silent. In `flutter test` there is no platform channel, so
  /// reads return null there and tests inject [InMemoryTokenStorage].
  @override
  Future<String?> readToken() async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeToken(String token) =>
      _storage.write(key: key, value: token);

  @override
  Future<void> deleteToken() => _storage.delete(key: key);
}

/// Test / fallback implementation: plain in-memory map. Never used
/// in production — tests inject it so no platform channel is needed.
class InMemoryTokenStorage implements TokenStorage {
  String? _token;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> writeToken(String token) async {
    _token = token;
  }

  @override
  Future<void> deleteToken() async {
    _token = null;
  }
}
