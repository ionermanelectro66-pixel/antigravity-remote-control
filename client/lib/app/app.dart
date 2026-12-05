import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/chat/chat_pane.dart';
import '../features/pairing/pairing_screen.dart';
import '../features/sessions/sessions_panel.dart';
import '../shared/apple_motion.dart';
import '../shared/split_layout.dart';
import '../state/providers.dart';

/// Root application widget configuring Apple-inspired light/dark themes,
/// iPadOS background-resume reconnection, and pairing-to-workspace routing.
class AntigravityApp extends ConsumerStatefulWidget {
  const AntigravityApp({super.key});

  @override
  ConsumerState<AntigravityApp> createState() => _AntigravityAppState();
}

class _AntigravityAppState extends ConsumerState<AntigravityApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final paired = ref.read(pairingConfigProvider).value != null;
      if (paired) {
        unawaited(ref.read(connectionProvider.notifier).reconnect());
      }
    }
  }

  ThemeData _buildTheme(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final seed = isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    final scheme = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      surface: isDark ? const Color(0xFF0B0B0D) : const Color(0xFFFFFFFF),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      dividerColor: isDark
          ? Colors.white.withValues(alpha: 0.10)
          : Colors.black.withValues(alpha: 0.08),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pairingAsync = ref.watch(pairingConfigProvider);

    return MaterialApp(
      title: 'Antigravity Remote',
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(Brightness.light),
      darkTheme: _buildTheme(Brightness.dark),
      themeMode: ThemeMode.system,
      home: AppleAdaptiveSwitcher(
        child: pairingAsync.when(
          loading: () => const Scaffold(
            key: ValueKey('loading'),
            body: Center(child: CircularProgressIndicator()),
          ),
          error: (_, _) => const PairingScreen(key: ValueKey('pairing')),
          data: (config) {
            if (config == null) {
              return const PairingScreen(key: ValueKey('pairing'));
            }
            return const SplitLayout(
              key: ValueKey('workspace'),
              title: 'Antigravity',
              master: SessionsPanel(),
              detail: ChatPane(),
            );
          },
        ),
      ),
    );
  }
}
