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
    // The launch update check probes the network with a 5 s timeout
    // (AppUpdateService._hasInternetConnection). Advance fake time
    // past it so no timeout timer is still pending at the end.
    // 12 s total: the app-open Unity interstitial fires at 3 s and,
    // with the SDK uninitialized in tests, schedules one 8 s retry
    // (fires at ~11 s) — advancing past it leaves no timer pending.
    // The dashboard's 10 s status poll fires in between but returns
    // immediately here (AppConfig is unconfigured without a dart-define),
    // so it starts no network work.
    await tester.pump(const Duration(seconds: 12));
    expect(find.text('NIGRAAN TV'), findsWidgets);
    expect(find.text('GO LIVE'), findsOneWidget);
    expect(find.text('STOP LIVE'), findsOneWidget);
    // Dispose the app so the dashboard's status-poll timer is
    // cancelled before the test framework checks for pending timers.
    await tester.pumpWidget(const SizedBox());
  });
}
