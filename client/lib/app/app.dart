import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/chat/chat_pane.dart';
import '../features/pairing/pairing_screen.dart';
import '../features/sessions/sessions_panel.dart';
import '../shared/apple_motion.dart';
import '../shared/apple_theme.dart';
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

  @override
  Widget build(BuildContext context) {
    final pairingAsync = ref.watch(pairingConfigProvider);

    return MaterialApp(
      title: 'Antigravity Remote',
      debugShowCheckedModeBanner: false,
      theme: AppleTheme.light(),
      darkTheme: AppleTheme.dark(),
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
