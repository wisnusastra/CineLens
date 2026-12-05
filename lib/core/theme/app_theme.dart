import 'package:flutter/material.dart';

/// CineLens Pro Design System — 3-Layer Tokens (Primitive → Semantic → Component):
/// Obsidian Matte OLED × Brass Amber × High-Contrast Tabular Mono.
class AppTheme {
  AppTheme._();

  // Semantic Surface & Canvas Colors
  static const Color backgroundBlack = Color(0xFF08080A);
  static const Color surfaceDark = Color(0xFF111115);
  static const Color cardDark = Color(0xFF17171D);
  static const Color scrimHud = Color(0xB8000000);
  static const Color scrimModal = Color(0x99000000);

  // Semantic Brand & Status Accents
  static const Color cinemaAmber = Color(0xFFE5A93B);
  static const Color cinemaRed = Color(0xFFFF453A);
  static const Color cinemaCyan = Color(0xFF4CD9E8);
  static const Color cinemaGreen = Color(0xFF32D74B);
  static const Color cinemaOrange = Color(0xFFFF9F0A);

  // Semantic Typography & Borders (>= 4.5:1 dark-surface legibility)
  static const Color textPrimary = Color(0xFFF5F5F7);
  static const Color textSecondary = Color(0xFFA1A1A6);
  static const Color textDim = Color(0xFFD1D1D6);
  static const Color hairline = Color(0x1FFFFFFF);
  static const Color borderSubtle = Color(0x28FFFFFF);

  // 4/8pt Spacing Rhythm & Radius Tokens
  static const double spaceXs = 4.0;
  static const double spaceSm = 8.0;
  static const double spaceMd = 12.0;
  static const double spaceLg = 16.0;
  static const double spaceXl = 24.0;
  static const double radiusSm = 8.0;
  static const double radiusMd = 14.0;
  static const double radiusLg = 22.0;

  // iOS Minimum Touch Target & Shared Motion Tokens
  static const double minTouchTarget = 44.0;
  static const Duration animFast = Duration(milliseconds: 120);
  static const Duration animNormal = Duration(milliseconds: 200);

  /// Respects iOS Reduce Motion setting across all animated controls.
  static Duration effectiveDuration(BuildContext context, Duration desired) =>
      MediaQuery.disableAnimationsOf(context) ? Duration.zero : desired;

  static TextStyle monoStyle({
    Color? color,
    double? fontSize,
    FontWeight? fontWeight,
    double? letterSpacing,
  }) =>
      TextStyle(
        fontFamily: 'Menlo',
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        color: color,
        fontSize: fontSize,
        fontWeight: fontWeight,
        letterSpacing: letterSpacing,
      );

  static ThemeData get darkCinemaTheme {
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: backgroundBlack,
      colorScheme: const ColorScheme.dark(
        primary: cinemaAmber,
        secondary: cinemaAmber,
        surface: surfaceDark,
        error: cinemaRed,
        onPrimary: Colors.black,
        onSurface: textPrimary,
      ),
      dividerColor: hairline,
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: surfaceDark,
        surfaceTintColor: Colors.transparent,
        modalBarrierColor: Color(0x88000000),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: backgroundBlack,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: true,
        titleTextStyle: TextStyle(
          color: textPrimary,
          fontSize: 14,
          fontWeight: FontWeight.w800,
          letterSpacing: 1.4,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: cardDark,
        contentTextStyle: const TextStyle(
          color: textPrimary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: hairline),
        ),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }
}
