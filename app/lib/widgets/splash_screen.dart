import 'dart:async';

import 'package:flutter/material.dart';

/// Cold-start splash screen (v1.0.2).
///
/// The native splash (flutter_native_splash) is correct, but on
/// Android 12+ the platform only shows the user's poster as a
/// medium centered image for well under a second — the Splash
/// Screen API cannot show a full-bleed image, and the native
/// splash vanishes the instant Flutter draws its first frame.
/// This widget holds the user's portrait poster full-screen for a
/// moment after launch, so the picture the user expects is what
/// he actually sees when the app opens.
///
/// Created once per process launch as the app's `home` — after
/// the delay it is replaced (pushReplacement) by [next], so it
/// never comes back on back-navigation. The background is the
/// same #090D16 as the native splash, so the handover from the
/// native splash is seamless. If the poster asset ever fails to
/// load, the plain dark background is shown instead — the splash
/// never crashes and always moves on to the app.
class SplashScreen extends StatefulWidget {
  const SplashScreen({
    super.key,
    required this.next,
    this.imagePath = 'assets/splash.jpg',
    this.duration = const Duration(milliseconds: 1800),
    this.fadeDuration = const Duration(milliseconds: 400),
  });

  /// The screen shown after the splash (MainNavigation in production).
  final Widget next;

  /// Poster asset. Injectable so tests can point at a missing file
  /// and prove the fallback.
  final String imagePath;

  /// How long the poster stays on screen.
  final Duration duration;

  /// Fade length from the splash into [next].
  final Duration fadeDuration;

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  Timer? _timer;
  bool _navigated = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, _goToApp);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _goToApp() {
    if (!mounted || _navigated) return;
    _navigated = true;
    Navigator.of(context).pushReplacement(
      PageRouteBuilder<void>(
        pageBuilder: (context, animation, secondaryAnimation) =>
            widget.next,
        transitionDuration: widget.fadeDuration,
        transitionsBuilder:
            (context, animation, secondaryAnimation, child) =>
                FadeTransition(opacity: animation, child: child),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF090D16),
      body: SizedBox.expand(
        child: Image.asset(
          widget.imagePath,
          fit: BoxFit.cover,
          // A missing/corrupt asset must never crash the launch:
          // fall back to the plain dark background and still move
          // on to the app after the delay.
          errorBuilder: (context, error, stackTrace) =>
              const SizedBox.shrink(),
        ),
      ),
    );
  }
}
