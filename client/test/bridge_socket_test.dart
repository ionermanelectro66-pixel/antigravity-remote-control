import 'dart:async';
import 'dart:convert';

import 'package:antigravity_remote_client/data/bridge_socket.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stream_channel/stream_channel.dart';

class _FakeServerPeer {
  _FakeServerPeer(this.uri, {this.autoAuth = false})
      : controller = StreamChannelController<dynamic>(sync: true);

  final Uri uri;
  final bool autoAuth;
  final StreamChannelController<dynamic> controller;
  final List<Map<String, dynamic>> receivedFrames = [];
  StreamSubscription<dynamic>? _sub;

  StreamChannel<dynamic> get clientChannel => controller.foreign;

  void listen() {
    _sub = controller.local.stream.listen((raw) {
      if (raw is String) {
        final frame = jsonDecode(raw) as Map<String, dynamic>;
        receivedFrames.add(frame);
        if (autoAuth && receivedFrames.length == 1 && frame['type'] == 'auth') {
          sendJson({'v': 1, 'type': 'auth_ok'});
        }
      }
    });
  }

  void sendJson(Map<String, dynamic> payload) {
    controller.local.sink.add(jsonEncode(payload));
  }

  Future<void> close() async {
    await _sub?.cancel();
    await controller.local.sink.close();
  }
}

void main() {
  const testConfig = PairingConfig(
    host: '192.168.1.50',
    port: 8787,
    token: 'super-secret-token',
  );

  test('connect() sends auth as very first frame and never puts token in URL query', () async {
    final peers = <_FakeServerPeer>[];

    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        final peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        peers.add(peer);
        return peer.clientChannel;
      },
    );

    await socket.connect();

    expect(peers, hasLength(1));
    final peer = peers.single;
    expect(peer.uri.toString(), 'ws://192.168.1.50:8787/v1/ws');
    expect(peer.uri.queryParameters, isEmpty);
    expect(peer.uri.toString(), isNot(contains(testConfig.token)));

    expect(peer.receivedFrames, isNotEmpty);
    expect(peer.receivedFrames.first, {
      'v': 1,
      'type': 'auth',
      'token': 'super-secret-token',
    });
    expect(socket.phase, ConnectionPhase.connected);

    await socket.dispose();
    await peer.close();
  });

  test('subscribe() sends session_id and last_seq, and lastSeq advances ONLY after yielding events', () async {
    late _FakeServerPeer peer;
    final observedSeqDuringYield = <int>[];
    final yieldedTypes = <ChatEventType>[];

    late BridgeSocket socket;
    socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri)..listen();
        return peer.clientChannel;
      },
      onEvent: (event) {
        if (event.sessionId == 'acp:1') {
          observedSeqDuringYield.add(socket.lastSeqFor('acp:1'));
        }
        yieldedTypes.add(event.eventType);
      },
    );

    final connectFuture = socket.connect();
    await Future<void>.delayed(Duration.zero);
    peer.sendJson({'v': 1, 'type': 'auth_ok'});
    await connectFuture;

    socket.subscribe('acp:1', lastSeq: 41);
    expect(peer.receivedFrames.last, {
      'v': 1,
      'type': 'subscribe',
      'session_id': 'acp:1',
      'last_seq': 41,
    });
    expect(socket.lastSeqFor('acp:1'), 41);

    peer.sendJson({
      'v': 1,
      'seq': 42,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'hello'},
    });
    peer.sendJson({
      'v': 1,
      'seq': 43,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'thought',
      'data': {'text': 'thinking'},
    });
    // Non-buffered sessions_sync has seq 0 and must not overwrite acp:1 lastSeq.
    peer.sendJson({
      'v': 1,
      'seq': 0,
      'type': 'sessions_sync',
      'data': {'revision': 2, 'items': <dynamic>[]},
    });
    await Future<void>.delayed(Duration.zero);

    expect(yieldedTypes, [
      ChatEventType.streamDelta,
      ChatEventType.thought,
      ChatEventType.sessionsSync,
    ]);
    // During delivery of seq 42, cursor was still 41; during seq 43, cursor was 42.
    expect(observedSeqDuringYield, [41, 42]);
    // After delivery completes, cursor is 43.
    expect(socket.lastSeqFor('acp:1'), 43);

    await socket.dispose();
    await peer.close();
  });

  test('does not advance lastSeq when event handler throws', () async {
    late _FakeServerPeer peer;
    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri)..listen();
        return peer.clientChannel;
      },
      onEvent: (event) {
        throw StateError('handler failed');
      },
    );

    final connectFuture = socket.connect();
    await Future<void>.delayed(Duration.zero);
    peer.sendJson({'v': 1, 'type': 'auth_ok'});
    await connectFuture;

    socket.subscribe('acp:1', lastSeq: 10);
    peer.sendJson({
      'v': 1,
      'seq': 11,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'boom'},
    });
    await Future<void>.delayed(Duration.zero);

    expect(socket.lastSeqFor('acp:1'), 10);

    await socket.dispose();
    await peer.close();
  });

  test('invokes onReplayReset on replay_reset control frame', () async {
    late _FakeServerPeer peer;
    String? resetSessionId;
    int? resetOldestSeq;
    List<PendingPermission>? resetPerms;

    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri)..listen();
        return peer.clientChannel;
      },
      onReplayReset: (sessionId, oldestSeq, pendingPermissions) {
        resetSessionId = sessionId;
        resetOldestSeq = oldestSeq;
        resetPerms = pendingPermissions;
      },
    );

    final connectFuture = socket.connect();
    await Future<void>.delayed(Duration.zero);
    peer.sendJson({'v': 1, 'type': 'auth_ok'});
    await connectFuture;

    socket.subscribe('acp:1', lastSeq: 5);
    peer.sendJson({
      'v': 1,
      'type': 'replay_reset',
      'session_id': 'acp:1',
      'oldest_seq': 51,
      'pending_permissions': [
        {
          'request_id': 'req-1',
          'call_id': 'call-1',
          'tool_name': 'run_command',
          'description': 'dir',
          'args': <String, dynamic>{},
          'status': 'pending',
        },
      ],
    });
    await Future<void>.delayed(Duration.zero);

    expect(resetSessionId, 'acp:1');
    expect(resetOldestSeq, 51);
    expect(resetPerms, hasLength(1));
    expect(resetPerms!.first.requestId, 'req-1');

    await socket.dispose();
    await peer.close();
  });

  test('reconnect() opens fresh channel, re-auths, and resubscribes with latest lastSeq', () async {
    final peers = <_FakeServerPeer>[];

    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        final peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        peers.add(peer);
        return peer.clientChannel;
      },
    );

    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 10);

    peers[0].sendJson({
      'v': 1,
      'seq': 11,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'chunk'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(socket.lastSeqFor('acp:1'), 11);

    await socket.reconnect();

    expect(peers, hasLength(2));
    expect(peers[1].receivedFrames, [
      {'v': 1, 'type': 'auth', 'token': 'super-secret-token'},
      {'v': 1, 'type': 'subscribe', 'session_id': 'acp:1', 'last_seq': 11},
    ]);
    expect(socket.phase, ConnectionPhase.connected);

    await socket.dispose();
    for (final p in peers) {
      await p.close();
    }
  });

  test('sendInput, sendPermissionDecision, and sendCancel emit protocol v1 client commands', () async {
    late _FakeServerPeer peer;
    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        return peer.clientChannel;
      },
    );

    await socket.connect();
    socket.sendInput(sessionId: 'acp:1', text: 'Run tests', clientMsgId: 'msg-1');
    socket.sendPermissionDecision(
      sessionId: 'acp:1',
      requestId: 'req-1',
      decision: PermissionDecision.approve,
      clientMsgId: 'msg-2',
    );
    socket.sendCancel(sessionId: 'acp:1', clientMsgId: 'msg-3');

    expect(peer.receivedFrames.skip(1).toList(), [
      {
        'v': 1,
        'type': 'input',
        'client_msg_id': 'msg-1',
        'session_id': 'acp:1',
        'data': {'text': 'Run tests'},
      },
      {
        'v': 1,
        'type': 'permission_response',
        'client_msg_id': 'msg-2',
        'session_id': 'acp:1',
        'data': {'request_id': 'req-1', 'decision': 'approve'},
      },
      {
        'v': 1,
        'type': 'cancel',
        'client_msg_id': 'msg-3',
        'session_id': 'acp:1',
        'data': <String, dynamic>{},
      },
    ]);

    await socket.dispose();
    await peer.close();
  });

  test('continues processing valid frames after malformed JSON and failing onReplayReset', () async {
    late _FakeServerPeer peer;
    final received = <ChatEventType>[];

    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        return peer.clientChannel;
      },
      onReplayReset: (sessionId, oldestSeq, perms) {
        throw StateError('transient reload error');
      },
      onEvent: (event) {
        received.add(event.eventType);
      },
    );

    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 1);

    // 1. Malformed JSON should not poison _processingChain.
    peer.controller.local.sink.add('not-json{{{');
    // 2. Failing onReplayReset should not poison _processingChain.
    peer.sendJson({
      'v': 1,
      'type': 'replay_reset',
      'session_id': 'acp:1',
      'oldest_seq': 10,
      'pending_permissions': <dynamic>[],
    });
    // 3. Subsequent valid event must still be processed and advance lastSeq.
    peer.sendJson({
      'v': 1,
      'seq': 11,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'recovered'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(received, [ChatEventType.streamDelta]);
    expect(socket.lastSeqFor('acp:1'), 11);

    await socket.dispose();
    await peer.close();
  });
}
