// Phase 8 tests — CloudSettings (Settings URL + token persistence).
//
// v1.0.2: the token lives in secure storage (TokenStorage), not
// plaintext SharedPreferences. Tests inject InMemoryTokenStorage
// (no platform channel in `flutter test`); the migration test
// seeds the legacy v1.0.1 plaintext prefs key and proves it is
// moved once and the plaintext copy deleted.
//
// HOW TO RUN:
//   flutter test test/cloud_settings_test.dart \
//     --dart-define=API_BASE_URL=http://localhost:18099
// Plain `flutter test` also passes: the dart-define-dependent test
// returns early without the define instead of failing.

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:nigraan_broadcasting_studio/config/app_config.dart';
import 'package:nigraan_broadcasting_studio/services/cloud_settings.dart';
import 'package:nigraan_broadcasting_studio/services/token_storage.dart';

const String _defineUrl = String.fromEnvironment('API_BASE_URL');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late InMemoryTokenStorage tokenStorage;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppConfig.runtimeBaseUrl = null;
    tokenStorage = InMemoryTokenStorage();
  });

  tearDown(() {
    AppConfig.runtimeBaseUrl = null;
  });

  CloudSettings makeSettings() =>
      CloudSettings(tokenStorage: tokenStorage);

  test('defaults to the dart-define URL when nothing is saved', () async {
    if (_defineUrl.isEmpty) {
      // Without the define there is no build default to check.
      return;
    }
    final settings = makeSettings();
    await settings.load();
    expect(AppConfig.apiBaseUrl, _defineUrl);
    expect(AppConfig.isConfigured, isTrue);
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
    expect(await settings.authHeaders(), isEmpty);
  });

  test('save persists URL + token and applies them', () async {
    final settings = makeSettings();
    await settings.load();
    await settings.save(
      baseUrl: 'https://example.test',
      apiToken: 'tok123',
    );
    expect(AppConfig.apiBaseUrl, 'https://example.test');
    expect(AppConfig.isConfigured, isTrue);
    expect(settings.savedBaseUrl, 'https://example.test');
    expect(settings.hasSavedToken, isTrue);
    expect(
      await settings.authHeaders(),
      {'Authorization': 'Bearer tok123'},
    );
    // A fresh instance reads the same persisted values.
    final reloaded = makeSettings();
    await reloaded.load();
    expect(reloaded.savedBaseUrl, 'https://example.test');
    expect(reloaded.hasSavedToken, isTrue);
    expect(reloaded.savedApiToken, 'tok123');
  });

  test('v1.0.2: the token is stored in secure storage, never in '
      'plaintext SharedPreferences', () async {
    final settings = makeSettings();
    await settings.load();
    await settings.save(
      baseUrl: 'https://example.test',
      apiToken: 'tok123',
    );
    final prefs = await SharedPreferences.getInstance();
    // No token value anywhere in SharedPreferences — not under
    // the legacy key, and not under any other key.
    expect(prefs.getString(CloudSettings.legacyApiTokenKey), isNull);
    expect(prefs.getKeys().any((k) => k.contains('token')), isFalse);
    // …but the token IS in secure storage.
    expect(await tokenStorage.readToken(), 'tok123');
  });

  test('v1.0.2: a v1.0.1 plaintext token is migrated once and the '
      'plaintext copy is deleted', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      CloudSettings.legacyApiTokenKey: 'legacy-plain-token',
    });
    final settings = makeSettings();
    await settings.load();
    expect(settings.savedApiToken, 'legacy-plain-token');
    expect(settings.hasSavedToken, isTrue);
    expect(await tokenStorage.readToken(), 'legacy-plain-token');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(CloudSettings.legacyApiTokenKey), isNull);
    // A second load does not re-migrate or lose the token.
    final reloaded = makeSettings();
    await reloaded.load();
    expect(reloaded.savedApiToken, 'legacy-plain-token');
  });

  test('v1.0.2: a failed write is recorded as read-only, a '
      'successful write as operator', () async {
    final settings = makeSettings();
    await settings.load();
    expect(settings.tokenRole, isNull);
    await settings.markReadOnly();
    expect(settings.tokenRole, 'read-only');
    // A fresh instance reads the persisted role.
    final reloaded = makeSettings();
    await reloaded.load();
    expect(reloaded.tokenRole, 'read-only');
    await reloaded.markOperator();
    expect(reloaded.tokenRole, 'operator');
  });

  test('save rejects a non-https URL', () async {
    final settings = makeSettings();
    await settings.load();
    expect(
      () => settings.save(
        baseUrl: 'http://192.168.1.5:3000',
        apiToken: '',
      ),
      throwsArgumentError,
    );
    expect(AppConfig.apiBaseUrl, _defineUrl);
  });

  test('empty URL clears the override back to the dart-define', () async {
    final settings = makeSettings();
    await settings.load();
    await settings.save(baseUrl: 'https://example.test', apiToken: 't');
    expect(AppConfig.apiBaseUrl, 'https://example.test');
    await settings.save(baseUrl: '', apiToken: '');
    expect(AppConfig.apiBaseUrl, _defineUrl);
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
  });

  test('clear removes saved URL and token', () async {
    final settings = makeSettings();
    await settings.load();
    await settings.save(baseUrl: 'https://example.test', apiToken: 't');
    await settings.clear();
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
    expect(await tokenStorage.readToken(), isNull);
    expect(AppConfig.apiBaseUrl, _defineUrl);
  });
}
