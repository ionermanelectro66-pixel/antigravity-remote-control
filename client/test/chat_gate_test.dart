import 'dart:async';

import 'package:antigravity_remote_client/core/config.dart';
import 'package:antigravity_remote_client/data/bridge_client.dart';
import 'package:antigravity_remote_client/data/bridge_socket.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:antigravity_remote_client/features/chat/chat_pane.dart';
import 'package:antigravity_remote_client/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeBridgeRestClient implements BridgeRestClient {
  _FakeBridgeRestClient({
    required this.sessionsToReturn,
    this.respondCompleter,
    this.listSessionsError,
  });

  List<SessionItem> sessionsToReturn;
  Completer<void>? respondCompleter;
  Object? listSessionsError;

  final List<({String sessionId, String requestId, PermissionDecision decision})>
      permissionCalls = [];
  int listSessionsCallCount = 0;

  @override
  PairingConfig get config => const PairingConfig(
        host: '192.168.1.50',
        port: 8787,
        token: 'test-token',
      );

  @override
  Duration get timeout => AppConfig.httpTimeout;

  @override
  Future<({List<SessionItem> items, int revision})> listSessions() async {
    listSessionsCallCount += 1;
    final error = listSessionsError;
    if (error != null) {
      throw error;
    }
    return (items: sessionsToReturn, revision: 1);
  }

  @override
  Future<void> respondPermission({
    required String sessionId,
    required String requestId,
    required PermissionDecision decision,
    required String clientRequestId,
  }) async {
    permissionCalls.add((
      sessionId: sessionId,
      requestId: requestId,
      decision: decision,
    ));
    final completer = respondCompleter;
    if (completer != null) {
      await completer.future;
    }
  }

  @override
  Future<void> cancelSession(String sessionId) async {}

  @override
  Future<void> closeSession(String sessionId) async {}

  @override
  Future<SessionItem> createAcpSession({
    required String clientRequestId,
    required String cwd,
    String? prompt,
    String? model,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<Map<String, dynamic>> health() async => {'ok': true};

  @override
  Future<List<String>> listWorkspaces() async => const ['D:\\Projects'];

  @override
  Future<bool> sendPrompt({
    required String sessionId,
    required String clientMsgId,
    required String text,
  }) async =>
      true;

  @override
  Future<({int revision, int synced})> syncDesktopSessions() async =>
      (revision: 1, synced: 0);

  @override
  void close() {}
}

class _FakeBridgeSocket implements BridgeSocket {
  final _phaseController = StreamController<ConnectionPhase>.broadcast();
  final _eventsController = StreamController<WsEnvelope>.broadcast();
  ConnectionPhase _phase = ConnectionPhase.connected;
  final List<String?> subscriptions = [];
  int reconnectCount = 0;

  @override
  Duration get authTimeout => AppConfig.wsAuthTimeout;

  @override
  PairingConfig get config => const PairingConfig(
        host: '192.168.1.50',
        port: 8787,
        token: 'test-token',
      );

  @override
  Stream<WsEnvelope> get events => _eventsController.stream;

  @override
  WsEventHandler? get onEvent => null;

  @override
  void Function(ConnectionPhase phase)? get onPhaseChanged => null;

  @override
  ReplayResetHandler? get onReplayReset => null;

  @override
  void Function(String epoch)? get onEpochChanged => null;

  @override
  String? get currentEpoch => null;

  @override
  Stream<String> get epochChanges => const Stream<String>.empty();

  @override
  bool get hasSubscription => subscriptions.isNotEmpty;

  @override
  void resetAllSeq() {}

  @override
  ConnectionPhase get phase => _phase;

  @override
  Stream<ConnectionPhase> get phases => _phaseController.stream;

  @override
  Duration get pingInterval => AppConfig.wsPingInterval;

  @override
  Future<void> connect() async {
    _phase = ConnectionPhase.connected;
    _phaseController.add(_phase);
  }

  @override
  Future<void> disconnect() async {
    _phase = ConnectionPhase.disconnected;
    _phaseController.add(_phase);
  }

  @override
  Future<void> dispose() async {
    await _phaseController.close();
    await _eventsController.close();
  }

  @override
  int lastSeqFor(String sessionId) => 0;

  @override
  Future<void> reconnect() async {
    reconnectCount += 1;
    _phase = ConnectionPhase.connected;
    _phaseController.add(_phase);
  }

  @override
  void sendCancel({required String sessionId, String? clientMsgId}) {}

  @override
  void sendInput({
    required String sessionId,
    required String text,
    String? clientMsgId,
  }) {}

  @override
  void sendPermissionDecision({
    required String sessionId,
    required String requestId,
    required PermissionDecision decision,
    String? clientMsgId,
  }) {}

  @override
  void subscribe(String? sessionId, {int? lastSeq}) {
    subscriptions.add(sessionId);
  }
}

class _FixedPairingNotifier extends PairingConfigNotifier {
  _FixedPairingNotifier(this._config);
  final PairingConfig _config;

  @override
  Future<PairingConfig?> build() async => _config;
}

void main() {
  const testConfig = PairingConfig(
    host: '192.168.1.50',
    port: 8787,
    token: 'test-token',
  );

  testWidgets(
    'tapping Approve sends exactly one approve decision and locks duplicate taps while resolving',
    (tester) async {
      final permission = PendingPermission(
        requestId: 'req-1',
        callId: 'call-1',
        toolName: 'run_command',
        description: 'Run flutter test',
        args: const {'command': 'flutter test'},
      );
      final session = SessionItem(
        sessionId: 'acp:1',
        source: SessionSource.acp,
        nativeId: '1',
        state: SessionState.awaitingPermission,
        title: 'Test ACP Session',
        cwd: 'D:\\Projects\\app',
        updatedAt: DateTime.utc(2026, 12, 6),
        pendingPermissions: [permission],
      );

      final respondCompleter = Completer<void>();
      final fakeClient = _FakeBridgeRestClient(
        sessionsToReturn: [session],
        respondCompleter: respondCompleter,
      );
      final fakeSocket = _FakeBridgeSocket();
      addTearDown(fakeSocket.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pairingConfigProvider.overrideWith(
              () => _FixedPairingNotifier(testConfig),
            ),
            bridgeClientProvider.overrideWithValue(fakeClient),
            bridgeSocketProvider.overrideWithValue(fakeSocket),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: ChatPane(),
            ),
          ),
        ),
      );

      // Allow initial async loadSessions + selectSession to settle.
      await tester.pumpAndSettle();

      expect(find.text('run_command'), findsOneWidget);
      final approveButton = find.widgetWithText(FilledButton, 'Approve');
      expect(approveButton, findsOneWidget);

      // Tap Approve twice rapidly while in-flight.
      await tester.tap(approveButton);
      await tester.pump();
      await tester.tap(find.text('Approving…').first, warnIfMissed: false);
      await tester.pump();

      expect(fakeClient.permissionCalls, hasLength(1));
      expect(fakeClient.permissionCalls.single, (
        sessionId: 'acp:1',
        requestId: 'req-1',
        decision: PermissionDecision.approve,
      ));

      // Verify Deny button is also disabled while resolving.
      final denyButton = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'Deny'),
      );
      expect(denyButton.onPressed, isNull);

      // Complete the permission call and verify resolved state renders.
      respondCompleter.complete();
      await tester.pumpAndSettle();

      expect(find.text('Approved'), findsOneWidget);
    },
  );

  testWidgets(
    'LocalNetworkException renders actionable error banner with Retry button',
    (tester) async {
      final fakeClient = _FakeBridgeRestClient(
        sessionsToReturn: const [],
        listSessionsError: const LocalNetworkException(
          'Cannot reach bridge at 192.168.1.50:8787. Verify Local Network permission in iPadOS Settings.',
        ),
      );
      final fakeSocket = _FakeBridgeSocket();
      addTearDown(fakeSocket.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            pairingConfigProvider.overrideWith(
              () => _FixedPairingNotifier(testConfig),
            ),
            bridgeClientProvider.overrideWithValue(fakeClient),
            bridgeSocketProvider.overrideWithValue(fakeSocket),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: ChatPane(),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.textContaining('Local Network'), findsOneWidget);
      final retryButton = find.widgetWithText(TextButton, 'Retry');
      expect(retryButton, findsOneWidget);

      final callsBeforeRetry = fakeClient.listSessionsCallCount;
      fakeClient.listSessionsError = null;
      await tester.tap(retryButton);
      await tester.pumpAndSettle();

      expect(fakeClient.listSessionsCallCount, greaterThan(callsBeforeRetry));
      expect(find.textContaining('Local Network'), findsNothing);
    },
  );
}
