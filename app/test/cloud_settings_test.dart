// Phase 8 tests — CloudSettings (Settings URL + token persistence).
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

const String _defineUrl = String.fromEnvironment('API_BASE_URL');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    AppConfig.runtimeBaseUrl = null;
  });

  tearDown(() {
    AppConfig.runtimeBaseUrl = null;
  });

  test('defaults to the dart-define URL when nothing is saved', () async {
    if (_defineUrl.isEmpty) {
      // Without the define there is no build default to check.
      return;
    }
    final settings = CloudSettings();
    await settings.load();
    expect(AppConfig.apiBaseUrl, _defineUrl);
    expect(AppConfig.isConfigured, isTrue);
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
    expect(await settings.authHeaders(), isEmpty);
  });

  test('save persists URL + token and applies them', () async {
    final settings = CloudSettings();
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
    final reloaded = CloudSettings();
    await reloaded.load();
    expect(reloaded.savedBaseUrl, 'https://example.test');
    expect(reloaded.hasSavedToken, isTrue);
    expect(reloaded.savedApiToken, 'tok123');
  });

  test('save rejects a non-https URL', () async {
    final settings = CloudSettings();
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
    final settings = CloudSettings();
    await settings.load();
    await settings.save(baseUrl: 'https://example.test', apiToken: 't');
    expect(AppConfig.apiBaseUrl, 'https://example.test');
    await settings.save(baseUrl: '', apiToken: '');
    expect(AppConfig.apiBaseUrl, _defineUrl);
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
  });

  test('clear removes saved URL and token', () async {
    final settings = CloudSettings();
    await settings.load();
    await settings.save(baseUrl: 'https://example.test', apiToken: 't');
    await settings.clear();
    expect(settings.savedBaseUrl, isNull);
    expect(settings.hasSavedToken, isFalse);
    expect(AppConfig.apiBaseUrl, _defineUrl);
  });
}
