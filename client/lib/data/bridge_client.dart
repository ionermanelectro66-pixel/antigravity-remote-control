import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/config.dart';
import '../domain/models.dart';

/// Returns true when [host] is a Tailscale MagicDNS name (`*.ts.net`) or
/// CGNAT IPv4 address (`100.64.0.0/10`).
bool isTailscaleHost(String host) {
  var normalized = host.trim().toLowerCase();
  if (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.endsWith('.ts.net')) {
    return true;
  }
  final parsed = InternetAddress.tryParse(normalized);
  if (parsed != null && parsed.type == InternetAddressType.IPv4) {
    final octets = parsed.rawAddress;
    if (octets.length == 4 &&
        octets[0] == 100 &&
        octets[1] >= 64 &&
        octets[1] <= 127) {
      return true;
    }
  }
  return false;
}

LocalNetworkException _buildNetworkException({
  required String host,
  required int port,
  required bool useTls,
  required Object cause,
  bool isTimeout = false,
  bool isTlsFailure = false,
  String? detail,
}) {
  final tailscale = isTailscaleHost(host);
  final suffix = (detail != null && detail.isNotEmpty) ? ' ($detail)' : '';

  if (isTlsFailure) {
    if (tailscale) {
      return LocalNetworkException(
        'TLS handshake failed for Tailscale host $host:$port$suffix. '
        'Verify "tailscale cert" is configured for this *.ts.net host and the certificate is valid.',
        cause: cause,
      );
    }
    return LocalNetworkException(
      'TLS handshake failed for $host:$port$suffix. '
      'Verify the bridge or tunnel presents a trusted HTTPS certificate matching "$host".',
      cause: cause,
    );
  }

  if (tailscale) {
    final transport = useTls ? ' over HTTPS/WSS' : '';
    final prefix = isTimeout
        ? 'Timed out reaching Tailscale bridge at $host:$port$transport'
        : 'Cannot reach Tailscale bridge at $host:$port$transport$suffix';
    return LocalNetworkException(
      '$prefix. Verify Tailscale VPN is connected on iPad and your PC bridge is running.',
      cause: cause,
    );
  }

  if (useTls) {
    final prefix = isTimeout
        ? 'Timed out reaching TLS bridge at $host:$port'
        : 'Cannot reach TLS bridge at $host:$port$suffix';
    return LocalNetworkException(
      '$prefix. Verify the hostname, tunnel/proxy, and valid HTTPS certificate.',
      cause: cause,
    );
  }

  if (isTimeout) {
    return LocalNetworkException(
      'Timed out reaching local Wi-Fi bridge at $host:$port. '
      'Verify your PC bridge is running on the same Wi-Fi and Local Network access is allowed in iPadOS Settings.',
      cause: cause,
    );
  }

  return LocalNetworkException(
    'Cannot reach local Wi-Fi bridge at $host:$port$suffix. '
    'Check Wi-Fi connectivity on the same LAN and iPadOS Local Network permission.',
    cause: cause,
  );
}

Future<http.Response> _executeWithDiagnostics(
  Future<http.Response> Function() requestFn, {
  required String host,
  required int port,
  required bool useTls,
  required Duration timeout,
}) async {
  try {
    return await requestFn().timeout(timeout);
  } on TimeoutException catch (e) {
    throw _buildNetworkException(
      host: host,
      port: port,
      useTls: useTls,
      cause: e,
      isTimeout: true,
    );
  } on HandshakeException catch (e) {
    throw _buildNetworkException(
      host: host,
      port: port,
      useTls: useTls,
      cause: e,
      isTlsFailure: true,
      detail: e.message,
    );
  } on TlsException catch (e) {
    throw _buildNetworkException(
      host: host,
      port: port,
      useTls: useTls,
      cause: e,
      isTlsFailure: true,
      detail: e.message,
    );
  } on SocketException catch (e) {
    throw _buildNetworkException(
      host: host,
      port: port,
      useTls: useTls,
      cause: e,
      detail: e.message,
    );
  } on http.ClientException catch (e) {
    throw _buildNetworkException(
      host: host,
      port: port,
      useTls: useTls,
      cause: e,
      detail: e.message,
    );
  }
}

void _ensureSuccessStatus(
  http.Response response, {
  String? unauthorizedMessage,
}) {
  if (response.statusCode == 401 || response.statusCode == 403) {
    throw UnauthorizedException(
      statusCode: response.statusCode,
      message:
          unauthorizedMessage ?? 'Bridge rejected request (${response.statusCode})',
      body: response.body,
    );
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw BridgeApiException(
      statusCode: response.statusCode,
      message:
          'Bridge error ${response.statusCode}: ${response.reasonPhrase ?? ''}',
      body: response.body,
    );
  }
}

Map<String, dynamic> _decodeJsonResponse(
  http.Response response, {
  String? unauthorizedMessage,
}) {
  _ensureSuccessStatus(
    response,
    unauthorizedMessage: unauthorizedMessage,
  );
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

/// Exchanges a single-use v2 pairing [code] at `POST /v1/pair` for a
/// revocable per-device [PairingConfig].
Future<PairingConfig> exchangePairingCode({
  required String host,
  required int port,
  required bool useTls,
  required String code,
  required String deviceName,
  String platform = 'ipados',
  http.Client? httpClient,
  Duration timeout = AppConfig.httpTimeout,
}) =>
    _exchangePairingCodeImpl(
      host: host,
      port: port,
      useTls: useTls,
      code: code,
      deviceName: deviceName,
      platform: platform,
      httpClient: httpClient,
      timeout: timeout,
    );

Future<PairingConfig> _exchangePairingCodeImpl({
  required String host,
  required int port,
  required bool useTls,
  required String code,
  required String deviceName,
  String platform = 'ipados',
  http.Client? httpClient,
  Duration timeout = AppConfig.httpTimeout,
}) async {
  final trimmedHost = host.trim();
  final trimmedCode = code.trim();
  if (trimmedHost.isEmpty) {
    throw const FormatException('Host must not be empty');
  }
  if (port < 1 || port > 65535) {
    throw FormatException('Invalid port: $port');
  }
  if (trimmedCode.isEmpty) {
    throw const FormatException('Pairing code must not be empty');
  }

  final ownsClient = httpClient == null;
  final client = httpClient ?? http.Client();
  final uri = Uri(
    scheme: useTls ? 'https' : 'http',
    host: trimmedHost,
    port: port,
    path: '/v1/pair',
  );

  try {
    final response = await _executeWithDiagnostics(
      () => client.post(
        uri,
        headers: const {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'code': trimmedCode,
          'device_name': deviceName.trim().isEmpty ? 'iPad' : deviceName.trim(),
          'platform': platform,
        }),
      ),
      host: trimmedHost,
      port: port,
      useTls: useTls,
      timeout: timeout,
    );

    final data = _decodeJsonResponse(
      response,
      unauthorizedMessage:
          'Pairing code was rejected or expired (${response.statusCode}). Generate a fresh QR code on your PC.',
    );

    final token = (data['token'] as String?)?.trim() ?? '';
    final rawDeviceId = (data['device_id'] as String?)?.trim();
    if (token.isEmpty) {
      throw BridgeApiException(
        statusCode: response.statusCode,
        message: 'Bridge pairing response missing device token',
        body: response.body,
      );
    }

    return PairingConfig(
      host: trimmedHost,
      port: port,
      token: token,
      useTls: useTls,
      deviceId: (rawDeviceId == null || rawDeviceId.isEmpty) ? null : rawDeviceId,
    );
  } finally {
    if (ownsClient) {
      client.close();
    }
  }
}

/// Raised when the bridge cannot be reached over LAN / Tailscale (including
/// iPadOS Local Network permission denials, TLS errors, or timeouts).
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

/// Raised when the bridge rejects the Bearer token or pairing code (HTTP 401/403).
class UnauthorizedException extends BridgeApiException {
  const UnauthorizedException({
    required super.statusCode,
    required super.message,
    super.body,
  });
}

/// Typed REST client for the Antigravity Remote Control bridge (`v1`/`v2`).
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

  /// Convenience alias for [exchangePairingCode] on [BridgeRestClient].
  static Future<PairingConfig> exchangePairingCode({
    required String host,
    required int port,
    required bool useTls,
    required String code,
    required String deviceName,
    String platform = 'ipados',
    http.Client? httpClient,
    Duration timeout = AppConfig.httpTimeout,
  }) =>
      _exchangePairingCodeImpl(
        host: host,
        port: port,
        useTls: useTls,
        code: code,
        deviceName: deviceName,
        platform: platform,
        httpClient: httpClient,
        timeout: timeout,
      );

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
  }) {
    final uri = _uri(path);
    final headers = _headers(authorized: authorized);
    final encodedBody = body != null ? jsonEncode(body) : null;

    return _executeWithDiagnostics(
      () => switch (method) {
        'GET' => _client.get(uri, headers: headers),
        'POST' => _client.post(uri, headers: headers, body: encodedBody),
        _ => throw ArgumentError.value(method, 'method'),
      },
      host: config.host,
      port: config.port,
      useTls: config.useTls,
      timeout: timeout,
    );
  }

  Map<String, dynamic> _decodeJsonOrThrow(http.Response response) =>
      _decodeJsonResponse(response);

  void _ensureSuccessNoBody(http.Response response) =>
      _ensureSuccessStatus(response);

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
