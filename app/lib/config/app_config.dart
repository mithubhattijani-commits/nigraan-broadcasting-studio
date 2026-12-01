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

  /// Conductor URL saved in Settings (v1.0.3, contract §5.1):
  /// the Cloudflare Worker that forwards `/api/*` to the current
  /// leader server. Null/empty = no conductor — the app talks
  /// directly to [apiBaseUrl] exactly as before.
  static String? _runtimeConductorUrl;

  /// Last-known leader URL (v1.0.3, contract §5.1): the direct
  /// base URL of whichever server the conductor last reported as
  /// leader. Used ONLY as the fallback when the conductor is
  /// unreachable — never as a silently-pretended conductor.
  static String? _runtimeLastKnownLeaderUrl;

  /// True while the app is falling back to the last-known leader
  /// because the conductor is unreachable (v1.0.3). Runtime-only,
  /// never persisted — a fresh launch always tries the conductor
  /// first and says so honestly when it cannot reach it.
  static bool conductorFallbackActive = false;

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

  /// Conductor URL from Settings, trailing slash trimmed.
  /// Empty = no conductor configured.
  static String get conductorUrl {
    final raw = _runtimeConductorUrl ?? '';
    return raw.endsWith('/') && raw.length > 1
        ? raw.substring(0, raw.length - 1)
        : raw;
  }

  /// Runtime override from Settings (null = no conductor).
  static set runtimeConductorUrl(String? value) =>
      _runtimeConductorUrl = value;

  /// Last-known leader URL from Settings, trailing slash trimmed.
  static String get lastKnownLeaderUrl {
    final raw = _runtimeLastKnownLeaderUrl ?? '';
    return raw.endsWith('/') && raw.length > 1
        ? raw.substring(0, raw.length - 1)
        : raw;
  }

  /// Runtime override from Settings (null = none known yet).
  static set runtimeLastKnownLeaderUrl(String? value) =>
      _runtimeLastKnownLeaderUrl = value;

  /// Whether a conductor URL is set and well-formed (same URL rule
  /// as the server URL: https://, or http://localhost for testing).
  static bool get isConductorConfigured =>
      conductorUrl.isNotEmpty &&
      (conductorUrl.startsWith('https://') ||
          conductorUrl.startsWith('http://localhost'));

  /// The base ApiClient uses for every `/api/*` call (v1.0.3,
  /// contract §5.1): the conductor when one is configured (it
  /// forwards to the leader); the last-known leader directly while
  /// the conductor is unreachable; otherwise the direct server
  /// URL — today's behaviour, unchanged.
  static String get effectiveApiBaseUrl {
    if (conductorFallbackActive && lastKnownLeaderUrl.isNotEmpty) {
      return lastKnownLeaderUrl;
    }
    if (isConductorConfigured) return conductorUrl;
    return apiBaseUrl;
  }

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
      effectiveApiBaseUrl.isNotEmpty &&
      (effectiveApiBaseUrl.startsWith('https://') ||
       effectiveApiBaseUrl.startsWith('http://localhost'));
}
