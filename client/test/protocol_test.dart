import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antigravity_remote_client/data/bridge_client.dart';
import 'package:antigravity_remote_client/domain/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('PairingConfig.fromPairingUri', () {
    test('parses valid antigravity-rc pairing URI without putting token in wsUri query', () {
      final config = PairingConfig.fromPairingUri(
        'antigravity-rc://pair?host=192.168.1.42&port=8787&token=tok_abc-123_XYZ',
      );

      expect(config.host, '192.168.1.42');
      expect(config.port, 8787);
      expect(config.token, 'tok_abc-123_XYZ');
      expect(config.httpBaseUri, Uri.parse('http://192.168.1.42:8787'));
      expect(config.wsUri, Uri.parse('ws://192.168.1.42:8787/v1/ws'));
      expect(config.wsUri.queryParameters, isEmpty);
      expect(config.wsUri.toString(), isNot(contains('tok_abc-123_XYZ')));
    });

    test('defaults port to 8787 when omitted', () {
      final config = PairingConfig.fromPairingUri(
        'antigravity-rc://pair?host=100.64.10.2&token=secret-token',
      );

      expect(config.host, '100.64.10.2');
      expect(config.port, 8787);
      expect(config.token, 'secret-token');
    });

    test('rejects invalid scheme, host action, missing fields, or bad port', () {
      const invalidUris = [
        'https://pair?host=192.168.1.42&port=8787&token=abc',
        'antigravity-rc://connect?host=192.168.1.42&port=8787&token=abc',
        'antigravity-rc://pair?port=8787&token=abc',
        'antigravity-rc://pair?host=&port=8787&token=abc',
        'antigravity-rc://pair?host=192.168.1.42&port=8787',
        'antigravity-rc://pair?host=192.168.1.42&port=8787&token=',
        'antigravity-rc://pair?host=192.168.1.42&port=abc&token=abc',
        'antigravity-rc://pair?host=192.168.1.42&port=70000&token=abc',
        'antigravity-rc://pair?host=192.168.1.42&port=0&token=abc',
        'not a uri at all :::',
      ];

      for (final raw in invalidUris) {
        expect(
          () => PairingConfig.fromPairingUri(raw),
          throwsFormatException,
          reason: 'Expected FormatException for "$raw"',
        );
      }
    });
  });

  group('SessionItem JSON parsing', () {
    test('parses ACP session with pending_permissions', () {
      final session = SessionItem.fromJson({
        'session_id': 'acp:550e8400-e29b-41d4-a716-446655440000',
        'source': 'acp',
        'native_id': '550e8400-e29b-41d4-a716-446655440000',
        'state': 'awaiting_permission',
        'title': 'Fix auth bug',
        'cwd': r'D:\Projects\demo',
        'updated_at': '2026-12-06T00:00:00Z',
        'pending_permissions': [
          {
            'request_id': 'req-1',
            'call_id': 'call-1',
            'tool_name': 'run_command',
            'description': 'git status',
            'args': {'command': 'git status'},
            'expires_at': '2026-12-06T00:02:00Z',
            'status': 'pending',
          },
        ],
      });

      expect(session.sessionId, 'acp:550e8400-e29b-41d4-a716-446655440000');
      expect(session.source, SessionSource.acp);
      expect(session.nativeId, '550e8400-e29b-41d4-a716-446655440000');
      expect(session.state, SessionState.awaitingPermission);
      expect(session.title, 'Fix auth bug');
      expect(session.cwd, r'D:\Projects\demo');
      expect(session.updatedAt.toUtc(), DateTime.utc(2026, 12, 6));
      expect(session.pendingPermissions, hasLength(1));

      final perm = session.pendingPermissions.first;
      expect(perm.requestId, 'req-1');
      expect(perm.callId, 'call-1');
      expect(perm.toolName, 'run_command');
      expect(perm.description, 'git status');
      expect(perm.args, {'command': 'git status'});
      expect(perm.expiresAt?.toUtc(), DateTime.utc(2026, 12, 6, 0, 2));
      expect(perm.status, PermissionStatus.pending);
      expect(perm.decision, isNull);
    });

    test('parses Desktop session with empty pending_permissions and null cwd', () {
      final session = SessionItem.fromJson({
        'session_id': 'desktop:conv-42',
        'source': 'desktop',
        'native_id': 'conv-42',
        'state': 'idle',
        'title': 'Desktop chat',
        'cwd': null,
        'updated_at': '2026-12-06T01:00:00Z',
        'pending_permissions': <dynamic>[],
      });

      expect(session.source, SessionSource.desktop);
      expect(session.state, SessionState.idle);
      expect(session.cwd, isNull);
      expect(session.pendingPermissions, isEmpty);
    });
  });

  group('WsEnvelope parsing', () {
    test('parses stream_delta, thought, and tool_call envelopes', () {
      final delta = WsEnvelope.fromJson({
        'v': 1,
        'seq': 10,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'stream_delta',
        'data': {'text': 'Hello world'},
      });
      expect(delta.eventType, ChatEventType.streamDelta);
      expect(delta.seq, 10);
      expect(delta.sessionId, 'acp:1');
      expect(delta.source, SessionSource.acp);
      expect(delta.toChatEvent().text, 'Hello world');

      final thought = WsEnvelope.fromJson({
        'v': 1,
        'seq': 11,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'thought',
        'data': {'text': 'Checking files...'},
      });
      expect(thought.eventType, ChatEventType.thought);
      expect(thought.toChatEvent().text, 'Checking files...');

      final toolCall = WsEnvelope.fromJson({
        'v': 1,
        'seq': 12,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'tool_call',
        'data': {
          'call_id': 'call-9',
          'name': 'read_file',
          'args': {'path': 'README.md'},
          'status': 'completed',
          'output_preview': '# Title',
        },
      });
      expect(toolCall.eventType, ChatEventType.toolCall);
      final toolEvent = toolCall.toChatEvent();
      expect(toolEvent.callId, 'call-9');
      expect(toolEvent.toolName, 'read_file');
      expect(toolEvent.toolStatus, 'completed');
      expect(toolEvent.outputPreview, '# Title');
      expect(toolEvent.args, {'path': 'README.md'});
    });

    test('parses permission_request and permission_response envelopes', () {
      final permReq = WsEnvelope.fromJson({
        'v': 1,
        'seq': 13,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'permission_request',
        'data': {
          'request_id': 'req-7',
          'call_id': 'call-7',
          'tool_name': 'run_command',
          'description': 'pytest -v',
          'args': {'cmd': 'pytest -v'},
          'expires_at': '2026-12-06T00:05:00Z',
        },
      });
      expect(permReq.eventType, ChatEventType.permissionRequest);
      final reqEvent = permReq.toChatEvent();
      expect(reqEvent.permission, isNotNull);
      expect(reqEvent.permission!.requestId, 'req-7');
      expect(reqEvent.permission!.toolName, 'run_command');

      final permResp = WsEnvelope.fromJson({
        'v': 1,
        'seq': 14,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'permission_response',
        'data': {
          'request_id': 'req-7',
          'decision': 'approve',
          'status': 'resolved',
        },
      });
      expect(permResp.eventType, ChatEventType.permissionResponse);
      final respEvent = permResp.toChatEvent();
      expect(respEvent.requestId, 'req-7');
      expect(respEvent.decision, PermissionDecision.approve);
      expect(respEvent.permissionStatus, PermissionStatus.resolved);
    });

    test('parses session_state, sessions_sync, and error envelopes', () {
      final stateEnv = WsEnvelope.fromJson({
        'v': 1,
        'seq': 15,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'session_state',
        'data': {'state': 'running'},
      });
      expect(stateEnv.eventType, ChatEventType.sessionState);
      expect(stateEnv.toChatEvent().sessionState, SessionState.running);

      final syncEnv = WsEnvelope.fromJson({
        'v': 1,
        'seq': 0,
        'type': 'sessions_sync',
        'data': {
          'revision': 12,
          'items': [
            {
              'session_id': 'acp:1',
              'source': 'acp',
              'native_id': '1',
              'state': 'ready',
              'title': 'Session 1',
              'updated_at': '2026-12-06T00:00:00Z',
              'pending_permissions': <dynamic>[],
            },
          ],
        },
      });
      expect(syncEnv.eventType, ChatEventType.sessionsSync);
      final syncEvent = syncEnv.toChatEvent();
      expect(syncEvent.revision, 12);
      expect(syncEvent.sessions, hasLength(1));
      expect(syncEvent.sessions!.first.sessionId, 'acp:1');

      final errEnv = WsEnvelope.fromJson({
        'v': 1,
        'seq': 16,
        'session_id': 'acp:1',
        'source': 'acp',
        'type': 'error',
        'data': {
          'code': 'timeout',
          'message': 'ACP timed out',
          'retryable': true,
        },
      });
      expect(errEnv.eventType, ChatEventType.error);
      final errEvent = errEnv.toChatEvent();
      expect(errEvent.errorCode, 'timeout');
      expect(errEvent.errorMessage, 'ACP timed out');
      expect(errEvent.retryable, isTrue);
    });

    test('parses replay_reset and replay_complete control frames', () {
      final reset = WsEnvelope.fromJson({
        'v': 1,
        'type': 'replay_reset',
        'session_id': 'acp:1',
        'oldest_seq': 51,
        'pending_permissions': [
          {
            'request_id': 'req-99',
            'call_id': 'call-99',
            'tool_name': 'write_file',
            'description': 'Write foo.dart',
            'args': <String, dynamic>{},
            'status': 'pending',
          },
        ],
      });
      expect(reset.eventType, ChatEventType.replayReset);
      expect(reset.seq, 0);
      expect(reset.sessionId, 'acp:1');
      expect(reset.oldestSeq, 51);
      expect(reset.pendingPermissions, hasLength(1));
      expect(reset.pendingPermissions.first.requestId, 'req-99');

      final complete = WsEnvelope.fromJson({
        'v': 1,
        'type': 'replay_complete',
        'session_id': 'acp:1',
        'pending_permissions': <dynamic>[],
      });
      expect(complete.eventType, ChatEventType.replayComplete);
      expect(complete.sessionId, 'acp:1');
      expect(complete.pendingPermissions, isEmpty);
    });
  });

  group('PairingUriPayload v1 and v2 parsing', () {
    test('parses v2 TLS pairing URI and defaults port to 443 when tls=1', () {
      final payload = PairingUriPayload.parse(
        'antigravity-rc://pair?v=2&host=pc.ts.net&tls=1&code=xyz',
      );

      expect(payload.version, PairingUriVersion.v2);
      expect(payload.host, 'pc.ts.net');
      expect(payload.port, 443);
      expect(payload.useTls, isTrue);
      expect(payload.code, 'xyz');
      expect(payload.token, isNull);
      expect(payload.expiresAt, isNull);
    });

    test('parses v2 URI with explicit port and exp timestamp', () {
      final payload = PairingUriPayload.parse(
        'antigravity-rc://pair?v=2&host=100.64.10.2&port=8787&tls=0&code=one-time-code&exp=1796540000',
      );

      expect(payload.version, PairingUriVersion.v2);
      expect(payload.host, '100.64.10.2');
      expect(payload.port, 8787);
      expect(payload.useTls, isFalse);
      expect(payload.code, 'one-time-code');
      expect(
        payload.expiresAt,
        DateTime.fromMillisecondsSinceEpoch(1796540000 * 1000, isUtc: true),
      );
    });

    test('parses v1 pairing URI with optional tls=1', () {
      final payload = PairingUriPayload.parse(
        'antigravity-rc://pair?host=pc.ts.net&tls=1&token=static-tok',
      );

      expect(payload.version, PairingUriVersion.v1);
      expect(payload.host, 'pc.ts.net');
      expect(payload.port, 443);
      expect(payload.useTls, isTrue);
      expect(payload.token, 'static-tok');
      expect(payload.code, isNull);
    });

    test('rejects invalid v2 URIs and unsupported versions', () {
      const invalid = [
        'antigravity-rc://pair?v=2&host=pc.ts.net&tls=1',
        'antigravity-rc://pair?v=2&host=pc.ts.net&tls=1&code=',
        'antigravity-rc://pair?v=3&host=pc.ts.net&code=xyz',
        'antigravity-rc://pair?v=2&host=pc.ts.net&tls=maybe&code=xyz',
        'antigravity-rc://pair?v=2&host=pc.ts.net&code=xyz&exp=notanumber',
      ];
      for (final raw in invalid) {
        expect(
          () => PairingUriPayload.parse(raw),
          throwsFormatException,
          reason: 'Expected FormatException for "$raw"',
        );
      }
    });
  });

  group('PairingConfig v2 TLS and JSON compatibility', () {
    test('toPairingUri includes tls=1 and round-trips useTls via fromPairingUri', () {
      const config = PairingConfig(
        host: 'pc.ts.net',
        port: 8787,
        token: 'tok',
        useTls: true,
      );

      final uri = config.toPairingUri();
      expect(uri, contains('tls=1'));
      expect(config.httpBaseUri, Uri.parse('https://pc.ts.net:8787'));
      expect(config.wsUri, Uri.parse('wss://pc.ts.net:8787/v1/ws'));

      final parsed = PairingConfig.fromPairingUri(uri);
      expect(parsed.host, 'pc.ts.net');
      expect(parsed.port, 8787);
      expect(parsed.token, 'tok');
      expect(parsed.useTls, isTrue);
    });

    test('fromPairingUri defaults port to 443 when tls=1 and port omitted', () {
      final parsed = PairingConfig.fromPairingUri(
        'antigravity-rc://pair?host=pc.ts.net&tls=1&token=tok',
      );
      expect(parsed.port, 443);
      expect(parsed.useTls, isTrue);
    });

    test('fromPairingUri rejects v2 code-only URI without token', () {
      expect(
        () => PairingConfig.fromPairingUri(
          'antigravity-rc://pair?v=2&host=pc.ts.net&tls=1&code=xyz',
        ),
        throwsFormatException,
      );
    });

    test('fromJson reads legacy v1 JSON without device_id or last_epoch', () {
      final config = PairingConfig.fromJson({
        'host': '192.168.1.42',
        'port': 8787,
        'token': 'legacy-tok',
      });

      expect(config.host, '192.168.1.42');
      expect(config.port, 8787);
      expect(config.token, 'legacy-tok');
      expect(config.useTls, isFalse);
      expect(config.deviceId, isNull);
      expect(config.lastEpoch, isNull);
    });

    test('toJson and fromJson round-trip device_id and last_epoch', () {
      const config = PairingConfig(
        host: 'pc.ts.net',
        port: 443,
        token: 'dev-tok',
        useTls: true,
        deviceId: 'dev-123',
        lastEpoch: 'ep-abc',
      );

      final roundTripped = PairingConfig.fromJson(config.toJson());
      expect(roundTripped, config);
      expect(roundTripped.deviceId, 'dev-123');
      expect(roundTripped.lastEpoch, 'ep-abc');
    });
  });

  group('exchangePairingCode and reachability diagnostics', () {
    test('exchanges one-time code for per-device PairingConfig via POST /v1/pair', () async {
      late Uri capturedUrl;
      late Map<String, String> capturedHeaders;
      late Map<String, dynamic> capturedBody;

      final mockClient = MockClient((request) async {
        capturedUrl = request.url;
        capturedHeaders = request.headers;
        capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'device_id': 'dev-uuid-1',
            'token': 'device-bearer-token',
            'expires_at': null,
            'scopes': ['read', 'exec', 'approve'],
          }),
          200,
        );
      });

      final config = await exchangePairingCode(
        host: 'pc.ts.net',
        port: 443,
        useTls: true,
        code: 'code-xyz',
        deviceName: 'iPad Pro',
        httpClient: mockClient,
      );

      expect(capturedUrl.scheme, 'https');
      expect(capturedUrl.host, 'pc.ts.net');
      expect(capturedUrl.path, '/v1/pair');
      expect(capturedUrl.queryParameters, isEmpty);
      expect(capturedHeaders.containsKey('Authorization'), isFalse);
      expect(capturedBody, {
        'code': 'code-xyz',
        'device_name': 'iPad Pro',
        'platform': 'ipados',
      });

      expect(config.host, 'pc.ts.net');
      expect(config.port, 443);
      expect(config.useTls, isTrue);
      expect(config.token, 'device-bearer-token');
      expect(config.deviceId, 'dev-uuid-1');
    });

    test('exchangePairingCode maps 401 to UnauthorizedException and 429 to BridgeApiException', () async {
      final client401 = MockClient(
        (_) async => http.Response('{"detail":"Invalid or expired"}', 401),
      );
      await expectLater(
        () => exchangePairingCode(
          host: 'pc.ts.net',
          port: 443,
          useTls: true,
          code: 'bad',
          deviceName: 'iPad',
          httpClient: client401,
        ),
        throwsA(isA<UnauthorizedException>()),
      );

      final client429 = MockClient(
        (_) async => http.Response('{"detail":"Rate limited"}', 429),
      );
      await expectLater(
        () => exchangePairingCode(
          host: 'pc.ts.net',
          port: 443,
          useTls: true,
          code: 'bad',
          deviceName: 'iPad',
          httpClient: client429,
        ),
        throwsA(
          isA<BridgeApiException>().having((e) => e.statusCode, 'statusCode', 429),
        ),
      );
    });

    test('distinguishes Tailscale (*.ts.net and 100.64.0.0/10), TLS, and local Wi-Fi errors', () async {
      final tsDomainClient = BridgeRestClient(
        config: const PairingConfig(
          host: 'my-pc.tail1234.ts.net',
          port: 443,
          token: 'tok',
          useTls: true,
        ),
        httpClient: MockClient(
          (_) async => throw const SocketException('Network unreachable'),
        ),
      );
      await expectLater(
        tsDomainClient.health,
        throwsA(
          isA<LocalNetworkException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            contains('tailscale'),
          ),
        ),
      );

      final tsIpClient = BridgeRestClient(
        config: const PairingConfig(
          host: '100.64.12.5',
          port: 8787,
          token: 'tok',
          useTls: false,
        ),
        httpClient: MockClient(
          (_) async => throw TimeoutException('timed out'),
        ),
      );
      await expectLater(
        tsIpClient.health,
        throwsA(
          isA<LocalNetworkException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            contains('tailscale'),
          ),
        ),
      );

      final tlsClient = BridgeRestClient(
        config: const PairingConfig(
          host: 'bridge.example.com',
          port: 443,
          token: 'tok',
          useTls: true,
        ),
        httpClient: MockClient(
          (_) async => throw const HandshakeException('CERTIFICATE_VERIFY_FAILED'),
        ),
      );
      await expectLater(
        tlsClient.health,
        throwsA(
          isA<LocalNetworkException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            allOf(contains('tls'), contains('certificate')),
          ),
        ),
      );

      final lanClient = BridgeRestClient(
        config: const PairingConfig(
          host: '192.168.1.42',
          port: 8787,
          token: 'tok',
          useTls: false,
        ),
        httpClient: MockClient(
          (_) async => throw const SocketException('Connection refused'),
        ),
      );
      await expectLater(
        lanClient.health,
        throwsA(
          isA<LocalNetworkException>().having(
            (e) => e.message.toLowerCase(),
            'message',
            allOf(
              contains('wi-fi'),
              isNot(contains('tailscale')),
            ),
          ),
        ),
      );
    });
  });
}
