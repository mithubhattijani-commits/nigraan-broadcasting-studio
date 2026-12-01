// Phase 1 smoke test — verifies the ChatGPT-supplied app shell builds.
//
// Phase 8 note: the dashboard now polls the cloud broadcast status
// every 10 s (Timer.periodic in DashboardScreen, cancelled in
// dispose), so the test disposes the app at the end — otherwise the
// still-pending poll timer fails the test framework's invariant
// check ("A Timer is still pending"). The old settingTile debug
// assertions are gone: Phase 8 fixed that defect (the ListTile now
// has its own Material), so no exceptions need draining here.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/main.dart';

void main() {
  testWidgets('Phase 1: app shell builds with dashboard', (tester) async {
    await tester.pumpWidget(const NigraanBroadcastingApp());
    // Splash (v1.0.2): the poster shows ~1.8 s, then fades (0.4 s)
    // into the dashboard. The splash timer fires during a
    // pump(Duration), but the navigation it triggers only renders
    // on the NEXT frame — so pump once past the splash before the
    // calibrated 12 s window below.
    await tester.pump(const Duration(seconds: 3));
    // The launch update check probes the network with a 5 s timeout
    // (AppUpdateService._hasInternetConnection). Advance fake time
    // past it so no timeout timer is still pending at the end.
    // 12 s window (after the 3 s splash pump above, so 15 s total):
    // the app-open Unity interstitial fires 3 s after the dashboard
    // builds (~6 s) and, with the SDK uninitialized in tests,
    // schedules one 8 s retry (fires at ~14 s) — advancing past it
    // leaves no timer pending. The dashboard's 10 s status poll
    // fires in between but returns immediately here (AppConfig is
    // unconfigured without a dart-define), so it starts no network
    // work.
    await tester.pump(const Duration(seconds: 12));
    expect(find.text('NIGRAAN TV'), findsWidgets);
    expect(find.text('GO LIVE'), findsOneWidget);
    expect(find.text('STOP LIVE'), findsOneWidget);
    // Dispose the app so the dashboard's status-poll timer is
    // cancelled before the test framework checks for pending timers.
    await tester.pumpWidget(const SizedBox());
  });
}
