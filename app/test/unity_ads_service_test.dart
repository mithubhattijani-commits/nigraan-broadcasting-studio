// Unity Ads fail-soft tests.
//
// Proves the ads service is safe with the REAL production IDs in a
// test environment (no device, no network, no platform channel): init
// fails soft without throwing, the app-open interstitial never touches
// the plugin, and the banner renders zero height — without ever
// reaching a real Unity SDK.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/config/ads_config.dart';
import 'package:nigraan_broadcasting_studio/services/unity_ads_service.dart';

void main() {
  test('AdsConfig is production mode with real IDs', () {
    expect(AdsConfig.testMode, isFalse);
    expect(AdsConfig.hasRealIds, isTrue);
    expect(AdsConfig.unityGameId, '800461519');
    expect(AdsConfig.bannerPlacementId, 'BP_Banner_Android');
    expect(AdsConfig.interstitialPlacementId, 'BP_Interstitial_Android');
    // Never Doner's Game ID.
    expect(AdsConfig.unityGameId, isNot('800418043'));
  });

  test('init with real IDs fails soft without a platform channel',
      () async {
    // No platform implementation in tests: the plugin's method channel
    // throws MissingPluginException, which init() must catch and turn
    // into a prompt, silent failure — never a throw, never a hang.
    await UnityAdsService.init();
    expect(UnityAdsService.isInitialized, isFalse);
  });

  test('app-open interstitial without init is a safe no-op', () {
    UnityAdsService.showAppOpenInterstitial();
    expect(UnityAdsService.isInitialized, isFalse);
  });

  testWidgets('banner renders nothing when ads are not initialized',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: UnityBannerAdWidget()),
      ),
    );
    expect(find.byType(UnityBannerAdWidget), findsOneWidget);
    // Zero height: the widget renders a shrink, not a 50px band.
    expect(tester.getSize(find.byType(UnityBannerAdWidget)).height, 0);
  });
}
