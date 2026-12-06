import 'dart:async';
import 'dart:convert';

import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core/config.dart';
import '../domain/models.dart';

/// Factory signature for creating a WebSocket-compatible [StreamChannel].
typedef WsChannelFactory = StreamChannel<dynamic> Function(
  Uri uri,
  Duration pingInterval,
);

/// Callback invoked synchronously or asynchronously for each incoming [WsEnvelope].
typedef WsEventHandler = FutureOr<void> Function(WsEnvelope envelope);

/// Callback invoked when the bridge reports `replay_reset` due to ring-buffer eviction.
typedef ReplayResetHandler = FutureOr<void> Function(
  String sessionId,
  int oldestSeq,
  List<PendingPermission> pendingPermissions,
);

/// Protocol v1 WebSocket client for `/v1/ws`.
///
/// Enforces first-frame JSON authentication, 15s keep-alive pings, monotonic
/// `last_seq` cursor tracking (updated only after event processing succeeds),
/// `replay_reset` handling, and clean reconnect/resubscribe.
class BridgeSocket {
  BridgeSocket({
    required this.config,
    WsChannelFactory? channelFactory,
    this.pingInterval = AppConfig.wsPingInterval,
    this.authTimeout = AppConfig.wsAuthTimeout,
    this.onEvent,
    this.onReplayReset,
    this.onPhaseChanged,
    this.onEpochChanged,
  })  : _channelFactory = channelFactory ?? _defaultChannelFactory,
        _lastEpoch = _normalizeEpoch(config.lastEpoch);

  final PairingConfig config;
  final WsChannelFactory _channelFactory;
  final Duration pingInterval;
  final Duration authTimeout;
  final WsEventHandler? onEvent;
  final ReplayResetHandler? onReplayReset;
  final void Function(ConnectionPhase phase)? onPhaseChanged;
  final void Function(String epoch)? onEpochChanged;

  static String? _normalizeEpoch(String? epoch) {
    final trimmed = epoch?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  static StreamChannel<dynamic> _defaultChannelFactory(
    Uri uri,
    Duration pingInterval,
  ) {
    return IOWebSocketChannel.connect(uri, pingInterval: pingInterval);
  }

  final StreamController<ConnectionPhase> _phaseController =
      StreamController<ConnectionPhase>.broadcast();
  final StreamController<WsEnvelope> _eventsController =
      StreamController<WsEnvelope>.broadcast(sync: true);
  final StreamController<String> _epochController =
      StreamController<String>.broadcast(sync: true);

  final Map<String, int> _lastSeqBySession = <String, int>{};

  StreamChannel<dynamic>? _channel;
  StreamSubscription<dynamic>? _subscription;
  Completer<void>? _authCompleter;
  ConnectionPhase _phase = ConnectionPhase.disconnected;
  String? _lastEpoch;
  String? _activeSessionId;
  bool _hasSubscription = false;
  bool _disposed = false;
  int _msgCounter = 0;
  int _connectAttempt = 0;
  Future<void> _processingChain = Future<void>.value();

  /// Current connection lifecycle phase.
  ConnectionPhase get phase => _phase;

  /// Latest server boot `epoch` observed via `config.lastEpoch` or `auth_ok`.
  String? get currentEpoch => _lastEpoch;

  /// Whether a session (or global sync) subscription has been established.
  bool get hasSubscription => _hasSubscription;

  /// Stream of connection phase transitions.
  Stream<ConnectionPhase> get phases => _phaseController.stream;

  /// Broadcast stream of decoded [WsEnvelope] messages (excluding `auth_ok`).
  Stream<WsEnvelope> get events => _eventsController.stream;

  /// Broadcast stream emitted when `auth_ok` reports a changed server `epoch`.
  Stream<String> get epochChanges => _epochController.stream;

  /// Returns the latest acknowledged `seq` for [sessionId], or `0` if none.
  int lastSeqFor(String sessionId) => _lastSeqBySession[sessionId] ?? 0;

  /// Clears all tracked per-session `last_seq` cursors (used on server epoch change).
  void resetAllSeq() {
    _lastSeqBySession.clear();
  }

  void _setPhase(ConnectionPhase next) {
    if (_phase == next || _disposed) {
      return;
    }
    _phase = next;
    onPhaseChanged?.call(next);
    if (!_phaseController.isClosed) {
      _phaseController.add(next);
    }
  }

  String _nextClientMsgId() {
    _msgCounter += 1;
    return 'msg-${DateTime.now().microsecondsSinceEpoch}-$_msgCounter';
  }

  /// Opens the WebSocket, sends first-frame `auth`, and awaits `auth_ok`.
  Future<void> connect() async {
    if (_disposed) {
      throw StateError('BridgeSocket has been disposed');
    }

    final attempt = ++_connectAttempt;
    await _teardownChannel();
    if (_disposed || attempt != _connectAttempt) {
      throw StateError('WebSocket connection superseded or closed');
    }

    _setPhase(ConnectionPhase.connecting);

    StreamChannel<dynamic>? channel;
    try {
      channel = _channelFactory(config.wsUri, pingInterval);
      if (_disposed || attempt != _connectAttempt) {
        await channel.sink.close();
        throw StateError('WebSocket connection superseded or closed');
      }
      _channel = channel;

      final authCompleter = Completer<void>();
      _authCompleter = authCompleter;

      if (channel is WebSocketChannel) {
        await channel.ready.timeout(authTimeout);
      }
      if (!identical(_channel, channel) ||
          _disposed ||
          attempt != _connectAttempt) {
        throw StateError('WebSocket connection superseded or closed');
      }

      _subscription = channel.stream.listen(
        (raw) {
          if (!identical(_channel, channel)) {
            return;
          }
          _processingChain = _processingChain
              .then((_) => _handleRawFrame(raw))
              .catchError((Object _, StackTrace _) {
                // Keep the sequential processing chain alive after malformed
                // frames or callback failures.
              });
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!authCompleter.isCompleted) {
            authCompleter.completeError(error, stackTrace);
          }
          if (identical(_channel, channel)) {
            _setPhase(ConnectionPhase.error);
          }
        },
        onDone: () {
          if (!authCompleter.isCompleted) {
            authCompleter.completeError(
              StateError('WebSocket closed before auth_ok'),
            );
          }
          if (identical(_channel, channel) &&
              (_phase == ConnectionPhase.connected ||
                  _phase == ConnectionPhase.authenticating)) {
            _setPhase(ConnectionPhase.disconnected);
          }
        },
      );

      _setPhase(ConnectionPhase.authenticating);
      _sendRaw({
        'v': AppConfig.protocolVersion,
        'type': 'auth',
        'token': config.token,
      });

      await authCompleter.future.timeout(authTimeout);
      if (!identical(_channel, channel) ||
          _disposed ||
          attempt != _connectAttempt) {
        throw StateError('WebSocket connection superseded or closed');
      }
      _setPhase(ConnectionPhase.connected);
    } catch (e) {
      if (attempt == _connectAttempt && identical(_channel, channel)) {
        _setPhase(ConnectionPhase.error);
        await _teardownChannel();
      }
      rethrow;
    }
  }

  /// Subscribes to [sessionId] (or `null` for global `sessions_sync` only).
  void subscribe(String? sessionId, {int? lastSeq}) {
    _activeSessionId = sessionId;
    _hasSubscription = true;

    final int effectiveSeq;
    if (sessionId == null) {
      effectiveSeq = lastSeq ?? 0;
    } else if (lastSeq != null) {
      _lastSeqBySession[sessionId] = lastSeq;
      effectiveSeq = lastSeq;
    } else {
      effectiveSeq = _lastSeqBySession[sessionId] ?? 0;
    }

    _sendRaw({
      'v': AppConfig.protocolVersion,
      'type': 'subscribe',
      'session_id': sessionId,
      'last_seq': effectiveSeq,
    });
  }

  /// Forces a fresh connection (e.g. on `AppLifecycleState.resumed`), re-auths,
  /// and automatically resubscribes using the latest processed `last_seq`.
  Future<void> reconnect() async {
    if (_disposed) {
      return;
    }
    _setPhase(ConnectionPhase.reconnecting);
    await connect();
    if (_hasSubscription) {
      subscribe(_activeSessionId);
    }
  }

  /// Sends a `prompt`/input command over the active WebSocket.
  void sendInput({
    required String sessionId,
    required String text,
    String? clientMsgId,
  }) {
    _sendRaw({
      'v': AppConfig.protocolVersion,
      'type': 'input',
      'client_msg_id': clientMsgId ?? _nextClientMsgId(),
      'session_id': sessionId,
      'data': {'text': text},
    });
  }

  /// Sends a permission `approve` or `deny` decision over the active WebSocket.
  void sendPermissionDecision({
    required String sessionId,
    required String requestId,
    required PermissionDecision decision,
    String? clientMsgId,
  }) {
    _sendRaw({
      'v': AppConfig.protocolVersion,
      'type': 'permission_response',
      'client_msg_id': clientMsgId ?? _nextClientMsgId(),
      'session_id': sessionId,
      'data': {
        'request_id': requestId,
        'decision': decision.wireName,
      },
    });
  }

  /// Sends a `cancel` command for [sessionId] over the active WebSocket.
  void sendCancel({
    required String sessionId,
    String? clientMsgId,
  }) {
    _sendRaw({
      'v': AppConfig.protocolVersion,
      'type': 'cancel',
      'client_msg_id': clientMsgId ?? _nextClientMsgId(),
      'session_id': sessionId,
      'data': const <String, dynamic>{},
    });
  }

  Future<void> _handleRawFrame(dynamic raw) async {
    if (raw is! String) {
      return;
    }

    final Map<String, dynamic> rawMap;
    final WsEnvelope envelope;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return;
      }
      rawMap = decoded.map((k, v) => MapEntry(k.toString(), v));
      envelope = WsEnvelope.fromJson(rawMap);
    } catch (_) {
      // Ignore malformed JSON/envelope frames without poisoning the stream.
      return;
    }

    if (envelope.eventType == ChatEventType.authOk) {
      final rawEpoch = rawMap['epoch'];
      final incomingEpoch = rawEpoch is String ? rawEpoch.trim() : '';
      if (incomingEpoch.isNotEmpty) {
        final previousEpoch = _lastEpoch;
        _lastEpoch = incomingEpoch;
        if (previousEpoch != null && previousEpoch != incomingEpoch) {
          resetAllSeq();
          try {
            onEpochChanged?.call(incomingEpoch);
          } catch (_) {
            // Keep auth completion alive even if epoch callback fails.
          }
          try {
            if (!_epochController.isClosed) {
              _epochController.add(incomingEpoch);
            }
          } catch (_) {
            // Keep auth completion alive if stream listener throws.
          }
        }
      }
      final completer = _authCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.complete();
      }
      return;
    }

    if (envelope.type == 'ping') {
      if (!_disposed && _channel != null) {
        try {
          _sendRaw({
            'v': AppConfig.protocolVersion,
            'type': 'pong',
          });
        } catch (_) {
          // Ignore sink write errors if the socket is closing.
        }
      }
      return;
    }

    if (envelope.eventType == ChatEventType.replayReset) {
      final sid = envelope.sessionId;
      if (sid != null) {
        _lastSeqBySession[sid] = 0;
        if (onReplayReset != null) {
          try {
            await onReplayReset!(
              sid,
              envelope.oldestSeq ?? 0,
              envelope.pendingPermissions,
            );
          } catch (_) {
            // Do not poison subsequent frames if replay reload fails.
            return;
          }
        }
      }
    }

    try {
      if (onEvent != null) {
        await onEvent!(envelope);
      }
      if (!_eventsController.isClosed) {
        _eventsController.add(envelope);
      }
    } catch (_) {
      // Do not advance last_seq if event processing failed.
      return;
    }

    final sid = envelope.sessionId;
    if (sid != null && envelope.seq > 0) {
      final current = _lastSeqBySession[sid] ?? 0;
      if (envelope.seq > current) {
        _lastSeqBySession[sid] = envelope.seq;
      }
    }
  }

  void _sendRaw(Map<String, dynamic> payload) {
    final channel = _channel;
    if (channel == null) {
      throw StateError('WebSocket is not connected');
    }
    channel.sink.add(jsonEncode(payload));
  }

  Future<void> _teardownChannel() async {
    final authCompleter = _authCompleter;
    _authCompleter = null;
    if (authCompleter != null && !authCompleter.isCompleted) {
      authCompleter.completeError(
        StateError('WebSocket connection superseded or closed'),
      );
    }
    _processingChain = Future<void>.value();
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      await sub.cancel();
    }
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      await channel.sink.close();
    }
  }

  /// Disconnects from the bridge without disposing controllers.
  Future<void> disconnect() async {
    _connectAttempt += 1;
    await _teardownChannel();
    _setPhase(ConnectionPhase.disconnected);
  }

  /// Permanently closes the socket and its internal streams.
  Future<void> dispose() async {
    _disposed = true;
    _connectAttempt += 1;
    await _teardownChannel();
    await _phaseController.close();
    await _eventsController.close();
    await _epochController.close();
  }
}
