import 'package:antigravity_remote_client/app/app.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:antigravity_remote_client/shared/apple_motion.dart';
import 'package:antigravity_remote_client/shared/apple_theme.dart';
import 'package:antigravity_remote_client/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _NullPairingNotifier extends PairingConfigNotifier {
  @override
  Future<PairingConfig?> build() async => null;
}

void main() {
  group('AppleDarkColors', () {
    test('defines exact 2022 iOS 16 dark mode semantic palette tokens', () {
      expect(AppleDarkColors.systemBackground, const Color(0xFF000000));
      expect(
        AppleDarkColors.secondarySystemBackground,
        const Color(0xFF1C1C1E),
      );
      expect(
        AppleDarkColors.tertiarySystemBackground,
        const Color(0xFF2C2C2E),
      );
      expect(AppleDarkColors.separator, const Color(0xFF38383A));
      expect(AppleDarkColors.label, const Color(0xFFFFFFFF));
      expect(AppleDarkColors.secondaryLabel, const Color(0x99EBEBF5));
      expect(AppleDarkColors.tertiaryLabel, const Color(0x4DEBEBF5));
      expect(AppleDarkColors.chevron, const Color(0xFF48484A));
      expect(AppleDarkColors.systemFill, const Color(0x52787880));
      expect(AppleDarkColors.accent, const Color(0xFFF2F2F7));
      expect(AppleDarkColors.onAccent, const Color(0xFF000000));
      expect(AppleDarkColors.systemGreen, const Color(0xFF30D158));
      expect(AppleDarkColors.systemOrange, const Color(0xFFFF9F0A));
      expect(AppleDarkColors.systemRed, const Color(0xFFFF453A));
    });
  });

  group('AppleTheme.dark', () {
    test('uses pure OLED black, monochrome ivory primary, and no splash', () {
      final theme = AppleTheme.dark();

      expect(theme.brightness, Brightness.dark);
      expect(theme.scaffoldBackgroundColor, const Color(0xFF000000));
      expect(theme.colorScheme.primary, const Color(0xFFF2F2F7));
      expect(theme.colorScheme.onPrimary, const Color(0xFF000000));
      expect(theme.colorScheme.surface, const Color(0xFF000000));
      expect(theme.colorScheme.surfaceContainerLow, const Color(0xFF1C1C1E));
      expect(
        theme.colorScheme.surfaceContainerHighest,
        const Color(0xFF2C2C2E),
      );
      expect(theme.colorScheme.outlineVariant, const Color(0xFF38383A));
      expect(theme.colorScheme.surfaceTint, Colors.transparent);
      expect(theme.splashFactory, NoSplash.splashFactory);
      expect(theme.dividerTheme.thickness, 0.5);
      expect(theme.dividerTheme.space, 0.5);
      expect(theme.dividerTheme.color, AppleDarkColors.separator);
    });
  });

  group('AppleTheme.light', () {
    test('uses neutral slate accent with zero blue and no splash', () {
      final theme = AppleTheme.light();

      expect(theme.brightness, Brightness.light);
      expect(theme.colorScheme.primary, const Color(0xFF1C1C1E));
      expect(theme.colorScheme.primary, isNot(const Color(0xFF007AFF)));
      expect(theme.colorScheme.primary, isNot(const Color(0xFF0A84FF)));
      expect(theme.colorScheme.surfaceTint, Colors.transparent);
      expect(theme.splashFactory, NoSplash.splashFactory);
    });
  });

  group('AppleGlassBar', () {
    testWidgets('uses secondarySystemBackground @ 0.82 and 0.5dp separator in dark mode', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppleTheme.dark(),
          home: const Scaffold(
            body: AppleGlassBar(
              catchlightTop: false,
              catchlightBottom: true,
              child: SizedBox(height: 44, width: 200),
            ),
          ),
        ),
      );

      final decoratedBox = tester.widget<DecoratedBox>(
        find.descendant(
          of: find.byType(AppleGlassBar),
          matching: find.byType(DecoratedBox),
        ),
      );
      final decoration = decoratedBox.decoration as BoxDecoration;
      expect(
        decoration.color,
        AppleDarkColors.secondarySystemBackground.withValues(alpha: 0.82),
      );
      final border = decoration.border as Border;
      expect(border.bottom.color, AppleDarkColors.separator);
      expect(border.bottom.width, 0.5);
    });
  });

  group('AntigravityApp theme wiring', () {
    testWidgets('configures MaterialApp with AppleTheme light and dark', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pairingConfigProvider.overrideWith(() => _NullPairingNotifier()),
          ],
          child: const AntigravityApp(),
        ),
      );
      await tester.pumpAndSettle();

      final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      expect(app.darkTheme?.scaffoldBackgroundColor, const Color(0xFF000000));
      expect(app.darkTheme?.colorScheme.primary, const Color(0xFFF2F2F7));
      expect(app.theme?.colorScheme.primary, const Color(0xFF1C1C1E));
    });
  });
}
