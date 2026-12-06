import 'dart:convert';

import 'package:antigravity_remote_client/app/app.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:antigravity_remote_client/features/chat/chat_pane.dart';
import 'package:antigravity_remote_client/features/chat/permission_gate_card.dart';
import 'package:antigravity_remote_client/features/pairing/pairing_screen.dart';
import 'package:antigravity_remote_client/features/sessions/sessions_panel.dart';
import 'package:antigravity_remote_client/shared/apple_motion.dart';
import 'package:antigravity_remote_client/shared/apple_theme.dart';
import 'package:antigravity_remote_client/shared/split_layout.dart';
import 'package:antigravity_remote_client/state/providers.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _NullPairingNotifier extends PairingConfigNotifier {
  @override
  Future<PairingConfig?> build() async => null;
}

class _RecordingPairingNotifier extends PairingConfigNotifier {
  final List<PairingConfig> pairedConfigs = [];

  @override
  Future<PairingConfig?> build() async => null;

  @override
  Future<void> pair(PairingConfig config) async {
    pairedConfigs.add(config);
    state = AsyncData(config);
  }
}

class _FixedSessionsNotifier extends SessionsNotifier {
  _FixedSessionsNotifier(this._initial);
  final SessionsState _initial;

  @override
  SessionsState build() => _initial;
}

class _FixedChatNotifier extends ChatNotifier {
  _FixedChatNotifier(this._initial);
  final ChatState _initial;

  @override
  ChatState build() => _initial;
}

class _FixedConnectionNotifier extends ConnectionNotifier {
  _FixedConnectionNotifier(this._initial);
  final ConnectionStateModel _initial;

  @override
  ConnectionStateModel build() => _initial;
}

void _expectNoBlueOrIndigo(WidgetTester tester) {
  const forbiddenRgb = <int>{
    0x5E5CE6,
    0x0A84FF,
    0x007AFF,
    0x2196F3,
  };

  void checkColor(Color? color, String source) {
    if (color == null || color.a == 0) {
      return;
    }
    final rgb = color.toARGB32() & 0x00FFFFFF;
    expect(
      forbiddenRgb.contains(rgb),
      isFalse,
      reason: 'Found forbidden blue/indigo $source color: $color',
    );
  }

  for (final widget in tester.allWidgets) {
    if (widget is Container && widget.decoration is BoxDecoration) {
      final box = widget.decoration! as BoxDecoration;
      checkColor(box.color, 'Container');
    } else if (widget is DecoratedBox && widget.decoration is BoxDecoration) {
      final box = widget.decoration as BoxDecoration;
      checkColor(box.color, 'DecoratedBox');
    } else if (widget is Material) {
      checkColor(widget.color, 'Material');
    } else if (widget is Text) {
      checkColor(widget.style?.color, 'Text');
    } else if (widget is Icon) {
      checkColor(widget.color, 'Icon');
    }
  }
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

  group('SplitLayout iOS 16 Dark', () {
    testWidgets('uses #000000 master & detail canvas, 320dp master, 0.5dp #38383A divider', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const masterKey = ValueKey('ios16-master');
      const detailKey = ValueKey('ios16-detail');

      await tester.pumpWidget(
        MaterialApp(
          theme: AppleTheme.dark(),
          home: const SplitLayout(
            master: SizedBox.expand(key: masterKey),
            detail: SizedBox.expand(key: detailKey),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.getSize(find.byKey(masterKey)).width, 320.0);

      final masterCanvas = tester.widget<ColoredBox>(
        find
            .ancestor(
              of: find.byKey(masterKey),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(masterCanvas.color, AppleDarkColors.systemBackground);

      final detailCanvas = tester.widget<ColoredBox>(
        find
            .ancestor(
              of: find.byKey(detailKey),
              matching: find.byType(ColoredBox),
            )
            .first,
      );
      expect(detailCanvas.color, AppleDarkColors.systemBackground);

      final dividerFinder = find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.color == AppleDarkColors.separator &&
            w.constraints?.maxWidth == 0.5,
      );
      expect(dividerFinder, findsOneWidget);
      expect(tester.getSize(dividerFinder).width, 0.5);
      _expectNoBlueOrIndigo(tester);
    });
  });

  group('SessionsPanel iOS 16 Dark', () {
    testWidgets('renders inset-grouped dark cards, neutral pills, chevrons, and zero blue', (
      tester,
    ) async {
      final acpSession = SessionItem(
        sessionId: 'acp:1',
        source: SessionSource.acp,
        nativeId: '1',
        state: SessionState.running,
        title: 'Refactor Auth Flow',
        cwd: 'D:\\Projects\\auth',
        updatedAt: DateTime.utc(2026, 12, 6),
      );
      final desktopSession = SessionItem(
        sessionId: 'desktop:1',
        source: SessionSource.desktop,
        nativeId: 'd1',
        state: SessionState.ready,
        title: 'Desktop Workspace',
        cwd: 'D:\\Projects\\desktop',
        updatedAt: DateTime.utc(2026, 12, 6),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionsProvider.overrideWith(
              () => _FixedSessionsNotifier(
                SessionsState(
                  items: [acpSession, desktopSession],
                  selectedSessionId: 'acp:1',
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppleTheme.dark(),
            home: const Scaffold(
              body: SizedBox(
                width: 320,
                height: 700,
                child: SessionsPanel(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Uppercase SESSIONS section header (13pt, secondaryLabel).
      final headerFinder = find.text('SESSIONS');
      expect(headerFinder, findsOneWidget);
      final headerText = tester.widget<Text>(headerFinder);
      expect(headerText.style?.fontSize, 13);
      expect(headerText.style?.color, AppleDarkColors.secondaryLabel);

      // Outer grouped card (#1C1C1E, 10dp radius) with 16dp horizontal margin.
      final groupedCardFinder = find.byWidgetPredicate((w) {
        if (w is Container && w.decoration is BoxDecoration) {
          final box = w.decoration! as BoxDecoration;
          return box.color == AppleDarkColors.secondarySystemBackground &&
              box.borderRadius == BorderRadius.circular(10);
        }
        return false;
      });
      expect(groupedCardFinder, findsOneWidget);

      final listView = tester.widget<ListView>(find.byType(ListView));
      expect(
        listView.padding,
        const EdgeInsets.fromLTRB(16, 0, 16, 16),
      );

      // 0.5dp #38383A separator between grouped rows.
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.color == AppleDarkColors.separator &&
              w.constraints?.maxHeight == 0.5,
        ),
        findsOneWidget,
      );

      // Selected ACP session row uses #2C2C2E with 0.5dp #48484A border.
      final selectedMaterial = tester.widget<Material>(
        find
            .ancestor(
              of: find.text('Refactor Auth Flow'),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(selectedMaterial.color, AppleDarkColors.tertiarySystemBackground);
      final selectedShape = selectedMaterial.shape as RoundedRectangleBorder;
      expect(selectedShape.side.color, AppleDarkColors.chevron);
      expect(selectedShape.side.width, 0.5);

      // Neutral systemFill (#787880 @ 32%) pills with #EBEBF5 text.
      for (final label in ['ACP', 'Desktop']) {
        final badgeTextFinder = find.text(label);
        expect(badgeTextFinder, findsOneWidget);
        final badgeText = tester.widget<Text>(badgeTextFinder);
        expect(badgeText.style?.color, const Color(0xFFEBEBF5));

        final pillContainer = tester.widget<Container>(
          find
              .ancestor(
                of: badgeTextFinder,
                matching: find.byType(Container),
              )
              .first,
        );
        final pillDecoration = pillContainer.decoration! as BoxDecoration;
        expect(pillDecoration.color, AppleDarkColors.systemFill);
      }

      // Trailing CupertinoIcons.chevron_right in #48484A.
      final chevrons = tester
          .widgetList<Icon>(find.byIcon(CupertinoIcons.chevron_right))
          .toList();
      expect(chevrons, hasLength(2));
      for (final icon in chevrons) {
        expect(icon.color, AppleDarkColors.chevron);
      }

      // Status dot colors: running -> #F2F2F7 accent, ready -> #30D158 green.
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration! as BoxDecoration).shape == BoxShape.circle &&
              (w.decoration! as BoxDecoration).color == AppleDarkColors.accent,
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration! as BoxDecoration).shape == BoxShape.circle &&
              (w.decoration! as BoxDecoration).color ==
                  AppleDarkColors.systemGreen,
        ),
        findsOneWidget,
      );

      _expectNoBlueOrIndigo(tester);
    });
  });

  group('ChatPane & PermissionGateCard iOS 16 Dark', () {
    testWidgets('styles bubbles, editorial assistant prose, cards, composer, and permission gates', (
      tester,
    ) async {
      final permission = PendingPermission(
        requestId: 'req-1',
        callId: 'call-1',
        toolName: 'run_command',
        description: 'Run tests',
        args: const {'cmd': 'flutter test'},
      );
      final session = SessionItem(
        sessionId: 'acp:1',
        source: SessionSource.acp,
        nativeId: '1',
        state: SessionState.awaitingPermission,
        title: 'Dark Mode Session',
        cwd: 'D:\\Projects\\app',
        updatedAt: DateTime.utc(2026, 12, 6),
        pendingPermissions: [permission],
      );
      final entries = <ChatEntry>[
        UserMessageEntry(
          id: 'u1',
          timestamp: DateTime.utc(2026, 12, 6),
          text: 'Hello iOS 16',
        ),
        AssistantMessageEntry(
          id: 'a1',
          timestamp: DateTime.utc(2026, 12, 6),
          text: 'Here is code:\n\n```dart\nfinal x = 1;\n```',
        ),
        ThoughtEntry(
          id: 'th1',
          timestamp: DateTime.utc(2026, 12, 6),
          text: 'Checking design tokens.',
        ),
        ToolCallEntry(
          id: 'tc1',
          timestamp: DateTime.utc(2026, 12, 6),
          callId: 'call-0',
          toolName: 'read_file',
          status: 'done',
        ),
        PermissionEntry(
          id: 'p1',
          timestamp: DateTime.utc(2026, 12, 6),
          permission: permission,
        ),
      ];

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionsProvider.overrideWith(
              () => _FixedSessionsNotifier(
                SessionsState(
                  items: [session],
                  selectedSessionId: 'acp:1',
                ),
              ),
            ),
            connectionProvider.overrideWith(
              () => _FixedConnectionNotifier(
                const ConnectionStateModel(phase: ConnectionPhase.connected),
              ),
            ),
            chatProvider.overrideWith(
              () => _FixedChatNotifier(
                ChatState(
                  activeSessionId: 'acp:1',
                  entriesBySession: {'acp:1': entries},
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppleTheme.dark(),
            home: const Scaffold(
              body: SizedBox(
                width: 720,
                height: 900,
                child: ChatPane(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Header connected dot uses #30D158.
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration! as BoxDecoration).shape == BoxShape.circle &&
              (w.decoration! as BoxDecoration).color ==
                  AppleDarkColors.systemGreen,
        ),
        findsOneWidget,
      );

      // User chat bubble: #2C2C2E with #FFFFFF text and asymmetric radius (18 / 6 tail).
      final userTextFinder = find.text('Hello iOS 16');
      expect(userTextFinder, findsOneWidget);
      final userSelectable = tester.widget<SelectableText>(
        find
            .ancestor(
              of: userTextFinder,
              matching: find.byType(SelectableText),
            )
            .first,
      );
      expect(userSelectable.style?.color, AppleDarkColors.label);

      final userBubble = tester.widget<Container>(
        find
            .ancestor(
              of: userTextFinder,
              matching: find.byType(Container),
            )
            .first,
      );
      final userDecoration = userBubble.decoration! as BoxDecoration;
      expect(userDecoration.color, AppleDarkColors.tertiarySystemBackground);
      expect(
        userDecoration.borderRadius,
        const BorderRadius.only(
          topLeft: Radius.circular(18),
          topRight: Radius.circular(18),
          bottomLeft: Radius.circular(18),
          bottomRight: Radius.circular(6),
        ),
      );

      // Assistant prose sits directly on #000000 canvas (no #1C1C1E card wrapper),
      // while Markdown codeblockDecoration uses #1C1C1E + 1px #38383A border + monospace.
      final markdownFinder = find.byType(MarkdownBody);
      expect(markdownFinder, findsOneWidget);
      final assistantWrapper = find.ancestor(
        of: markdownFinder,
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration! as BoxDecoration).color ==
                  AppleDarkColors.secondarySystemBackground,
        ),
      );
      expect(assistantWrapper, findsNothing);

      final markdown = tester.widget<MarkdownBody>(markdownFinder);
      final styleSheet = markdown.styleSheet!;
      expect(styleSheet.code?.fontFamily, 'monospace');
      final codeblockDeco = styleSheet.codeblockDecoration! as BoxDecoration;
      expect(codeblockDeco.color, AppleDarkColors.secondarySystemBackground);
      expect(
        codeblockDeco.border,
        Border.all(color: AppleDarkColors.separator, width: 1.0),
      );
      expect(styleSheet.a?.color, isNot(Colors.blue));

      // Thought & Tool cards: #1C1C1E fill + 0.5dp #38383A border.
      final thoughtCard = tester.widget<Container>(
        find
            .ancestor(
              of: find.text('Thought process'),
              matching: find.byType(Container),
            )
            .first,
      );
      final thoughtDeco = thoughtCard.decoration! as BoxDecoration;
      expect(thoughtDeco.color, AppleDarkColors.secondarySystemBackground);
      expect(
        thoughtDeco.border,
        Border.all(color: AppleDarkColors.separator, width: 0.5),
      );

      final toolCard = tester.widget<Container>(
        find
            .ancestor(
              of: find.text('read_file'),
              matching: find.byType(Container),
            )
            .first,
      );
      final toolDeco = toolCard.decoration! as BoxDecoration;
      expect(toolDeco.color, AppleDarkColors.secondarySystemBackground);
      expect(
        toolDeco.border,
        Border.all(color: AppleDarkColors.separator, width: 0.5),
      );

      // Composer input pill #2C2C2E and ivory Send button (#F2F2F7 / #000000).
      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(
        textField.decoration?.fillColor,
        AppleDarkColors.tertiarySystemBackground,
      );

      final sendButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Send'),
      );
      expect(
        sendButton.style?.backgroundColor?.resolve({}),
        AppleDarkColors.accent,
      );
      expect(
        sendButton.style?.foregroundColor?.resolve({}),
        AppleDarkColors.onAccent,
      );

      // PermissionGateCard: #1C1C1E container, #FF9F0A@45% border, #FF9F0A badge,
      // Approve #30D158 + #000000, Deny #2C2C2E + #FF453A.
      final permCard = tester.widget<Container>(
        find
            .descendant(
              of: find.byType(PermissionGateCard),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is BoxDecoration &&
                    (w.decoration! as BoxDecoration).color ==
                        AppleDarkColors.secondarySystemBackground,
              ),
            )
            .first,
      );
      final permDeco = permCard.decoration! as BoxDecoration;
      expect(permDeco.color, AppleDarkColors.secondarySystemBackground);
      final permBorder = permDeco.border! as Border;
      expect(
        permBorder.top.color,
        AppleDarkColors.systemOrange.withValues(alpha: 0.45),
      );

      final pendingBadgeText = tester.widget<Text>(find.text('Action Required'));
      expect(pendingBadgeText.style?.color, AppleDarkColors.systemOrange);

      final approveButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Approve'),
      );
      expect(
        approveButton.style?.backgroundColor?.resolve({}),
        AppleDarkColors.systemGreen,
      );
      expect(
        approveButton.style?.foregroundColor?.resolve({}),
        AppleDarkColors.onAccent,
      );

      final denyButton = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'Deny'),
      );
      expect(
        denyButton.style?.backgroundColor?.resolve({}),
        AppleDarkColors.tertiarySystemBackground,
      );
      expect(
        denyButton.style?.foregroundColor?.resolve({}),
        AppleDarkColors.systemRed,
      );

      _expectNoBlueOrIndigo(tester);
    });

    testWidgets('PermissionGateCard uses #38383A border when resolved and full accent in highContrast', (
      tester,
    ) async {
      const resolvedPerm = PendingPermission(
        requestId: 'req-2',
        callId: 'call-2',
        toolName: 'edit_file',
        description: 'Apply patch',
        status: PermissionStatus.resolved,
        decision: PermissionDecision.approve,
      );
      const pendingPerm = PendingPermission(
        requestId: 'req-3',
        callId: 'call-3',
        toolName: 'run_command',
        description: 'Run tests',
        status: PermissionStatus.pending,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppleTheme.dark(),
          home: Scaffold(
            body: Column(
              children: [
                PermissionGateCard(
                  permission: resolvedPerm,
                  isSubmitting: false,
                  onDecision: (_) {},
                ),
                MediaQuery(
                  data: const MediaQueryData(highContrast: true),
                  child: PermissionGateCard(
                    permission: pendingPerm,
                    isSubmitting: false,
                    onDecision: (_) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      final cards = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byType(PermissionGateCard),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is BoxDecoration &&
                    (w.decoration! as BoxDecoration).color ==
                        AppleDarkColors.secondarySystemBackground,
              ),
            ),
          )
          .toList();
      expect(cards, hasLength(2));

      final resolvedBorder =
          (cards[0].decoration! as BoxDecoration).border! as Border;
      expect(resolvedBorder.top.color, AppleDarkColors.separator);
      expect(resolvedBorder.top.width, 0.5);

      final highContrastBorder =
          (cards[1].decoration! as BoxDecoration).border! as Border;
      expect(highContrastBorder.top.color, AppleDarkColors.systemOrange);
    });
  });

  group('Light mode zero-blue coherence', () {
    testWidgets('SplitLayout, SessionsPanel, ChatPane, and PermissionGateCard stay coherent and blue-free in light mode', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1024, 768);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final permission = PendingPermission(
        requestId: 'req-light',
        callId: 'call-light',
        toolName: 'run_command',
        description: 'Verify light mode',
      );
      final session = SessionItem(
        sessionId: 'acp:light',
        source: SessionSource.acp,
        nativeId: 'l1',
        state: SessionState.ready,
        title: 'Light Workspace',
        updatedAt: DateTime.utc(2026, 12, 6),
        pendingPermissions: [permission],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionsProvider.overrideWith(
              () => _FixedSessionsNotifier(
                SessionsState(
                  items: [session],
                  selectedSessionId: 'acp:light',
                ),
              ),
            ),
            connectionProvider.overrideWith(
              () => _FixedConnectionNotifier(
                const ConnectionStateModel(phase: ConnectionPhase.connected),
              ),
            ),
            chatProvider.overrideWith(
              () => _FixedChatNotifier(
                ChatState(
                  activeSessionId: 'acp:light',
                  entriesBySession: {
                    'acp:light': [
                      UserMessageEntry(
                        id: 'u-light',
                        timestamp: DateTime.utc(2026, 12, 6),
                        text: 'Hi',
                      ),
                      AssistantMessageEntry(
                        id: 'a-light',
                        timestamp: DateTime.utc(2026, 12, 6),
                        text: 'Hello\n\n```dart\nfinal y = 2;\n```',
                      ),
                      PermissionEntry(
                        id: 'p-light',
                        timestamp: DateTime.utc(2026, 12, 6),
                        permission: permission,
                      ),
                    ],
                  },
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: AppleTheme.light(),
            home: const SplitLayout(
              master: SessionsPanel(),
              detail: ChatPane(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('SESSIONS'), findsOneWidget);
      expect(find.text('Light Workspace'), findsWidgets);
      expect(find.text('Approve'), findsOneWidget);
      _expectNoBlueOrIndigo(tester);
    });
  });

  group('PairingScreen iOS 16 Dark & v2 TLS', () {
    testWidgets(
      'renders iOS 16 dark inset grouped sections, TLS auto-toggle, manual override, Test Connection, and submits useTls',
      (tester) async {
        final notifier = _RecordingPairingNotifier();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pairingConfigProvider.overrideWith(() => notifier),
            ],
            child: MaterialApp(
              theme: AppleTheme.dark(),
              home: const PairingScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Pure OLED black canvas & zero blue/indigo.
        final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(
          scaffold.backgroundColor ?? AppleTheme.dark().scaffoldBackgroundColor,
          AppleDarkColors.systemBackground,
        );

        // Uppercase iOS 16 section headers.
        for (final header in ['BRIDGE ADDRESS', 'TRANSPORT & SECURITY']) {
          final headerFinder = find.text(header);
          expect(headerFinder, findsOneWidget);
          final headerText = tester.widget<Text>(headerFinder);
          expect(headerText.style?.fontSize, 13);
          expect(headerText.style?.color, AppleDarkColors.secondaryLabel);
        }

        // #1C1C1E inset grouped containers with 10dp radius.
        final groupedContainers = tester.widgetList<Container>(
          find.byWidgetPredicate((w) {
            if (w is Container && w.decoration is BoxDecoration) {
              final box = w.decoration! as BoxDecoration;
              return box.color == AppleDarkColors.secondarySystemBackground &&
                  box.borderRadius == BorderRadius.circular(10);
            }
            return false;
          }),
        );
        expect(groupedContainers.length, greaterThanOrEqualTo(2));

        // 0.5dp #38383A hairline dividers inside grouped rows.
        expect(
          find.byWidgetPredicate(
            (w) =>
                w is Container &&
                w.color == AppleDarkColors.separator &&
                w.constraints?.maxHeight == 0.5,
          ),
          findsWidgets,
        );

        // TLS switch present, activeTrackColor = AppleDarkColors.systemGreen, starts false.
        expect(find.text('Use HTTPS / WSS (TLS)'), findsOneWidget);
        Switch tlsSwitch() => tester.widget<Switch>(find.byType(Switch));
        expect(tlsSwitch().value, isFalse);
        expect(tlsSwitch().activeTrackColor, AppleDarkColors.systemGreen);

        // Test Connection button present.
        expect(find.widgetWithText(OutlinedButton, 'Test Connection'), findsOneWidget);

        // Primary CTA: ivory Connect to Bridge (#F2F2F7 / #000000).
        final connectButton = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Connect to Bridge'),
        );
        expect(
          connectButton.style?.backgroundColor?.resolve({}),
          AppleDarkColors.accent,
        );
        expect(
          connectButton.style?.foregroundColor?.resolve({}),
          AppleDarkColors.onAccent,
        );

        // Auto-toggles true when entering a *.ts.net host.
        final hostField = find.widgetWithText(TextFormField, 'Bridge Host / IP');
        final portField = find.widgetWithText(TextFormField, 'Port');
        final tokenField = find.widgetWithText(TextFormField, 'Bearer Token');

        await tester.enterText(hostField, 'my-pc.tailnet.ts.net');
        await tester.pump();
        expect(tlsSwitch().value, isTrue);

        // Reverts to false when changing back to LAN IP & port 8787 before manual override.
        await tester.enterText(hostField, '192.168.1.50');
        await tester.pump();
        expect(tlsSwitch().value, isFalse);

        // Auto-toggles true when entering port 443.
        await tester.enterText(portField, '443');
        await tester.pump();
        expect(tlsSwitch().value, isTrue);

        // Manual override OFF sticks even when editing host/port again.
        await tester.tap(find.byType(Switch));
        await tester.pump();
        expect(tlsSwitch().value, isFalse);

        await tester.enterText(hostField, 'other-pc.tailnet.ts.net');
        await tester.pump();
        expect(tlsSwitch().value, isFalse);

        // Manually toggle TLS back ON and submit manual form -> PairingConfig.useTls == true.
        await tester.tap(find.byType(Switch));
        await tester.pump();
        expect(tlsSwitch().value, isTrue);

        await tester.enterText(tokenField, 'secret-token');
        await tester.pump();
        await tester.ensureVisible(find.widgetWithText(FilledButton, 'Connect to Bridge'));
        await tester.tap(find.widgetWithText(FilledButton, 'Connect to Bridge'));
        await tester.pumpAndSettle();

        expect(notifier.pairedConfigs, hasLength(1));
        expect(notifier.pairedConfigs.single.host, 'other-pc.tailnet.ts.net');
        expect(notifier.pairedConfigs.single.port, 443);
        expect(notifier.pairedConfigs.single.token, 'secret-token');
        expect(notifier.pairedConfigs.single.useTls, isTrue);

        _expectNoBlueOrIndigo(tester);
      },
    );

    testWidgets(
      'Test Connection probes /health over HTTPS/HTTP and displays success or error banner',
      (tester) async {
        final requestedUris = <Uri>[];
        var shouldFail = false;
        final mockClient = MockClient((request) async {
          requestedUris.add(request.url);
          if (shouldFail) {
            return http.Response('{"detail":"bridge unavailable"}', 503);
          }
          return http.Response(
            jsonEncode({
              'status': 'ok',
              'version': '2.0.0',
              'epoch': 'ep-42',
              'acp_available': true,
              'desktop_hub_available': false,
            }),
            200,
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pairingConfigProvider.overrideWith(() => _NullPairingNotifier()),
            ],
            child: MaterialApp(
              theme: AppleTheme.dark(),
              home: PairingScreen(httpClient: mockClient),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.widgetWithText(TextFormField, 'Bridge Host / IP'),
          'my-pc.tailnet.ts.net',
        );
        await tester.pump();

        await tester.ensureVisible(
          find.widgetWithText(OutlinedButton, 'Test Connection'),
        );
        await tester.tap(find.widgetWithText(OutlinedButton, 'Test Connection'));
        await tester.pumpAndSettle();

        expect(requestedUris, hasLength(1));
        expect(
          requestedUris.single.toString(),
          'https://my-pc.tailnet.ts.net:8787/health',
        );
        expect(find.text('Connected — v2.0.0, epoch ep-42'), findsOneWidget);

        shouldFail = true;
        await tester.tap(find.widgetWithText(OutlinedButton, 'Test Connection'));
        await tester.pumpAndSettle();

        expect(find.text('Connected — v2.0.0, epoch ep-42'), findsNothing);
        expect(find.textContaining('Bridge error 503'), findsOneWidget);
        _expectNoBlueOrIndigo(tester);
      },
    );

    testWidgets(
      'QR pairing handler delegates v2 URI to pairFromUri and surfaces exchange errors',
      (tester) async {
        final notifier = _RecordingPairingNotifier();
        var rejectCode = false;
        final mockClient = MockClient((request) async {
          expect(request.url.toString(), 'https://my-pc.tailnet.ts.net:8787/v1/pair');
          if (rejectCode) {
            return http.Response('{"detail":"Invalid or expired pairing code"}', 401);
          }
          return http.Response(
            jsonEncode({
              'device_id': 'dev-1',
              'token': 'dev-tok-123',
              'device_name': 'iPad',
            }),
            200,
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              pairingConfigProvider.overrideWith(() => notifier),
            ],
            child: MaterialApp(
              theme: AppleTheme.dark(),
              home: PairingScreen(httpClient: mockClient),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final state = tester.state<PairingScreenState>(find.byType(PairingScreen));
        await state.handlePairingUri(
          'antigravity-rc://pair?v=2&host=my-pc.tailnet.ts.net&port=8787&tls=1&code=one-time-code',
        );
        await tester.pumpAndSettle();

        expect(notifier.pairedConfigs, hasLength(1));
        expect(notifier.pairedConfigs.single.host, 'my-pc.tailnet.ts.net');
        expect(notifier.pairedConfigs.single.port, 8787);
        expect(notifier.pairedConfigs.single.useTls, isTrue);
        expect(notifier.pairedConfigs.single.token, 'dev-tok-123');
        expect(notifier.pairedConfigs.single.deviceId, 'dev-1');

        rejectCode = true;
        await state.handlePairingUri(
          'antigravity-rc://pair?v=2&host=my-pc.tailnet.ts.net&port=8787&tls=1&code=expired-code',
        );
        await tester.pumpAndSettle();

        expect(
          find.textContaining('Pairing code was rejected or expired'),
          findsOneWidget,
        );
      },
    );
  });
}
