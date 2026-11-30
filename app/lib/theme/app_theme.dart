// Phase 1 placeholder theme — dark newsroom palette (master prompt §13).
// Static ThemeData only; no logic.
import 'package:flutter/material.dart';

class AppTheme {
  static const Color background = Color(0xFF0A0A0A);
  static const Color surface = Color(0xFF1C1C1E);
  static const Color breakingRed = Color(0xFFD32F2F);
  static const Color infoBlue = Color(0xFF1565C0);

  static final ThemeData dark = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: background,
    colorScheme: const ColorScheme.dark(
      primary: infoBlue,
      secondary: breakingRed,
      surface: surface,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: surface,
      centerTitle: true,
    ),
  );
}
