import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/config.dart';
import '../domain/models.dart';

/// Raised when the bridge cannot be reached over LAN / Tailscale (including
/// iPadOS Local Network permission denials or timeouts).
class LocalNetworkException implements Exception {
  const LocalNetworkException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => 'LocalNetworkException: $message';
}

/// Raised when the bridge responds with a non-2xx HTTP status code.
class BridgeApiException implements Exception {
  const BridgeApiException({
    required this.statusCode,
    required this.message,
    this.body,
  });

  final int statusCode;
  final String message;
  final String? body;

  @override
  String toString() => 'BridgeApiException($statusCode): $message';
}

/// Raised when the bridge rejects the Bearer token (HTTP 401/403).
class UnauthorizedException extends BridgeApiException {
  const UnauthorizedException({
    required super.statusCode,
    required super.message,
    super.body,
  });
}

/// Typed REST client for the Antigravity Remote Control bridge (`v1`).
class BridgeRestClient {
  BridgeRestClient({
    required this.config,
    http.Client? httpClient,
    this.timeout = AppConfig.httpTimeout,
  })  : _client = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  final PairingConfig config;
  final http.Client _client;
  final bool _ownsClient;
  final Duration timeout;

  Map<String, String> _headers({bool authorized = true}) {
    return {
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      if (authorized) 'Authorization': 'Bearer ${config.token}',
    };
  }

  Uri _uri(String path) => config.httpBaseUri.replace(path: path);

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool authorized = true,
  }) async {
    final uri = _uri(path);
    final headers = _headers(authorized: authorized);
    final encodedBody = body != null ? jsonEncode(body) : null;

    try {
      final Future<http.Response> future = switch (method) {
        'GET' => _client.get(uri, headers: headers),
        'POST' => _client.post(uri, headers: headers, body: encodedBody),
        _ => throw ArgumentError.value(method, 'method'),
      };
      return await future.timeout(timeout);
    } on TimeoutException catch (e) {
      throw LocalNetworkException(
        'Timed out reaching bridge at ${config.host}:${config.port}. '
        'Verify your PC bridge is running and Local Network access is allowed in iPadOS Settings.',
        cause: e,
      );
    } on SocketException catch (e) {
      throw LocalNetworkException(
        'Cannot reach bridge at ${config.host}:${config.port} (${e.message}). '
        'Check Wi-Fi/Tailscale connectivity and iPadOS Local Network permission.',
        cause: e,
      );
    } on http.ClientException catch (e) {
      throw LocalNetworkException(
        'Network error reaching bridge at ${config.host}:${config.port}: ${e.message}',
        cause: e,
      );
    }
  }

  Map<String, dynamic> _decodeJsonOrThrow(http.Response response) {
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw UnauthorizedException(
        statusCode: response.statusCode,
        message: 'Bridge rejected request (${response.statusCode})',
        body: response.body,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw BridgeApiException(
        statusCode: response.statusCode,
        message: 'Bridge error ${response.statusCode}: ${response.reasonPhrase ?? ''}',
        body: response.body,
      );
    }
    if (response.body.isEmpty) {
      return const {};
    }
    final decoded = jsonDecode(response.body);
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    throw BridgeApiException(
      statusCode: response.statusCode,
      message: 'Unexpected JSON response shape',
      body: response.body,
    );
  }

  void _ensureSuccessNoBody(http.Response response) {
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw UnauthorizedException(
        statusCode: response.statusCode,
        message: 'Bridge rejected request (${response.statusCode})',
        body: response.body,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw BridgeApiException(
        statusCode: response.statusCode,
        message: 'Bridge error ${response.statusCode}: ${response.reasonPhrase ?? ''}',
        body: response.body,
      );
    }
  }

  /// `GET /health` (unauthenticated).
  Future<Map<String, dynamic>> health() async {
    final response = await _send('GET', '/health', authorized: false);
    return _decodeJsonOrThrow(response);
  }

  /// `GET /v1/workspaces`
  Future<List<String>> listWorkspaces() async {
    final response = await _send('GET', '/v1/workspaces');
    final data = _decodeJsonOrThrow(response);
    final roots = data['roots'] as List<dynamic>? ?? const [];
    return roots.map((e) => e.toString()).toList(growable: false);
  }

  /// `GET /v1/sessions`
  Future<({List<SessionItem> items, int revision})> listSessions() async {
    final response = await _send('GET', '/v1/sessions');
    final data = _decodeJsonOrThrow(response);
    final rawItems = data['items'] as List<dynamic>? ?? const [];
    final items = rawItems
        .map((e) => SessionItem.fromJson(Map<String, dynamic>.from(e as Map)))
        .toList(growable: false);
    final revision = (data['revision'] as num?)?.toInt() ?? 0;
    return (items: items, revision: revision);
  }

  /// `POST /v1/sessions/acp`
  Future<SessionItem> createAcpSession({
    required String clientRequestId,
    required String cwd,
    String? prompt,
    String? model,
  }) async {
    final response = await _send(
      'POST',
      '/v1/sessions/acp',
      body: {
        'client_request_id': clientRequestId,
        'cwd': cwd,
        'prompt': ?prompt,
        'model': ?model,
      },
    );
    final data = _decodeJsonOrThrow(response);
    return SessionItem.fromJson(
      Map<String, dynamic>.from(data['session'] as Map),
    );
  }

  /// `POST /v1/sessions/{session_id}/prompt`
  Future<bool> sendPrompt({
    required String sessionId,
    required String clientMsgId,
    required String text,
  }) async {
    final encodedId = Uri.encodeComponent(sessionId);
    final response = await _send(
      'POST',
      '/v1/sessions/$encodedId/prompt',
      body: {
        'client_msg_id': clientMsgId,
        'text': text,
      },
    );
    final data = _decodeJsonOrThrow(response);
    return data['accepted'] as bool? ?? true;
  }

  /// `POST /v1/sessions/{session_id}/permissions/{request_id}`
  Future<void> respondPermission({
    required String sessionId,
    required String requestId,
    required PermissionDecision decision,
    required String clientRequestId,
  }) async {
    final encodedSession = Uri.encodeComponent(sessionId);
    final encodedRequest = Uri.encodeComponent(requestId);
    final response = await _send(
      'POST',
      '/v1/sessions/$encodedSession/permissions/$encodedRequest',
      body: {
        'decision': decision.wireName,
        'client_request_id': clientRequestId,
      },
    );
    _decodeJsonOrThrow(response);
  }

  /// `POST /v1/sessions/{session_id}/cancel`
  Future<void> cancelSession(String sessionId) async {
    final encodedId = Uri.encodeComponent(sessionId);
    final response = await _send('POST', '/v1/sessions/$encodedId/cancel');
    _ensureSuccessNoBody(response);
  }

  /// `POST /v1/sessions/{session_id}/close`
  Future<void> closeSession(String sessionId) async {
    final encodedId = Uri.encodeComponent(sessionId);
    final response = await _send('POST', '/v1/sessions/$encodedId/close');
    _ensureSuccessNoBody(response);
  }

  /// `POST /v1/sessions/desktop/sync`
  Future<({int revision, int synced})> syncDesktopSessions() async {
    final response = await _send('POST', '/v1/sessions/desktop/sync');
    final data = _decodeJsonOrThrow(response);
    return (
      revision: (data['revision'] as num?)?.toInt() ?? 0,
      synced: (data['synced'] as num?)?.toInt() ?? 0,
    );
  }

  /// Releases the underlying HTTP client if owned by this instance.
  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }
}
