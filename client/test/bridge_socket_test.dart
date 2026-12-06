import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:antigravity_remote_client/data/bridge_client.dart';
import 'package:antigravity_remote_client/data/bridge_socket.dart';
import 'package:antigravity_remote_client/data/pairing_store.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:antigravity_remote_client/state/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:stream_channel/stream_channel.dart';

class _FakeServerPeer {
  _FakeServerPeer(this.uri, {this.autoAuth = false, this.authEpoch})
      : controller = StreamChannelController<dynamic>(sync: true);

  final Uri uri;
  final bool autoAuth;
  final String? authEpoch;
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
          sendJson({
            'v': 1,
            'type': 'auth_ok',
            if (authEpoch != null) 'epoch': authEpoch,
          });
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

class _MemoryPairingStore extends PairingStore {
  _MemoryPairingStore([this._stored]);

  PairingConfig? _stored;
  int saveCount = 0;

  @override
  Future<PairingConfig?> load() async => _stored;

  @override
  Future<void> save(PairingConfig config) async {
    _stored = config;
    saveCount += 1;
  }

  @override
  Future<void> clear() async {
    _stored = null;
  }
}

class _StubBridgeRestClient extends BridgeRestClient {
  _StubBridgeRestClient({required super.config})
      : super(httpClient: MockClient((_) async => http.Response('{}', 200)));

  int listSessionsCallCount = 0;

  @override
  Future<({List<SessionItem> items, int revision})> listSessions() async {
    listSessionsCallCount += 1;
    return (
      items: [
        SessionItem(
          sessionId: 'acp:1',
          source: SessionSource.acp,
          nativeId: '1',
          state: SessionState.ready,
          title: 'Session 1',
          updatedAt: DateTime.utc(2026, 12, 6),
        ),
      ],
      revision: listSessionsCallCount,
    );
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

  test('resetAllSeq() clears tracked seq cursors across all sessions', () async {
    late _FakeServerPeer peer;
    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        return peer.clientChannel;
      },
    );

    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 12);
    socket.subscribe('desktop:2', lastSeq: 34);
    expect(socket.lastSeqFor('acp:1'), 12);
    expect(socket.lastSeqFor('desktop:2'), 34);

    socket.resetAllSeq();
    expect(socket.lastSeqFor('acp:1'), 0);
    expect(socket.lastSeqFor('desktop:2'), 0);

    await socket.dispose();
    await peer.close();
  });

  test('auth_ok epoch change fires onEpochChanged and resets lastSeq to 0 before subscribe', () async {
    final peers = <_FakeServerPeer>[];
    final peerEpochs = ['ep-1', 'ep-1', 'ep-2'];
    final observedEpochs = <String>[];
    final seqObservedDuringCallback = <int>[];

    late BridgeSocket socket;
    socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        final epoch = peerEpochs[peers.length];
        final peer = _FakeServerPeer(uri, autoAuth: true, authEpoch: epoch)
          ..listen();
        peers.add(peer);
        return peer.clientChannel;
      },
      onEpochChanged: (epoch) {
        observedEpochs.add(epoch);
        seqObservedDuringCallback.add(socket.lastSeqFor('acp:1'));
      },
    );

    // 1. Initial connect observes ep-1 (no prior epoch -> does not fire onEpochChanged).
    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 10);
    peers[0].sendJson({
      'v': 1,
      'seq': 11,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'hello'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(socket.lastSeqFor('acp:1'), 11);
    expect(observedEpochs, isEmpty);

    // 2. Reconnect with same epoch ep-1 keeps cursor at 11.
    await socket.reconnect();
    expect(observedEpochs, isEmpty);
    expect(peers[1].receivedFrames.last, {
      'v': 1,
      'type': 'subscribe',
      'session_id': 'acp:1',
      'last_seq': 11,
    });

    // 3. Reconnect with new epoch ep-2 resets seq to 0 BEFORE callback and subscribe.
    await socket.reconnect();
    expect(observedEpochs, ['ep-2']);
    expect(seqObservedDuringCallback, [0]);
    expect(socket.lastSeqFor('acp:1'), 0);
    expect(peers[2].receivedFrames.last, {
      'v': 1,
      'type': 'subscribe',
      'session_id': 'acp:1',
      'last_seq': 0,
    });

    await socket.dispose();
    for (final p in peers) {
      await p.close();
    }
  });

  test('auth_ok with epoch differing from config.lastEpoch fires onEpochChanged before connect completes', () async {
    _FakeServerPeer? peer;
    final observedEpochs = <String>[];

    final socket = BridgeSocket(
      config: testConfig.copyWith(lastEpoch: 'ep-old'),
      channelFactory: (uri, pingInterval) {
        final created = _FakeServerPeer(uri, autoAuth: true, authEpoch: 'ep-new')
          ..listen();
        peer = created;
        return created.clientChannel;
      },
      onEpochChanged: observedEpochs.add,
    );

    await socket.connect();
    expect(observedEpochs, ['ep-new']);

    await socket.dispose();
    await peer?.close();
  });

  test('legacy auth_ok without epoch does not reset lastSeq or fire onEpochChanged', () async {
    final peers = <_FakeServerPeer>[];
    final observedEpochs = <String>[];

    final socket = BridgeSocket(
      config: testConfig.copyWith(lastEpoch: 'ep-1'),
      channelFactory: (uri, pingInterval) {
        final peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        peers.add(peer);
        return peer.clientChannel;
      },
      onEpochChanged: observedEpochs.add,
    );

    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 7);
    await socket.reconnect();

    expect(observedEpochs, isEmpty);
    expect(socket.lastSeqFor('acp:1'), 7);
    expect(peers[1].receivedFrames.last, {
      'v': 1,
      'type': 'subscribe',
      'session_id': 'acp:1',
      'last_seq': 7,
    });

    await socket.dispose();
    for (final p in peers) {
      await p.close();
    }
  });

  test('server ping envelope does not emit chat event, does not corrupt last_seq, and replies pong', () async {
    late _FakeServerPeer peer;
    final yielded = <WsEnvelope>[];
    final streamed = <WsEnvelope>[];

    final socket = BridgeSocket(
      config: testConfig,
      channelFactory: (uri, pingInterval) {
        peer = _FakeServerPeer(uri, autoAuth: true)..listen();
        return peer.clientChannel;
      },
      onEvent: yielded.add,
    );
    final sub = socket.events.listen(streamed.add);
    addTearDown(sub.cancel);

    await socket.connect();
    socket.subscribe('acp:1', lastSeq: 5);

    peer.sendJson({'v': 1, 'type': 'ping'});
    peer.sendJson({
      'v': 1,
      'seq': 999,
      'session_id': 'acp:1',
      'type': 'ping',
    });
    await Future<void>.delayed(Duration.zero);

    expect(yielded, isEmpty);
    expect(streamed, isEmpty);
    expect(socket.lastSeqFor('acp:1'), 5);
    expect(
      peer.receivedFrames.where((f) => f['type'] == 'pong').toList(),
      [
        {'v': 1, 'type': 'pong'},
        {'v': 1, 'type': 'pong'},
      ],
    );

    // Subsequent valid session event still advances lastSeq cleanly from 5 -> 6.
    peer.sendJson({
      'v': 1,
      'seq': 6,
      'session_id': 'acp:1',
      'source': 'acp',
      'type': 'stream_delta',
      'data': {'text': 'alive'},
    });
    await Future<void>.delayed(Duration.zero);

    expect(yielded, hasLength(1));
    expect(yielded.single.eventType, ChatEventType.streamDelta);
    expect(socket.lastSeqFor('acp:1'), 6);

    await socket.dispose();
    await peer.close();
  });

  group('PairingConfigNotifier.pairFromUri', () {
    test('handles v1 direct save and v2 code exchange', () async {
      final store = _MemoryPairingStore();
      final container = ProviderContainer(
        overrides: [
          pairingStoreProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);

      await container.read(pairingConfigProvider.future);

      final v1Saved = await container
          .read(pairingConfigProvider.notifier)
          .pairFromUri(
            'antigravity-rc://pair?host=192.168.1.42&port=8787&tls=1&token=v1-tok',
          );
      expect(v1Saved.host, '192.168.1.42');
      expect(v1Saved.port, 8787);
      expect(v1Saved.useTls, isTrue);
      expect(v1Saved.token, 'v1-tok');
      expect(store._stored, v1Saved);
      expect(container.read(pairingConfigProvider).value, v1Saved);

      late Map<String, dynamic> exchangeBody;
      final mockHttp = MockClient((request) async {
        expect(request.url.scheme, 'https');
        expect(request.url.host, 'pc.ts.net');
        expect(request.url.port, 443);
        expect(request.url.path, '/v1/pair');
        exchangeBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'device_id': 'dev-99',
            'token': 'dev-bearer-99',
          }),
          200,
        );
      });

      final v2Saved = await container
          .read(pairingConfigProvider.notifier)
          .pairFromUri(
            'antigravity-rc://pair?v=2&host=pc.ts.net&tls=1&code=one-time',
            deviceName: 'iPad Pro M4',
            httpClient: mockHttp,
          );
      expect(exchangeBody, {
        'code': 'one-time',
        'device_name': 'iPad Pro M4',
        'platform': 'ipados',
      });
      expect(v2Saved.deviceId, 'dev-99');
      expect(v2Saved.token, 'dev-bearer-99');
      expect(v2Saved.useTls, isTrue);
      expect(store._stored, v2Saved);
      expect(container.read(pairingConfigProvider).value, v2Saved);
    });
  });

  group('ConnectionNotifier backoff & epoch resync', () {
    test('computeBackoffDelay grows exponentially with bounded jitter between 500ms and 30s', () {
      for (var seed = 0; seed < 8; seed++) {
        final rng = math.Random(seed);
        for (var attempt = 0; attempt <= 10; attempt++) {
          final delay = ConnectionNotifier.computeBackoffDelay(
            attempt,
            random: rng,
          );
          expect(
            delay,
            greaterThanOrEqualTo(const Duration(milliseconds: 500)),
            reason: 'attempt=$attempt seed=$seed',
          );
          expect(
            delay,
            lessThanOrEqualTo(const Duration(seconds: 30)),
            reason: 'attempt=$attempt seed=$seed',
          );
        }
      }

      final attempt0 = ConnectionNotifier.computeBackoffDelay(
        0,
        random: math.Random(1),
      );
      final attempt4 = ConnectionNotifier.computeBackoffDelay(
        4,
        random: math.Random(1),
      );
      final attempt8 = ConnectionNotifier.computeBackoffDelay(
        8,
        random: math.Random(1),
      );
      expect(attempt0.inMilliseconds, inInclusiveRange(500, 600));
      expect(attempt4.inMilliseconds, inInclusiveRange(6400, 9600));
      expect(attempt8.inMilliseconds, inInclusiveRange(24000, 30000));
    });

    test(
      'schedules bounded exponential backoff retries, resets after connect, and cancels timers on disconnect and dispose',
      () async {
        final capturedTimers = <_ControlledTimer>[];

        await runZoned(
          () async {
            var channelAttempts = 0;
            var shouldFail = true;
            final peers = <_FakeServerPeer>[];

            final socket = BridgeSocket(
              config: testConfig,
              channelFactory: (uri, pingInterval) {
                channelAttempts += 1;
                if (shouldFail) {
                  throw const SocketException('Bridge offline');
                }
                final peer = _FakeServerPeer(
                  uri,
                  autoAuth: true,
                  authEpoch: 'ep-1',
                )..listen();
                peers.add(peer);
                return peer.clientChannel;
              },
            );
            final store = _MemoryPairingStore(testConfig);

            final container = ProviderContainer(
              overrides: [
                pairingStoreProvider.overrideWithValue(store),
                pairingConfigProvider.overrideWith(
                  () => _FixedTestPairingNotifier(testConfig),
                ),
                bridgeClientProvider.overrideWithValue(null),
                bridgeSocketProvider.overrideWithValue(socket),
              ],
            );
            var containerDisposed = false;
            addTearDown(() async {
              if (!containerDisposed) {
                container.dispose();
              }
              await socket.dispose();
              for (final p in peers) {
                await p.close();
              }
            });

            container.read(connectionProvider);
            await Future<void>.delayed(Duration.zero);

            expect(channelAttempts, 1);
            expect(container.read(connectionProvider).phase, ConnectionPhase.error);
            expect(capturedTimers.where((t) => t.isActive), hasLength(1));
            final timer0 = capturedTimers.lastWhere((t) => t.isActive);
            expect(timer0.duration.inMilliseconds, inInclusiveRange(500, 600));

            // Fire retry #1 -> fails, schedules attempt 1 (800..1200ms).
            timer0.fire();
            await Future<void>.delayed(Duration.zero);
            expect(channelAttempts, 2);
            final timer1 = capturedTimers.lastWhere((t) => t.isActive);
            expect(timer1.duration.inMilliseconds, inInclusiveRange(800, 1200));

            // Fire retry #2 -> fails, schedules attempt 2 (1600..2400ms).
            timer1.fire();
            await Future<void>.delayed(Duration.zero);
            expect(channelAttempts, 3);
            final timer2 = capturedTimers.lastWhere((t) => t.isActive);
            expect(timer2.duration.inMilliseconds, inInclusiveRange(1600, 2400));

            // Fire retry #3 -> succeeds; retry attempt resets to 0.
            shouldFail = false;
            timer2.fire();
            await Future<void>.delayed(Duration.zero);
            expect(channelAttempts, 4);
            expect(
              container.read(connectionProvider).phase,
              ConnectionPhase.connected,
            );
            expect(capturedTimers.where((t) => t.isActive), isEmpty);

            // Unexpected server close triggers backoff starting back at attempt 0 (500..600ms).
            await peers[0].close();
            await Future<void>.delayed(Duration.zero);
            expect(capturedTimers.where((t) => t.isActive), hasLength(1));
            final dropTimer = capturedTimers.lastWhere((t) => t.isActive);
            expect(dropTimer.duration.inMilliseconds, inInclusiveRange(500, 600));

            // Manual disconnect() cancels pending retry timer cleanly.
            await container.read(connectionProvider.notifier).disconnect();
            expect(dropTimer.isActive, isFalse);
            expect(capturedTimers.where((t) => t.isActive), isEmpty);

            // Trigger another failed reconnect, then dispose container -> cancels pending timer.
            shouldFail = true;
            await container.read(connectionProvider.notifier).reconnect();
            await Future<void>.delayed(Duration.zero);
            expect(channelAttempts, 5);
            final pendingBeforeDispose =
                capturedTimers.lastWhere((t) => t.isActive);
            expect(pendingBeforeDispose.isActive, isTrue);

            container.dispose();
            containerDisposed = true;
            expect(pendingBeforeDispose.isActive, isFalse);
            expect(capturedTimers.where((t) => t.isActive), isEmpty);
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration == Duration.zero) {
                return parent.createTimer(zone, duration, callback);
              }
              final timer = _ControlledTimer(duration, callback);
              capturedTimers.add(timer);
              return timer;
            },
          ),
        );
      },
    );

    test(
      'persists lastEpoch and reloads sessions on epoch change without rebuilding bridgeSocketProvider',
      () async {
        final peers = <_FakeServerPeer>[];
        final peerEpochs = ['ep-1', 'ep-2'];
        const initialConfig = PairingConfig(
          host: '192.168.1.50',
          port: 8787,
          token: 'super-secret-token',
          lastEpoch: 'ep-1',
        );

        final store = _MemoryPairingStore(initialConfig);
        final restClient = _StubBridgeRestClient(config: initialConfig);

        final socket = BridgeSocket(
          config: initialConfig,
          channelFactory: (uri, pingInterval) {
            final epoch = peerEpochs[peers.length];
            final peer = _FakeServerPeer(uri, autoAuth: true, authEpoch: epoch)
              ..listen();
            peers.add(peer);
            return peer.clientChannel;
          },
        );

        final container = ProviderContainer(
          overrides: [
            pairingStoreProvider.overrideWithValue(store),
            pairingConfigProvider.overrideWith(
              () => _FixedTestPairingNotifier(initialConfig),
            ),
            bridgeClientProvider.overrideWithValue(restClient),
            bridgeSocketProvider.overrideWithValue(socket),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await socket.dispose();
          for (final p in peers) {
            await p.close();
          }
        });

        final initialSocketRef = container.read(bridgeSocketProvider);
        container.read(sessionsProvider);
        container.read(connectionProvider);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(
          container.read(connectionProvider).phase,
          ConnectionPhase.connected,
        );
        expect(restClient.listSessionsCallCount, 1);

        // Advance session seq on ep-1.
        peers[0].sendJson({
          'v': 1,
          'seq': 15,
          'session_id': 'acp:1',
          'source': 'acp',
          'type': 'stream_delta',
          'data': {'text': 'hi'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(socket.lastSeqFor('acp:1'), 15);

        // Reconnect hits restarted bridge with ep-2.
        await container.read(connectionProvider.notifier).reconnect();
        await Future<void>.delayed(Duration.zero);

        expect(
          identical(container.read(bridgeSocketProvider), initialSocketRef),
          isTrue,
        );
        expect(socket.lastSeqFor('acp:1'), 0);
        expect(peers[1].receivedFrames, [
          {'v': 1, 'type': 'auth', 'token': 'super-secret-token'},
          {'v': 1, 'type': 'subscribe', 'session_id': 'acp:1', 'last_seq': 0},
        ]);
        expect(store._stored?.lastEpoch, 'ep-2');
        expect(restClient.listSessionsCallCount, 2);
      },
    );

    test(
      'superseded connect() waiting on auth_ok does not tear down replacement socket after authTimeout',
      () async {
        final peers = <_FakeServerPeer>[];
        final socket = BridgeSocket(
          config: testConfig,
          authTimeout: const Duration(milliseconds: 50),
          channelFactory: (uri, pingInterval) {
            // Channel #1 stalls on auth_ok; channel #2 authenticates immediately.
            final autoAuth = peers.isNotEmpty;
            final peer = _FakeServerPeer(
              uri,
              autoAuth: autoAuth,
              authEpoch: autoAuth ? 'ep-2' : null,
            )..listen();
            peers.add(peer);
            return peer.clientChannel;
          },
        );
        addTearDown(() async {
          await socket.dispose();
          for (final p in peers) {
            await p.close();
          }
        });

        // Start connect() #1, which stalls waiting for auth_ok on channel #1.
        final connect1 = socket.connect();
        await Future<void>.delayed(Duration.zero);
        expect(peers, hasLength(1));

        // Preempt with reconnect() (connect() #2 on channel #2), which succeeds.
        final expectSupersededError = expectLater(
          connect1,
          throwsA(isA<StateError>()),
        );
        await socket.reconnect();
        await expectSupersededError;

        expect(peers, hasLength(2));
        expect(socket.phase, ConnectionPhase.connected);

        // Wait longer than authTimeout (50ms) to prove channel #1 does not
        // time out and tear down or mark channel #2 as error.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(socket.phase, ConnectionPhase.connected);

        // Verify channel #2 is still open and processing events.
        socket.subscribe('acp:1', lastSeq: 0);
        peers[1].sendJson({
          'v': 1,
          'seq': 1,
          'session_id': 'acp:1',
          'source': 'acp',
          'type': 'stream_delta',
          'data': {'text': 'still-alive'},
        });
        await Future<void>.delayed(Duration.zero);
        expect(socket.lastSeqFor('acp:1'), 1);
      },
    );

    test(
      'initial build microtask does not override an immediate disconnect()',
      () async {
        var channelAttempts = 0;
        final socket = BridgeSocket(
          config: testConfig,
          channelFactory: (uri, pingInterval) {
            channelAttempts += 1;
            final peer = _FakeServerPeer(uri, autoAuth: true)..listen();
            return peer.clientChannel;
          },
        );
        final store = _MemoryPairingStore(testConfig);

        final container = ProviderContainer(
          overrides: [
            pairingStoreProvider.overrideWithValue(store),
            pairingConfigProvider.overrideWith(
              () => _FixedTestPairingNotifier(testConfig),
            ),
            bridgeClientProvider.overrideWithValue(null),
            bridgeSocketProvider.overrideWithValue(socket),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await socket.dispose();
        });

        container.read(connectionProvider);
        await container.read(connectionProvider.notifier).disconnect();
        await Future<void>.delayed(Duration.zero);

        expect(channelAttempts, 0);
        expect(
          container.read(connectionProvider).phase,
          ConnectionPhase.disconnected,
        );
      },
    );

    test(
      'epoch persistence does not overwrite unpair() clear() when load() resolves after unpair',
      () async {
        const initialConfig = PairingConfig(
          host: '192.168.1.50',
          port: 8787,
          token: 'super-secret-token',
          lastEpoch: 'ep-1',
        );
        final store = _DelayedLoadPairingStore(initialConfig);
        final peers = <_FakeServerPeer>[];

        final socket = BridgeSocket(
          config: initialConfig,
          channelFactory: (uri, pingInterval) {
            final peer = _FakeServerPeer(
              uri,
              autoAuth: true,
              authEpoch: 'ep-2',
            )..listen();
            peers.add(peer);
            return peer.clientChannel;
          },
        );

        final container = ProviderContainer(
          overrides: [
            pairingStoreProvider.overrideWithValue(store),
            bridgeClientProvider.overrideWithValue(null),
            bridgeSocketProvider.overrideWith((ref) {
              final config = ref.watch(pairingConfigProvider).value;
              if (config == null) {
                return null;
              }
              return socket;
            }),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await socket.dispose();
          for (final p in peers) {
            await p.close();
          }
        });

        await container.read(pairingConfigProvider.future);
        store.loadGate = Completer<void>();

        container.read(connectionProvider);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // While _persistLastEpoch is awaiting store.load(), unpair() clears store.
        await container.read(pairingConfigProvider.notifier).unpair();
        expect(store._stored, isNull);

        store.loadGate!.complete();
        await Future<void>.delayed(Duration.zero);

        expect(store._stored, isNull);
        expect(store.saveCount, 0);
      },
    );
  });
}

class _FixedTestPairingNotifier extends PairingConfigNotifier {
  _FixedTestPairingNotifier(this._config);
  final PairingConfig _config;

  @override
  Future<PairingConfig?> build() async => _config;
}

class _ControlledTimer implements Timer {
  _ControlledTimer(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) {
      return;
    }
    _active = false;
    _tick += 1;
    _callback();
  }
}

class _DelayedLoadPairingStore extends _MemoryPairingStore {
  _DelayedLoadPairingStore([super.stored]);

  Completer<void>? loadGate;

  @override
  Future<PairingConfig?> load() async {
    final snapshot = _stored;
    final gate = loadGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return snapshot;
  }
}
