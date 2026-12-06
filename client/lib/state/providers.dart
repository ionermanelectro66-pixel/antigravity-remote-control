import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../data/bridge_client.dart';
import '../data/bridge_socket.dart';
import '../data/pairing_store.dart';
import '../domain/models.dart';

/// Persistence store for pairing settings.
final pairingStoreProvider = Provider<PairingStore>((ref) => PairingStore());

/// Manages the persisted [PairingConfig].
final pairingConfigProvider =
    AsyncNotifierProvider<PairingConfigNotifier, PairingConfig?>(
  PairingConfigNotifier.new,
);

class PairingConfigNotifier extends AsyncNotifier<PairingConfig?> {
  @override
  Future<PairingConfig?> build() async {
    return ref.watch(pairingStoreProvider).load();
  }

  Future<void> pair(PairingConfig config) async {
    final store = ref.read(pairingStoreProvider);
    await store.save(config);
    state = AsyncData(config);
  }

  /// Parses a `v1` or `v2` pairing URI, performing `/v1/pair` code exchange
  /// for `v2`, then saves and activates the resulting [PairingConfig].
  Future<PairingConfig> pairFromUri(
    String raw, {
    String deviceName = 'iPad',
    http.Client? httpClient,
  }) async {
    final payload = PairingUriPayload.parse(raw);
    final PairingConfig config;
    if (payload.version == PairingUriVersion.v2) {
      config = await BridgeRestClient.exchangePairingCode(
        host: payload.host,
        port: payload.port,
        useTls: payload.useTls,
        code: payload.code!,
        deviceName: deviceName,
        httpClient: httpClient,
      );
    } else {
      config = PairingConfig(
        host: payload.host,
        port: payload.port,
        token: payload.token!,
        useTls: payload.useTls,
      );
    }
    await pair(config);
    return config;
  }

  Future<void> unpair() async {
    final store = ref.read(pairingStoreProvider);
    await store.clear();
    state = const AsyncData(null);
  }
}

/// REST client bound to the active [PairingConfig].
final bridgeClientProvider = Provider<BridgeRestClient?>((ref) {
  final config = ref.watch(pairingConfigProvider).value;
  if (config == null) {
    return null;
  }
  final client = BridgeRestClient(config: config);
  ref.onDispose(client.close);
  return client;
});

/// WebSocket client bound to the active [PairingConfig].
final bridgeSocketProvider = Provider<BridgeSocket?>((ref) {
  final config = ref.watch(pairingConfigProvider).value;
  if (config == null) {
    return null;
  }
  final socket = BridgeSocket(config: config);
  ref.onDispose(() {
    unawaited(socket.dispose());
  });
  return socket;
});

/// Connection status state for the WebSocket & bridge reachability.
class ConnectionStateModel {
  const ConnectionStateModel({
    this.phase = ConnectionPhase.disconnected,
    this.errorMessage,
    this.isLocalNetworkError = false,
  });

  final ConnectionPhase phase;
  final String? errorMessage;
  final bool isLocalNetworkError;

  ConnectionStateModel copyWith({
    ConnectionPhase? phase,
    String? errorMessage,
    bool clearError = false,
    bool? isLocalNetworkError,
  }) {
    return ConnectionStateModel(
      phase: phase ?? this.phase,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      isLocalNetworkError: isLocalNetworkError ?? this.isLocalNetworkError,
    );
  }
}

final connectionProvider =
    NotifierProvider<ConnectionNotifier, ConnectionStateModel>(
  ConnectionNotifier.new,
);

class ConnectionNotifier extends Notifier<ConnectionStateModel> {
  static const Duration minBackoffDelay = Duration(milliseconds: 500);
  static const Duration maxBackoffDelay = Duration(seconds: 30);
  static final math.Random _sharedRandom = math.Random();

  Timer? _retryTimer;
  int _retryAttempt = 0;
  bool _manuallyDisconnected = false;
  bool _isConnecting = false;
  bool _isActive = false;
  bool _epochChangedInAttempt = false;
  Future<void>? _pendingEpochReload;
  int _generation = 0;

  /// Computes a bounded exponential backoff duration (`500ms` -> `30s`) with jitter.
  static Duration computeBackoffDelay(int attempt, {math.Random? random}) {
    final safeAttempt = attempt < 0 ? 0 : (attempt > 10 ? 10 : attempt);
    final rawBaseMs = minBackoffDelay.inMilliseconds * (1 << safeAttempt);
    final cappedBaseMs = math.min(rawBaseMs, maxBackoffDelay.inMilliseconds);
    final rng = random ?? _sharedRandom;
    final minMs = math.max(
      minBackoffDelay.inMilliseconds,
      (cappedBaseMs * 0.8).round(),
    );
    final maxMs = math.min(
      maxBackoffDelay.inMilliseconds,
      (cappedBaseMs * 1.2).round(),
    );
    final delayMs =
        minMs + (maxMs > minMs ? rng.nextInt(maxMs - minMs + 1) : 0);
    return Duration(milliseconds: delayMs);
  }

  @override
  ConnectionStateModel build() {
    _cancelRetry();
    _retryAttempt = 0;
    _manuallyDisconnected = false;
    _isConnecting = false;
    _epochChangedInAttempt = false;
    _pendingEpochReload = null;
    _generation += 1;
    _isActive = true;

    final socket = ref.watch(bridgeSocketProvider);
    if (socket == null) {
      ref.onDispose(() {
        _isActive = false;
        _generation += 1;
        _cancelRetry();
      });
      return const ConnectionStateModel();
    }

    final phaseSub = socket.phases.listen((phase) {
      if (!_isActive) {
        return;
      }
      if (phase == ConnectionPhase.disconnected &&
          state.phase == ConnectionPhase.error &&
          _retryTimer != null) {
        return;
      }
      state = state.copyWith(
        phase: phase,
        clearError: phase == ConnectionPhase.connected,
        isLocalNetworkError:
            phase == ConnectionPhase.connected ? false : null,
      );
      if (phase == ConnectionPhase.connected) {
        _retryAttempt = 0;
        _cancelRetry();
      } else if (!_manuallyDisconnected &&
          !_isConnecting &&
          _retryTimer == null &&
          (phase == ConnectionPhase.disconnected ||
              phase == ConnectionPhase.error)) {
        _scheduleReconnect();
      }
    });

    final epochSub = socket.epochChanges.listen((epoch) {
      if (!_isActive) {
        return;
      }
      _handleEpochChanged(socket, epoch);
    });

    ref.onDispose(() {
      _isActive = false;
      _generation += 1;
      _cancelRetry();
      unawaited(phaseSub.cancel());
      unawaited(epochSub.cancel());
    });

    final scheduledGen = _generation;
    Future.microtask(() {
      if (_isActive && !_manuallyDisconnected && scheduledGen == _generation) {
        unawaited(connect());
      }
    });
    return ConnectionStateModel(phase: socket.phase);
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _scheduleReconnect() {
    if (!_isActive || _manuallyDisconnected) {
      return;
    }
    _cancelRetry();
    final delay = computeBackoffDelay(_retryAttempt);
    _retryAttempt += 1;
    final scheduledGen = _generation;
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (!_isActive || _manuallyDisconnected || scheduledGen != _generation) {
        return;
      }
      unawaited(_runReconnect(resetBackoff: false));
    });
  }

  void _handleEpochChanged(BridgeSocket socket, String epoch) {
    _epochChangedInAttempt = true;
    socket.resetAllSeq();
    unawaited(_persistLastEpoch(epoch));
    _pendingEpochReload = _reloadSessionsSafely();
  }

  Future<void> _reloadSessionsSafely() async {
    try {
      await ref.read(sessionsProvider.notifier).loadSessions();
    } catch (_) {
      // SessionsNotifier surfaces its own error state.
    }
  }

  Future<void> _persistLastEpoch(String epoch) async {
    final trimmed = epoch.trim();
    if (trimmed.isEmpty || !_isActive) {
      return;
    }
    final inMemory = ref.read(pairingConfigProvider).value;
    if (inMemory == null) {
      return;
    }
    try {
      final store = ref.read(pairingStoreProvider);
      final base = await store.load() ?? inMemory;
      if (!_isActive || ref.read(pairingConfigProvider).value == null) {
        return;
      }
      if (base.lastEpoch == trimmed) {
        return;
      }
      await store.save(base.copyWith(lastEpoch: trimmed));
    } catch (_) {
      // Ignore persistence errors (e.g. unmocked SharedPreferences in tests).
    }
  }

  Future<void> connect() {
    if (_isConnecting) {
      return Future<void>.value();
    }
    return _executeConnectionAttempt(
      pendingPhase: ConnectionPhase.connecting,
      action: (socket) => socket.connect(),
      forceSubscribe: true,
      reloadSessionsWhenEpochUnchanged: false,
    );
  }

  Future<void> reconnect() => _runReconnect(resetBackoff: true);

  Future<void> _runReconnect({required bool resetBackoff}) {
    return _executeConnectionAttempt(
      pendingPhase: ConnectionPhase.reconnecting,
      action: (socket) => socket.reconnect(),
      forceSubscribe: false,
      reloadSessionsWhenEpochUnchanged: true,
      resetBackoff: resetBackoff,
    );
  }

  Future<void> _executeConnectionAttempt({
    required ConnectionPhase pendingPhase,
    required Future<void> Function(BridgeSocket socket) action,
    required bool forceSubscribe,
    required bool reloadSessionsWhenEpochUnchanged,
    bool resetBackoff = false,
  }) async {
    final socket = ref.read(bridgeSocketProvider);
    if (socket == null || !_isActive) {
      return;
    }
    _manuallyDisconnected = false;
    _cancelRetry();
    if (resetBackoff) {
      _retryAttempt = 0;
    }
    _isConnecting = true;
    _epochChangedInAttempt = false;
    _pendingEpochReload = null;
    final gen = ++_generation;
    try {
      state = state.copyWith(
        phase: pendingPhase,
        clearError: true,
        isLocalNetworkError: false,
      );
      await action(socket);
      if (!_isActive || gen != _generation || _manuallyDisconnected) {
        return;
      }
      if (forceSubscribe || !socket.hasSubscription) {
        final selectedId = ref.read(sessionsProvider).selectedSessionId;
        socket.subscribe(selectedId);
      }
      final epoch = socket.currentEpoch;
      if (epoch != null && epoch.isNotEmpty && !_epochChangedInAttempt) {
        unawaited(_persistLastEpoch(epoch));
      }
      _retryAttempt = 0;
      _cancelRetry();
      state = state.copyWith(
        phase: ConnectionPhase.connected,
        clearError: true,
        isLocalNetworkError: false,
      );
      final pendingReload = _pendingEpochReload;
      _pendingEpochReload = null;
      if (pendingReload != null) {
        await pendingReload;
      } else if (reloadSessionsWhenEpochUnchanged) {
        await ref.read(sessionsProvider.notifier).loadSessions();
      }
    } catch (error) {
      if (!_isActive || gen != _generation || _manuallyDisconnected) {
        return;
      }
      _handleConnectionError(error);
      _scheduleReconnect();
    } finally {
      if (gen == _generation) {
        _isConnecting = false;
      }
    }
  }

  Future<void> disconnect() async {
    _manuallyDisconnected = true;
    _generation += 1;
    _isConnecting = false;
    _cancelRetry();
    final socket = ref.read(bridgeSocketProvider);
    if (socket == null) {
      state = const ConnectionStateModel(phase: ConnectionPhase.disconnected);
      return;
    }
    await socket.disconnect();
    if (_isActive) {
      state = const ConnectionStateModel(phase: ConnectionPhase.disconnected);
    }
  }

  void _handleConnectionError(Object error) {
    final isLocalNet = error is LocalNetworkException ||
        error is SocketException ||
        error is TimeoutException;
    final message = switch (error) {
      LocalNetworkException(:final message) => message,
      SocketException(:final message) =>
        'Cannot reach bridge ($message). Verify Wi-Fi/Tailscale and iPadOS Local Network access.',
      TimeoutException() =>
        'Connection timed out. Check your PC bridge and iPadOS Local Network permission.',
      _ => error.toString(),
    };
    state = ConnectionStateModel(
      phase: ConnectionPhase.error,
      errorMessage: message,
      isLocalNetworkError: isLocalNet,
    );
  }
}

/// Allowed workspace paths reported by `GET /v1/workspaces`.
final workspacesProvider =
    NotifierProvider<WorkspacesNotifier, AsyncValue<List<String>>>(
  WorkspacesNotifier.new,
);

class WorkspacesNotifier extends Notifier<AsyncValue<List<String>>> {
  @override
  AsyncValue<List<String>> build() {
    final client = ref.watch(bridgeClientProvider);
    if (client == null) {
      return const AsyncData(<String>[]);
    }
    Future.microtask(refresh);
    return const AsyncLoading();
  }

  Future<void> refresh() async {
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      state = const AsyncData(<String>[]);
      return;
    }
    state = const AsyncLoading();
    state = await AsyncValue.guard(client.listWorkspaces);
  }
}

/// State of ACP and Desktop sessions.
class SessionsState {
  const SessionsState({
    this.items = const [],
    this.selectedSessionId,
    this.revision = 0,
    this.isLoading = false,
    this.isSyncingDesktop = false,
    this.errorMessage,
    this.isLocalNetworkError = false,
  });

  final List<SessionItem> items;
  final String? selectedSessionId;
  final int revision;
  final bool isLoading;
  final bool isSyncingDesktop;
  final String? errorMessage;
  final bool isLocalNetworkError;

  SessionItem? get selectedSession {
    final id = selectedSessionId;
    if (id == null) {
      return null;
    }
    for (final item in items) {
      if (item.sessionId == id) {
        return item;
      }
    }
    return null;
  }

  SessionsState copyWith({
    List<SessionItem>? items,
    String? selectedSessionId,
    bool clearSelected = false,
    int? revision,
    bool? isLoading,
    bool? isSyncingDesktop,
    String? errorMessage,
    bool clearError = false,
    bool? isLocalNetworkError,
  }) {
    return SessionsState(
      items: items ?? this.items,
      selectedSessionId:
          clearSelected ? null : (selectedSessionId ?? this.selectedSessionId),
      revision: revision ?? this.revision,
      isLoading: isLoading ?? this.isLoading,
      isSyncingDesktop: isSyncingDesktop ?? this.isSyncingDesktop,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      isLocalNetworkError: isLocalNetworkError ?? this.isLocalNetworkError,
    );
  }
}

final sessionsProvider =
    NotifierProvider<SessionsNotifier, SessionsState>(SessionsNotifier.new);

class SessionsNotifier extends Notifier<SessionsState> {
  @override
  SessionsState build() {
    final client = ref.watch(bridgeClientProvider);
    final socket = ref.watch(bridgeSocketProvider);

    if (socket != null) {
      final sub = socket.events.listen(_handleWsEnvelope);
      ref.onDispose(sub.cancel);
    }

    if (client != null) {
      Future.microtask(loadSessions);
    }

    return const SessionsState();
  }

  void _handleWsEnvelope(WsEnvelope envelope) {
    final event = envelope.toChatEvent();
    switch (event.type) {
      case ChatEventType.sessionsSync:
        final items = event.sessions;
        if (items != null) {
          _applySessions(items, revision: event.revision ?? state.revision);
        }
      case ChatEventType.sessionState:
        final sid = event.sessionId;
        final nextState = event.sessionState;
        if (sid != null && nextState != null) {
          final updated = state.items.map((item) {
            if (item.sessionId != sid) {
              return item;
            }
            return SessionItem(
              sessionId: item.sessionId,
              source: item.source,
              nativeId: item.nativeId,
              state: nextState,
              title: item.title,
              cwd: item.cwd,
              updatedAt: DateTime.now().toUtc(),
              pendingPermissions: item.pendingPermissions,
            );
          }).toList(growable: false);
          state = state.copyWith(items: updated);
        }
      default:
        break;
    }
  }

  void _applySessions(List<SessionItem> items, {required int revision}) {
    final currentId = state.selectedSessionId;
    final hasCurrent =
        currentId != null && items.any((s) => s.sessionId == currentId);
    final nextSelected =
        hasCurrent ? currentId : (items.isNotEmpty ? items.first.sessionId : null);

    state = state.copyWith(
      items: items,
      revision: revision,
      selectedSessionId: nextSelected,
      clearSelected: nextSelected == null,
      isLoading: false,
      clearError: true,
      isLocalNetworkError: false,
    );

    if (nextSelected != null) {
      final selected = items.firstWhere((s) => s.sessionId == nextSelected);
      ref.read(chatProvider.notifier).attachSession(selected);
      if (nextSelected != currentId) {
        _subscribeQuietly(nextSelected);
      }
    }
  }

  void _subscribeQuietly(String? sessionId) {
    final socket = ref.read(bridgeSocketProvider);
    if (socket == null || socket.phase != ConnectionPhase.connected) {
      return;
    }
    try {
      socket.subscribe(sessionId);
    } catch (_) {
      // Socket might be reconnecting; connectionProvider will resubscribe.
    }
  }

  Future<void> loadSessions() async {
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }
    state = state.copyWith(
      isLoading: true,
      clearError: true,
      isLocalNetworkError: false,
    );
    try {
      final result = await client.listSessions();
      _applySessions(result.items, revision: result.revision);
    } on LocalNetworkException catch (e) {
      state = state.copyWith(
        isLoading: false,
        errorMessage: e.message,
        isLocalNetworkError: true,
      );
    } on BridgeApiException catch (e) {
      state = state.copyWith(
        isLoading: false,
        errorMessage: e.message,
        isLocalNetworkError: false,
      );
    } catch (e) {
      state = state.copyWith(
        isLoading: false,
        errorMessage: e.toString(),
        isLocalNetworkError: false,
      );
    }
  }

  void selectSession(String sessionId) {
    final match = state.items.where((s) => s.sessionId == sessionId).firstOrNull;
    state = state.copyWith(selectedSessionId: sessionId);
    if (match != null) {
      ref.read(chatProvider.notifier).attachSession(match);
    }
    _subscribeQuietly(sessionId);
  }

  Future<SessionItem?> createAcpSession({
    required String cwd,
    String? prompt,
    String? model,
  }) async {
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return null;
    }
    final reqId = 'acp-req-${DateTime.now().microsecondsSinceEpoch}';
    final session = await client.createAcpSession(
      clientRequestId: reqId,
      cwd: cwd,
      prompt: (prompt != null && prompt.trim().isNotEmpty) ? prompt.trim() : null,
      model: model,
    );

    final updated = [
      session,
      ...state.items.where((item) => item.sessionId != session.sessionId),
    ];
    state = state.copyWith(
      items: updated,
      selectedSessionId: session.sessionId,
      clearError: true,
      isLocalNetworkError: false,
    );
    ref.read(chatProvider.notifier).attachSession(session);
    if (prompt != null && prompt.trim().isNotEmpty) {
      ref.read(chatProvider.notifier).recordLocalUserMessage(
            session.sessionId,
            prompt.trim(),
          );
    }
    _subscribeQuietly(session.sessionId);
    return session;
  }

  Future<void> syncDesktopSessions() async {
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }
    state = state.copyWith(isSyncingDesktop: true, clearError: true);
    try {
      await client.syncDesktopSessions();
      await loadSessions();
    } on LocalNetworkException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: true,
      );
    } on BridgeApiException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: false,
      );
    } finally {
      state = state.copyWith(isSyncingDesktop: false);
    }
  }

  Future<void> closeSession(String sessionId) async {
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }
    await client.closeSession(sessionId);
    await loadSessions();
  }
}

/// Sealed hierarchy for timeline entries displayed inside [ChatPane].
sealed class ChatEntry {
  const ChatEntry({required this.id, required this.timestamp});

  final String id;
  final DateTime timestamp;
}

final class UserMessageEntry extends ChatEntry {
  const UserMessageEntry({
    required super.id,
    required super.timestamp,
    required this.text,
  });

  final String text;
}

final class AssistantMessageEntry extends ChatEntry {
  const AssistantMessageEntry({
    required super.id,
    required super.timestamp,
    required this.text,
    this.isStreaming = false,
  });

  final String text;
  final bool isStreaming;

  AssistantMessageEntry copyWith({String? text, bool? isStreaming}) {
    return AssistantMessageEntry(
      id: id,
      timestamp: timestamp,
      text: text ?? this.text,
      isStreaming: isStreaming ?? this.isStreaming,
    );
  }
}

final class ThoughtEntry extends ChatEntry {
  const ThoughtEntry({
    required super.id,
    required super.timestamp,
    required this.text,
  });

  final String text;

  ThoughtEntry copyWith({String? text}) {
    return ThoughtEntry(
      id: id,
      timestamp: timestamp,
      text: text ?? this.text,
    );
  }
}

final class ToolCallEntry extends ChatEntry {
  const ToolCallEntry({
    required super.id,
    required super.timestamp,
    required this.callId,
    required this.toolName,
    required this.status,
    this.args = const {},
    this.outputPreview,
  });

  final String callId;
  final String toolName;
  final String status;
  final Map<String, dynamic> args;
  final String? outputPreview;

  ToolCallEntry copyWith({
    String? toolName,
    String? status,
    Map<String, dynamic>? args,
    String? outputPreview,
  }) {
    return ToolCallEntry(
      id: id,
      timestamp: timestamp,
      callId: callId,
      toolName: toolName ?? this.toolName,
      status: status ?? this.status,
      args: args ?? this.args,
      outputPreview: outputPreview ?? this.outputPreview,
    );
  }
}

final class PermissionEntry extends ChatEntry {
  const PermissionEntry({
    required super.id,
    required super.timestamp,
    required this.permission,
    this.errorMessage,
  });

  final PendingPermission permission;
  final String? errorMessage;

  PermissionEntry copyWith({
    PendingPermission? permission,
    String? errorMessage,
    bool clearError = false,
  }) {
    return PermissionEntry(
      id: id,
      timestamp: timestamp,
      permission: permission ?? this.permission,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

final class SystemNoticeEntry extends ChatEntry {
  const SystemNoticeEntry({
    required super.id,
    required super.timestamp,
    required this.message,
    this.isError = false,
  });

  final String message;
  final bool isError;
}

class ChatState {
  const ChatState({
    this.activeSessionId,
    this.entriesBySession = const {},
    this.resolvingPermissions = const {},
    this.isSending = false,
    this.isCancelling = false,
    this.errorMessage,
    this.isLocalNetworkError = false,
  });

  final String? activeSessionId;
  final Map<String, List<ChatEntry>> entriesBySession;
  final Set<String> resolvingPermissions;
  final bool isSending;
  final bool isCancelling;
  final String? errorMessage;
  final bool isLocalNetworkError;

  List<ChatEntry> entriesFor(String? sessionId) {
    if (sessionId == null) {
      return const [];
    }
    return entriesBySession[sessionId] ?? const [];
  }

  ChatState copyWith({
    String? activeSessionId,
    Map<String, List<ChatEntry>>? entriesBySession,
    Set<String>? resolvingPermissions,
    bool? isSending,
    bool? isCancelling,
    String? errorMessage,
    bool clearError = false,
    bool? isLocalNetworkError,
  }) {
    return ChatState(
      activeSessionId: activeSessionId ?? this.activeSessionId,
      entriesBySession: entriesBySession ?? this.entriesBySession,
      resolvingPermissions: resolvingPermissions ?? this.resolvingPermissions,
      isSending: isSending ?? this.isSending,
      isCancelling: isCancelling ?? this.isCancelling,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      isLocalNetworkError: isLocalNetworkError ?? this.isLocalNetworkError,
    );
  }
}

final chatProvider =
    NotifierProvider<ChatNotifier, ChatState>(ChatNotifier.new);

class ChatNotifier extends Notifier<ChatState> {
  int _counter = 0;

  String _nextId(String prefix) {
    _counter += 1;
    return '$prefix-${DateTime.now().microsecondsSinceEpoch}-$_counter';
  }

  @override
  ChatState build() {
    final socket = ref.watch(bridgeSocketProvider);
    if (socket != null) {
      final sub = socket.events.listen(_handleWsEnvelope);
      ref.onDispose(sub.cancel);
    }
    return const ChatState();
  }

  void attachSession(SessionItem session) {
    final sid = session.sessionId;
    final current = List<ChatEntry>.from(state.entriesFor(sid));
    _mergePendingPermissions(current, session.pendingPermissions);
    state = state.copyWith(
      activeSessionId: sid,
      entriesBySession: {
        ...state.entriesBySession,
        sid: List<ChatEntry>.unmodifiable(current),
      },
    );
  }

  void recordLocalUserMessage(String sessionId, String text) {
    final current = List<ChatEntry>.from(state.entriesFor(sessionId));
    _finalizeStreamingAssistant(current);
    current.add(
      UserMessageEntry(
        id: _nextId('user'),
        timestamp: DateTime.now().toUtc(),
        text: text,
      ),
    );
    state = state.copyWith(
      entriesBySession: {
        ...state.entriesBySession,
        sessionId: List<ChatEntry>.unmodifiable(current),
      },
    );
  }

  void _handleWsEnvelope(WsEnvelope envelope) {
    final event = envelope.toChatEvent();
    final sid = event.sessionId;
    if (sid == null || sid.isEmpty) {
      return;
    }

    final current = List<ChatEntry>.from(state.entriesFor(sid));

    switch (event.type) {
      case ChatEventType.streamDelta:
        final chunk = event.text ?? '';
        if (chunk.isNotEmpty) {
          if (current.isNotEmpty && current.last is AssistantMessageEntry) {
            final last = current.last as AssistantMessageEntry;
            if (last.isStreaming) {
              current[current.length - 1] = last.copyWith(
                text: '${last.text}$chunk',
              );
            } else {
              current.add(
                AssistantMessageEntry(
                  id: _nextId('assistant'),
                  timestamp: DateTime.now().toUtc(),
                  text: chunk,
                  isStreaming: true,
                ),
              );
            }
          } else {
            current.add(
              AssistantMessageEntry(
                id: _nextId('assistant'),
                timestamp: DateTime.now().toUtc(),
                text: chunk,
                isStreaming: true,
              ),
            );
          }
        }

      case ChatEventType.thought:
        final chunk = event.text ?? '';
        if (chunk.isNotEmpty) {
          if (current.isNotEmpty && current.last is ThoughtEntry) {
            final last = current.last as ThoughtEntry;
            current[current.length - 1] = last.copyWith(
              text: '${last.text}$chunk',
            );
          } else {
            _finalizeStreamingAssistant(current);
            current.add(
              ThoughtEntry(
                id: _nextId('thought'),
                timestamp: DateTime.now().toUtc(),
                text: chunk,
              ),
            );
          }
        }

      case ChatEventType.toolCall:
        _finalizeStreamingAssistant(current);
        final callId = event.callId ?? _nextId('call');
        final idx = current.indexWhere(
          (entry) => entry is ToolCallEntry && entry.callId == callId,
        );
        if (idx >= 0) {
          final existing = current[idx] as ToolCallEntry;
          current[idx] = existing.copyWith(
            toolName: event.toolName ?? existing.toolName,
            status: event.toolStatus ?? existing.status,
            args: (event.args != null && event.args!.isNotEmpty)
                ? event.args
                : existing.args,
            outputPreview: event.outputPreview ?? existing.outputPreview,
          );
        } else {
          current.add(
            ToolCallEntry(
              id: _nextId('tool'),
              timestamp: DateTime.now().toUtc(),
              callId: callId,
              toolName: event.toolName ?? 'tool',
              status: event.toolStatus ?? 'running',
              args: event.args ?? const {},
              outputPreview: event.outputPreview,
            ),
          );
        }

      case ChatEventType.permissionRequest:
        _finalizeStreamingAssistant(current);
        final perm = event.permission;
        if (perm != null) {
          _upsertPermission(current, perm);
        }

      case ChatEventType.permissionResponse:
        final reqId = event.requestId;
        if (reqId != null) {
          final idx = current.indexWhere(
            (e) => e is PermissionEntry && e.permission.requestId == reqId,
          );
          if (idx >= 0) {
            final entry = current[idx] as PermissionEntry;
            final old = entry.permission;
            current[idx] = entry.copyWith(
              permission: PendingPermission(
                requestId: old.requestId,
                callId: old.callId,
                toolName: old.toolName,
                description: old.description,
                args: old.args,
                expiresAt: old.expiresAt,
                decision: event.decision ?? old.decision,
                status: event.permissionStatus ?? PermissionStatus.resolved,
              ),
              clearError: true,
            );
          }
          final nextResolving = Set<String>.from(state.resolvingPermissions)
            ..remove(reqId);
          state = state.copyWith(resolvingPermissions: nextResolving);
        }

      case ChatEventType.sessionState:
        if (event.sessionState != SessionState.running) {
          _finalizeStreamingAssistant(current);
        }

      case ChatEventType.replayReset:
        _finalizeStreamingAssistant(current);
        _mergePendingPermissions(current, event.pendingPermissions);
        current.add(
          SystemNoticeEntry(
            id: _nextId('notice'),
            timestamp: DateTime.now().toUtc(),
            message: 'History synchronized after reconnect.',
          ),
        );
        unawaited(ref.read(sessionsProvider.notifier).loadSessions());

      case ChatEventType.error:
        _finalizeStreamingAssistant(current);
        current.add(
          SystemNoticeEntry(
            id: _nextId('err'),
            timestamp: DateTime.now().toUtc(),
            message: event.errorMessage ?? 'Bridge reported an error.',
            isError: true,
          ),
        );

      default:
        break;
    }

    state = state.copyWith(
      entriesBySession: {
        ...state.entriesBySession,
        sid: List<ChatEntry>.unmodifiable(current),
      },
    );
  }

  void _finalizeStreamingAssistant(List<ChatEntry> entries) {
    for (var i = entries.length - 1; i >= 0; i--) {
      final entry = entries[i];
      if (entry is AssistantMessageEntry && entry.isStreaming) {
        entries[i] = entry.copyWith(isStreaming: false);
      }
    }
  }

  void _mergePendingPermissions(
    List<ChatEntry> entries,
    List<PendingPermission> permissions,
  ) {
    for (final perm in permissions) {
      _upsertPermission(entries, perm);
    }
  }

  void _upsertPermission(List<ChatEntry> entries, PendingPermission perm) {
    final idx = entries.indexWhere(
      (e) => e is PermissionEntry && e.permission.requestId == perm.requestId,
    );
    if (idx >= 0) {
      final existing = entries[idx] as PermissionEntry;
      entries[idx] = existing.copyWith(permission: perm);
    } else {
      entries.add(
        PermissionEntry(
          id: 'perm-${perm.requestId}',
          timestamp: DateTime.now().toUtc(),
          permission: perm,
        ),
      );
    }
  }

  Future<void> sendPrompt({
    required String sessionId,
    required String text,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty || state.isSending) {
      return;
    }
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }

    recordLocalUserMessage(sessionId, trimmed);
    state = state.copyWith(
      isSending: true,
      clearError: true,
      isLocalNetworkError: false,
    );

    try {
      await client.sendPrompt(
        sessionId: sessionId,
        clientMsgId: _nextId('prompt'),
        text: trimmed,
      );
    } on LocalNetworkException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: true,
      );
    } on BridgeApiException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: false,
      );
    } catch (e) {
      state = state.copyWith(
        errorMessage: e.toString(),
        isLocalNetworkError: false,
      );
    } finally {
      state = state.copyWith(isSending: false);
    }
  }

  Future<void> cancel(String sessionId) async {
    if (state.isCancelling) {
      return;
    }
    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }

    state = state.copyWith(
      isCancelling: true,
      clearError: true,
      isLocalNetworkError: false,
    );
    try {
      await client.cancelSession(sessionId);
    } on LocalNetworkException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: true,
      );
    } on BridgeApiException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: false,
      );
    } finally {
      state = state.copyWith(isCancelling: false);
    }
  }

  Future<void> respondPermission({
    required String sessionId,
    required String requestId,
    required PermissionDecision decision,
  }) async {
    if (state.resolvingPermissions.contains(requestId)) {
      return;
    }

    final existingEntries = state.entriesFor(sessionId);
    final match = existingEntries
        .whereType<PermissionEntry>()
        .where((e) => e.permission.requestId == requestId)
        .firstOrNull;
    if (match != null && match.permission.status != PermissionStatus.pending) {
      return;
    }

    final client = ref.read(bridgeClientProvider);
    if (client == null) {
      return;
    }

    // Synchronous single-flight lock before any await.
    state = state.copyWith(
      resolvingPermissions: {...state.resolvingPermissions, requestId},
      clearError: true,
      isLocalNetworkError: false,
    );

    try {
      await client.respondPermission(
        sessionId: sessionId,
        requestId: requestId,
        decision: decision,
        clientRequestId: _nextId('perm-decision'),
      );

      final updatedEntries = List<ChatEntry>.from(state.entriesFor(sessionId));
      final idx = updatedEntries.indexWhere(
        (e) => e is PermissionEntry && e.permission.requestId == requestId,
      );
      if (idx >= 0) {
        final entry = updatedEntries[idx] as PermissionEntry;
        final old = entry.permission;
        updatedEntries[idx] = entry.copyWith(
          permission: PendingPermission(
            requestId: old.requestId,
            callId: old.callId,
            toolName: old.toolName,
            description: old.description,
            args: old.args,
            expiresAt: old.expiresAt,
            decision: decision,
            status: PermissionStatus.resolved,
          ),
          clearError: true,
        );
      }

      state = state.copyWith(
        entriesBySession: {
          ...state.entriesBySession,
          sessionId: List<ChatEntry>.unmodifiable(updatedEntries),
        },
      );
    } on LocalNetworkException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: true,
      );
    } on BridgeApiException catch (e) {
      state = state.copyWith(
        errorMessage: e.message,
        isLocalNetworkError: false,
      );
    } finally {
      final nextResolving = Set<String>.from(state.resolvingPermissions)
        ..remove(requestId);
      state = state.copyWith(resolvingPermissions: nextResolving);
    }
  }
}
