// Unity Ads configuration for Nigraan Broadcasting Studio.
//
// PRODUCTION MODE — REAL ADS ONLY (testMode = false). There is no test
// mode, no test device and no test ad anywhere in this app.
//
// The three IDs below are the REAL production IDs from the Unity
// Dashboard (project "Nigraan Broadcasting Studio", verified live).
// Do NOT reuse Doner's IDs — Doner's Game ID and its placements belong
// to the Doner app and its own Unity project.
class AdsConfig {
  /// Android Game ID for the Broadcasting Studio Unity project.
  static const String unityGameId = '800461519';

  /// Banner placement ID for the Broadcasting Studio Unity project.
  static const String bannerPlacementId = 'BP_Banner_Android';

  /// Interstitial placement ID for the Broadcasting Studio Unity project.
  static const String interstitialPlacementId = 'BP_Interstitial_Android';

  /// Production mode: real ads are served. NEVER true in a release build.
  static const bool testMode = false;

  /// True only when all three real IDs have been pasted in.
  static bool get hasRealIds =>
      unityGameId.isNotEmpty &&
      unityGameId != 'REPLACE_WITH_REAL_GAME_ID' &&
      bannerPlacementId.isNotEmpty &&
      bannerPlacementId != 'REPLACE_WITH_REAL_BANNER_PLACEMENT_ID' &&
      interstitialPlacementId.isNotEmpty &&
      interstitialPlacementId !=
          'REPLACE_WITH_REAL_INTERSTITIAL_PLACEMENT_ID';
}
