// Cold-start splash screen (v1.0.2): the user's poster is shown
// full-screen before the app starts, then the splash fades into
// the app and never comes back.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nigraan_broadcasting_studio/widgets/splash_screen.dart';

void main() {
  testWidgets('splash shows the poster, then fades into the app',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: SplashScreen(
          next: Scaffold(body: Text('APP')),
          duration: Duration(milliseconds: 100),
          fadeDuration: Duration(milliseconds: 50),
        ),
      ),
    );

    // The poster is on screen first; the app is not yet there.
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('APP'), findsNothing);

    // Past the delay + fade: the app is there, the splash is gone.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(find.text('APP'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('missing poster falls back to a plain screen, still '
      'moves on', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: SplashScreen(
          next: Scaffold(body: Text('APP')),
          imagePath: 'assets/does-not-exist.png',
          duration: Duration(milliseconds: 100),
          fadeDuration: Duration(milliseconds: 50),
        ),
      ),
    );

    // No crash on the bad asset — the splash still shows (plain
    // background) and still moves on to the app.
    expect(find.byType(SplashScreen), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(find.text('APP'), findsOneWidget);
  });
}
