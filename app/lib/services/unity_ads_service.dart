// Unity Ads service for Nigraan Broadcasting Studio (revenue ads).
//
// Same pattern as Doner (lib/services/unity_ads_service.dart), adapted:
// - Game ID + placement IDs come from AdsConfig (this app's own Unity
//   project — NEVER Doner's IDs).
// - PRODUCTION MODE ONLY: testMode is false, real ads are served. There
//   is no test mode, no test device and no test ad anywhere in this app.
// - Banner + interstitial only. NO rewarded ads: this app has no reward
//   to give (no coins, no unlock), so no rewarded placement is wired.
// - Interstitial: ONCE per app launch (cold start only), after a short
//   delay, only if an ad is loaded. Best-effort silent no-op on failure.
// - Every call is fail-soft: with placeholder IDs the SDK is never
//   initialized and every method returns silently; a failed init/load/
//   show never throws, never shows an error, never blocks the app.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:unity_ads_plugin/unity_ads_plugin.dart';

import '../config/ads_config.dart';

class UnityAdsService {
  static bool _initialized = false;
  static bool _initFailed = false;
  static bool _initStarted = false;

  static bool _interstitialLoading = false;
  static bool _interstitialLoaded = false;

  /// Notifies when the SDK finishes initializing (true = ready).
  /// The banner widget listens to this so it mounts only after init.
  static final ValueNotifier<bool> initializedNotifier =
      ValueNotifier<bool>(false);

  /// App-open interstitial: once per cold start, best-effort.
  static bool _appOpenShown = false;
  static bool _appOpenRetried = false;

  /// The pending 8 s retry timer (if any). Stored so it can be
  /// cancelled when the app shell is disposed — a Timer outliving
  /// the widget tree fails the test framework's invariant check.
  static Timer? _appOpenRetryTimer;

  /// Cancels a pending app-open retry timer, if any. Called when
  /// the app shell is disposed (tests / hot restart). In production
  /// the shell is never disposed, so the retry still fires normally
  /// and the app-open interstitial behaviour is unchanged.
  static void cancelAppOpenRetry() {
    _appOpenRetryTimer?.cancel();
    _appOpenRetryTimer = null;
  }

  /// Whether the SDK initialized successfully.
  static bool get isInitialized => _initialized;

  /// Initialize the Unity Ads SDK. Safe to call once at app startup;
  /// subsequent calls are no-ops. Never throws, never blocks startup
  /// beyond 10 seconds. With placeholder IDs (AdsConfig.hasRealIds
  /// false) it returns immediately without touching the SDK.
  static Future<void> init() async {
    if (!AdsConfig.hasRealIds) return;
    if (_initialized || _initFailed || _initStarted) return;
    _initStarted = true;
    try {
      final completer = Completer<void>();
      // Await the platform call so a missing platform channel (test
      // environment, or an SDK that never loads) is caught HERE instead
      // of surfacing as an unhandled async error from an unawaited
      // future. The native side returns immediately after queuing init
      // (the result arrives via onComplete/onFailed), so awaiting does
      // not wait for the SDK to finish initializing.
      try {
        await UnityAds.init(
          gameId: AdsConfig.unityGameId,
          testMode: AdsConfig.testMode,
          onComplete: () {
            _initialized = true;
            initializedNotifier.value = true;
            if (!completer.isCompleted) completer.complete();
          },
          onFailed: (error, message) {
            _initFailed = true;
            if (!completer.isCompleted) completer.complete();
          },
        );
      } catch (_) {
        _initFailed = true;
        if (!completer.isCompleted) completer.complete();
      }
      await completer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {},
      );
      if (_initialized) {
        // Preload the interstitial in the background.
        unawaited(_loadInterstitial());
      }
    } catch (_) {
      _initFailed = true;
    }
  }

  // ================= INTERSTITIAL =================

  static Future<void> _loadInterstitial() async {
    if (!_initialized || _interstitialLoading) return;
    _interstitialLoading = true;
    try {
      final completer = Completer<void>();
      UnityAds.load(
        placementId: AdsConfig.interstitialPlacementId,
        onComplete: (placementId) {
          _interstitialLoaded = true;
          if (!completer.isCompleted) completer.complete();
        },
        onFailed: (placementId, error, message) {
          if (!completer.isCompleted) completer.complete();
        },
      );
      await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {},
      );
    } catch (_) {
      // Silent: a missing ad never breaks the UI.
    } finally {
      _interstitialLoading = false;
    }
  }

  /// App-open interstitial: once per cold start, only if an ad is
  /// loaded. Call after the first frame (the caller adds the short
  /// delay). Never blocks startup — a failed load/show is a silent
  /// no-op and the call simply returns.
  static void showAppOpenInterstitial() {
    if (_appOpenShown) return;
    _appOpenShown = true;
    if (!AdsConfig.hasRealIds) return;
    if (!_initialized || !_interstitialLoaded) {
      // The SDK is still starting up (init runs unawaited in main) or
      // the preload has not finished: retry once after 8s instead of
      // losing this launch's ad.
      if (!_appOpenRetried) {
        _appOpenRetried = true;
        _appOpenRetryTimer = Timer(const Duration(seconds: 8), () {
          _appOpenRetryTimer = null;
          _appOpenShown = false;
          showAppOpenInterstitial();
        });
      }
      return;
    }
    _showInterstitialNow();
  }

  static void _showInterstitialNow() {
    _interstitialLoaded = false;
    try {
      UnityAds.showVideoAd(
        placementId: AdsConfig.interstitialPlacementId,
        onStart: (placementId) {},
        onClick: (placementId) {},
        onSkipped: (placementId) {
          unawaited(_loadInterstitial());
        },
        onComplete: (placementId) {
          unawaited(_loadInterstitial());
        },
        onFailed: (placementId, error, message) {
          unawaited(_loadInterstitial());
        },
      );
    } catch (_) {
      unawaited(_loadInterstitial());
    }
  }
}

/// Unity banner at the bottom of the Dashboard.
/// Renders nothing (zero height) while the SDK is not initialized or
/// while the banner is loading or if it fails to load, so the page
/// layout never leaves a permanent empty band.
class UnityBannerAdWidget extends StatefulWidget {
  const UnityBannerAdWidget({super.key});

  @override
  State<UnityBannerAdWidget> createState() => _UnityBannerAdWidgetState();
}

class _UnityBannerAdWidgetState extends State<UnityBannerAdWidget> {
  bool _loaded = false;

  @override
  Widget build(BuildContext context) {
    if (!AdsConfig.hasRealIds) return const SizedBox.shrink();
    // Mount the real banner only after the SDK initialized; before
    // that the widget takes no space at all.
    return ValueListenableBuilder<bool>(
      valueListenable: UnityAdsService.initializedNotifier,
      builder: (BuildContext context, bool initialized, Widget? child) {
        if (!initialized) return const SizedBox.shrink();
        // Single UnityBannerAd instance kept mounted (maintainState) so
        // it loads once and never reloads on rebuild; Visibility only
        // controls whether the loaded 50px banner takes space.
        return Visibility(
          visible: _loaded,
          maintainState: true,
          child: SizedBox(
            height: 50,
            child: Center(
              child: UnityBannerAd(
                placementId: AdsConfig.bannerPlacementId,
                onLoad: (placementId) {
                  if (mounted) setState(() => _loaded = true);
                },
                onClick: (placementId) {},
                onShown: (placementId) {},
                onFailed: (placementId, error, message) {
                  if (mounted) setState(() => _loaded = false);
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
