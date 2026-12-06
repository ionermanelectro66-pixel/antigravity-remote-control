import 'package:flutter/material.dart';

/// 2022 iOS 16 Dark Mode semantic color palette (pure OLED black + monochrome
/// ivory accent, zero blue tint).
abstract final class AppleDarkColors {
  static const Color systemBackground = Color(0xFF000000);
  static const Color secondarySystemBackground = Color(0xFF1C1C1E);
  static const Color tertiarySystemBackground = Color(0xFF2C2C2E);
  static const Color separator = Color(0xFF38383A);

  static const Color label = Color(0xFFFFFFFF);
  static const Color secondaryLabel = Color(0x99EBEBF5);
  static const Color tertiaryLabel = Color(0x4DEBEBF5);
  static const Color chevron = Color(0xFF48484A);
  static const Color systemFill = Color(0x52787880);

  static const Color accent = Color(0xFFF2F2F7);
  static const Color onAccent = Color(0xFF000000);

  static const Color systemGreen = Color(0xFF30D158);
  static const Color systemOrange = Color(0xFFFF9F0A);
  static const Color systemRed = Color(0xFFFF453A);
}

/// 2022 iOS 16 Light Mode semantic color palette (neutral slate accent, zero
/// blue tint).
abstract final class AppleLightColors {
  static const Color systemBackground = Color(0xFFFFFFFF);
  static const Color secondarySystemBackground = Color(0xFFF2F2F7);
  static const Color tertiarySystemBackground = Color(0xFFE5E5EA);
  static const Color separator = Color(0xFFC6C6C8);

  static const Color label = Color(0xFF000000);
  static const Color secondaryLabel = Color(0x993C3C43);
  static const Color tertiaryLabel = Color(0x4D3C3C43);

  static const Color accent = Color(0xFF1C1C1E);
  static const Color onAccent = Color(0xFFFFFFFF);

  static const Color systemGreen = Color(0xFF34C759);
  static const Color systemOrange = Color(0xFFFF9500);
  static const Color systemRed = Color(0xFFFF3B30);
}

/// Configures Material 3 [ThemeData] using explicit 2022 iOS 16 monochrome
/// palettes with zero Material surface tint and no ink splash ripples.
abstract final class AppleTheme {
  static ThemeData dark() {
    const scheme = ColorScheme.dark(
      primary: AppleDarkColors.accent,
      onPrimary: AppleDarkColors.onAccent,
      primaryContainer: AppleDarkColors.tertiarySystemBackground,
      onPrimaryContainer: AppleDarkColors.label,
      secondary: AppleDarkColors.secondaryLabel,
      onSecondary: AppleDarkColors.onAccent,
      secondaryContainer: AppleDarkColors.tertiarySystemBackground,
      onSecondaryContainer: AppleDarkColors.label,
      error: AppleDarkColors.systemRed,
      onError: AppleDarkColors.label,
      errorContainer: Color(0xFF3A1214),
      onErrorContainer: Color(0xFFFFB4AB),
      surface: AppleDarkColors.systemBackground,
      onSurface: AppleDarkColors.label,
      onSurfaceVariant: AppleDarkColors.secondaryLabel,
      surfaceContainerLowest: AppleDarkColors.systemBackground,
      surfaceContainerLow: AppleDarkColors.secondarySystemBackground,
      surfaceContainer: AppleDarkColors.secondarySystemBackground,
      surfaceContainerHigh: AppleDarkColors.tertiarySystemBackground,
      surfaceContainerHighest: AppleDarkColors.tertiarySystemBackground,
      outline: AppleDarkColors.chevron,
      outlineVariant: AppleDarkColors.separator,
      surfaceTint: Colors.transparent,
    );

    return _buildTheme(
      brightness: Brightness.dark,
      scheme: scheme,
      separatorColor: AppleDarkColors.separator,
    );
  }

  static ThemeData light() {
    const scheme = ColorScheme.light(
      primary: AppleLightColors.accent,
      onPrimary: AppleLightColors.onAccent,
      primaryContainer: AppleLightColors.tertiarySystemBackground,
      onPrimaryContainer: AppleLightColors.label,
      secondary: AppleLightColors.secondaryLabel,
      onSecondary: AppleLightColors.onAccent,
      secondaryContainer: AppleLightColors.tertiarySystemBackground,
      onSecondaryContainer: AppleLightColors.label,
      error: AppleLightColors.systemRed,
      onError: AppleLightColors.onAccent,
      errorContainer: Color(0xFFFFDAD6),
      onErrorContainer: Color(0xFF410002),
      surface: AppleLightColors.systemBackground,
      onSurface: AppleLightColors.label,
      onSurfaceVariant: AppleLightColors.secondaryLabel,
      surfaceContainerLowest: AppleLightColors.systemBackground,
      surfaceContainerLow: AppleLightColors.secondarySystemBackground,
      surfaceContainer: AppleLightColors.secondarySystemBackground,
      surfaceContainerHigh: AppleLightColors.tertiarySystemBackground,
      surfaceContainerHighest: AppleLightColors.tertiarySystemBackground,
      outline: AppleLightColors.secondaryLabel,
      outlineVariant: AppleLightColors.separator,
      surfaceTint: Colors.transparent,
    );

    return _buildTheme(
      brightness: Brightness.light,
      scheme: scheme,
      separatorColor: AppleLightColors.separator,
    );
  }

  static ThemeData _buildTheme({
    required Brightness brightness,
    required ColorScheme scheme,
    required Color separatorColor,
  }) {
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    const buttonPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 12);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      dividerColor: separatorColor,
      dividerTheme: DividerThemeData(
        thickness: 0.5,
        space: 0.5,
        color: separatorColor,
      ),
      appBarTheme: const AppBarTheme(
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      cardTheme: const CardThemeData(
        surfaceTintColor: Colors.transparent,
        elevation: 0,
      ),
      dialogTheme: const DialogThemeData(
        surfaceTintColor: Colors.transparent,
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        surfaceTintColor: Colors.transparent,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: buttonShape,
          padding: buttonPadding,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: buttonShape,
          padding: buttonPadding,
        ),
      ),
    );
  }
}
