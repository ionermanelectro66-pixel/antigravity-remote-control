import 'dart:convert';

import '../core/config.dart';

/// Lifecycle states of the client's WebSocket connection to the bridge.
enum ConnectionPhase {
  disconnected,
  connecting,
  authenticating,
  connected,
  reconnecting,
  error,
}

/// Origin of a remote Antigravity session.
enum SessionSource {
  acp('acp'),
  desktop('desktop');

  const SessionSource(this.wireName);

  final String wireName;

  static SessionSource fromWire(String? value) {
    return switch (value) {
      'acp' => SessionSource.acp,
      'desktop' => SessionSource.desktop,
      _ => throw FormatException('Unknown session source: $value'),
    };
  }

  static SessionSource? tryFromWire(String? value) {
    return switch (value) {
      'acp' => SessionSource.acp,
      'desktop' => SessionSource.desktop,
      _ => null,
    };
  }
}

/// Execution state of a remote session.
enum SessionState {
  connecting('connecting'),
  ready('ready'),
  running('running'),
  awaitingPermission('awaiting_permission'),
  idle('idle'),
  error('error'),
  closed('closed');

  const SessionState(this.wireName);

  final String wireName;

  static SessionState fromWire(String? value) {
    for (final state in SessionState.values) {
      if (state.wireName == value) {
        return state;
      }
    }
    throw FormatException('Unknown session state: $value');
  }
}

/// User decision for an interactive tool permission gate.
enum PermissionDecision {
  approve('approve'),
  deny('deny');

  const PermissionDecision(this.wireName);

  final String wireName;

  static PermissionDecision fromWire(String? value) {
    return switch (value) {
      'approve' => PermissionDecision.approve,
      'deny' => PermissionDecision.deny,
      _ => throw FormatException('Unknown permission decision: $value'),
    };
  }
}

/// Resolution status of a permission request.
enum PermissionStatus {
  pending('pending'),
  resolved('resolved'),
  expired('expired');

  const PermissionStatus(this.wireName);

  final String wireName;

  static PermissionStatus fromWire(String? value) {
    return switch (value) {
      'pending' => PermissionStatus.pending,
      'resolved' => PermissionStatus.resolved,
      'expired' => PermissionStatus.expired,
      _ => PermissionStatus.pending,
    };
  }
}

/// Version of an `antigravity-rc://pair` QR URI payload.
enum PairingUriVersion { v1, v2 }

/// Parsed payload from an `antigravity-rc://pair?...` QR code or deep link.
class PairingUriPayload {
  const PairingUriPayload({
    required this.version,
    required this.host,
    required this.port,
    required this.useTls,
    this.token,
    this.code,
    this.expiresAt,
  });

  final PairingUriVersion version;
  final String host;
  final int port;
  final bool useTls;
  final String? token;
  final String? code;
  final DateTime? expiresAt;

  /// Parses a `v1` (static token) or `v2` (one-time code) pairing URI.
  factory PairingUriPayload.parse(String raw) {
    final Uri uri;
    try {
      uri = Uri.parse(raw.trim());
    } on FormatException {
      throw const FormatException('Invalid pairing URI syntax');
    }

    if (uri.scheme != AppConfig.pairingScheme) {
      throw FormatException('Invalid pairing URI scheme: ${uri.scheme}');
    }
    if (uri.host != AppConfig.pairingHost) {
      throw FormatException('Invalid pairing URI action: ${uri.host}');
    }

    final host = uri.queryParameters['host']?.trim() ?? '';
    if (host.isEmpty) {
      throw const FormatException('Missing host in pairing URI');
    }

    final tlsRaw = uri.queryParameters['tls']?.trim().toLowerCase();
    final bool useTls;
    if (tlsRaw == null || tlsRaw.isEmpty || tlsRaw == '0' || tlsRaw == 'false') {
      useTls = false;
    } else if (tlsRaw == '1' || tlsRaw == 'true') {
      useTls = true;
    } else {
      throw FormatException('Invalid tls flag in pairing URI: $tlsRaw');
    }

    final portRaw = uri.queryParameters['port']?.trim();
    final int port;
    if (portRaw == null || portRaw.isEmpty) {
      port = useTls ? 443 : AppConfig.defaultPort;
    } else {
      final parsed = int.tryParse(portRaw);
      if (parsed == null || parsed < 1 || parsed > 65535) {
        throw FormatException('Invalid port in pairing URI: $portRaw');
      }
      port = parsed;
    }

    final versionRaw = uri.queryParameters['v']?.trim();
    final PairingUriVersion version;
    if (versionRaw == null || versionRaw.isEmpty || versionRaw == '1') {
      version = PairingUriVersion.v1;
    } else if (versionRaw == '2') {
      version = PairingUriVersion.v2;
    } else {
      throw FormatException('Unsupported pairing URI version: $versionRaw');
    }

    if (version == PairingUriVersion.v2) {
      final code = uri.queryParameters['code']?.trim() ?? '';
      if (code.isEmpty) {
        throw const FormatException('Missing code in v2 pairing URI');
      }

      DateTime? expiresAt;
      final expRaw = uri.queryParameters['exp']?.trim();
      if (expRaw != null && expRaw.isNotEmpty) {
        final expSeconds = int.tryParse(expRaw);
        if (expSeconds == null || expSeconds < 0) {
          throw FormatException('Invalid exp timestamp in pairing URI: $expRaw');
        }
        expiresAt = DateTime.fromMillisecondsSinceEpoch(
          expSeconds * 1000,
          isUtc: true,
        );
      }

      return PairingUriPayload(
        version: PairingUriVersion.v2,
        host: host,
        port: port,
        useTls: useTls,
        code: code,
        expiresAt: expiresAt,
      );
    }

    final token = uri.queryParameters['token']?.trim() ?? '';
    if (token.isEmpty) {
      throw const FormatException('Missing token in pairing URI');
    }

    return PairingUriPayload(
      version: PairingUriVersion.v1,
      host: host,
      port: port,
      useTls: useTls,
      token: token,
    );
  }
}

/// Connection configuration parsed from a QR pairing URI, code exchange, or manual entry.
class PairingConfig {
  const PairingConfig({
    required this.host,
    required this.port,
    required this.token,
    this.useTls = false,
    this.deviceId,
    this.lastEpoch,
  });

  final String host;
  final int port;
  final String token;
  final bool useTls;
  final String? deviceId;
  final String? lastEpoch;

  /// Returns a copy of this configuration with the specified fields updated.
  PairingConfig copyWith({
    String? host,
    int? port,
    String? token,
    bool? useTls,
    String? deviceId,
    String? lastEpoch,
  }) {
    return PairingConfig(
      host: host ?? this.host,
      port: port ?? this.port,
      token: token ?? this.token,
      useTls: useTls ?? this.useTls,
      deviceId: deviceId ?? this.deviceId,
      lastEpoch: lastEpoch ?? this.lastEpoch,
    );
  }

  /// Base HTTP(S) URI for REST calls.
  Uri get httpBaseUri => Uri(
        scheme: useTls ? 'https' : 'http',
        host: host,
        port: port,
      );

  /// WebSocket URI for `/v1/ws`. Never embeds the bearer token in query params.
  Uri get wsUri => Uri(
        scheme: useTls ? 'wss' : 'ws',
        host: host,
        port: port,
        path: '/v1/ws',
      );

  /// Encodes this pairing config back into a QR pairing URI.
  String toPairingUri() {
    return Uri(
      scheme: AppConfig.pairingScheme,
      host: AppConfig.pairingHost,
      queryParameters: {
        'host': host,
        'port': port.toString(),
        'tls': useTls ? '1' : '0',
        'token': token,
      },
    ).toString();
  }

  /// Parses and validates a `v1` `antigravity-rc://pair?host=...&port=...&token=...` URI.
  factory PairingConfig.fromPairingUri(String raw) {
    final payload = PairingUriPayload.parse(raw);
    if (payload.version == PairingUriVersion.v2 || payload.token == null) {
      throw const FormatException(
        'v2 pairing URI requires code exchange via /v1/pair',
      );
    }
    return PairingConfig(
      host: payload.host,
      port: payload.port,
      token: payload.token!,
      useTls: payload.useTls,
    );
  }

  factory PairingConfig.fromJson(Map<String, dynamic> json) {
    final host = (json['host'] as String?)?.trim() ?? '';
    final port = (json['port'] as num?)?.toInt() ?? AppConfig.defaultPort;
    final token = (json['token'] as String?)?.trim() ?? '';
    final useTls = json['use_tls'] as bool? ?? false;
    final rawDeviceId = (json['device_id'] as String?)?.trim();
    final rawLastEpoch = (json['last_epoch'] as String?)?.trim();
    if (host.isEmpty || token.isEmpty || port < 1 || port > 65535) {
      throw const FormatException('Invalid stored PairingConfig JSON');
    }
    return PairingConfig(
      host: host,
      port: port,
      token: token,
      useTls: useTls,
      deviceId: (rawDeviceId == null || rawDeviceId.isEmpty) ? null : rawDeviceId,
      lastEpoch:
          (rawLastEpoch == null || rawLastEpoch.isEmpty) ? null : rawLastEpoch,
    );
  }

  Map<String, dynamic> toJson() => {
        'host': host,
        'port': port,
        'token': token,
        'use_tls': useTls,
        if (deviceId != null) 'device_id': deviceId,
        if (lastEpoch != null) 'last_epoch': lastEpoch,
      };

  String toJsonString() => jsonEncode(toJson());

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PairingConfig &&
          runtimeType == other.runtimeType &&
          host == other.host &&
          port == other.port &&
          token == other.token &&
          useTls == other.useTls &&
          deviceId == other.deviceId &&
          lastEpoch == other.lastEpoch;

  @override
  int get hashCode =>
      Object.hash(host, port, token, useTls, deviceId, lastEpoch);
}

/// Interactive tool-execution permission gate requested by an ACP session.
class PendingPermission {
  const PendingPermission({
    required this.requestId,
    required this.callId,
    required this.toolName,
    required this.description,
    this.args = const {},
    this.expiresAt,
    this.decision,
    this.status = PermissionStatus.pending,
  });

  final String requestId;
  final String callId;
  final String toolName;
  final String description;
  final Map<String, dynamic> args;
  final DateTime? expiresAt;
  final PermissionDecision? decision;
  final PermissionStatus status;

  factory PendingPermission.fromJson(Map<String, dynamic> json) {
    final rawArgs = json['args'];
    final rawExpires = json['expires_at'] as String?;
    final rawDecision = json['decision'] as String?;

    return PendingPermission(
      requestId: json['request_id'] as String,
      callId: json['call_id'] as String? ?? '',
      toolName: json['tool_name'] as String,
      description: json['description'] as String? ?? '',
      args: rawArgs is Map<String, dynamic>
          ? Map<String, dynamic>.from(rawArgs)
          : rawArgs is Map
              ? rawArgs.map((k, v) => MapEntry(k.toString(), v))
              : const {},
      expiresAt: rawExpires != null ? DateTime.tryParse(rawExpires) : null,
      decision:
          rawDecision != null ? PermissionDecision.fromWire(rawDecision) : null,
      status: PermissionStatus.fromWire(json['status'] as String?),
    );
  }

  Map<String, dynamic> toJson() => {
        'request_id': requestId,
        'call_id': callId,
        'tool_name': toolName,
        'description': description,
        'args': args,
        if (expiresAt != null) 'expires_at': expiresAt!.toUtc().toIso8601String(),
        if (decision != null) 'decision': decision!.wireName,
        'status': status.wireName,
      };
}

/// Unified snapshot of an ACP or Antigravity Desktop session.
class SessionItem {
  const SessionItem({
    required this.sessionId,
    required this.source,
    required this.nativeId,
    required this.state,
    required this.title,
    this.cwd,
    required this.updatedAt,
    this.pendingPermissions = const [],
  });

  final String sessionId;
  final SessionSource source;
  final String nativeId;
  final SessionState state;
  final String title;
  final String? cwd;
  final DateTime updatedAt;
  final List<PendingPermission> pendingPermissions;

  factory SessionItem.fromJson(Map<String, dynamic> json) {
    final rawPermissions = json['pending_permissions'] as List<dynamic>? ?? const [];
    final rawUpdated = json['updated_at'] as String?;

    return SessionItem(
      sessionId: json['session_id'] as String,
      source: SessionSource.fromWire(json['source'] as String?),
      nativeId: json['native_id'] as String,
      state: SessionState.fromWire(json['state'] as String?),
      title: json['title'] as String? ?? '',
      cwd: json['cwd'] as String?,
      updatedAt: rawUpdated != null
          ? DateTime.parse(rawUpdated)
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      pendingPermissions: rawPermissions
          .map((item) => PendingPermission.fromJson(
                Map<String, dynamic>.from(item as Map),
              ))
          .toList(growable: false),
    );
  }

  Map<String, dynamic> toJson() => {
        'session_id': sessionId,
        'source': source.wireName,
        'native_id': nativeId,
        'state': state.wireName,
        'title': title,
        'cwd': cwd,
        'updated_at': updatedAt.toUtc().toIso8601String(),
        'pending_permissions':
            pendingPermissions.map((p) => p.toJson()).toList(growable: false),
      };
}

/// Known protocol v1 WebSocket message and event types.
enum ChatEventType {
  authOk('auth_ok'),
  streamDelta('stream_delta'),
  thought('thought'),
  toolCall('tool_call'),
  permissionRequest('permission_request'),
  permissionResponse('permission_response'),
  sessionState('session_state'),
  sessionsSync('sessions_sync'),
  replayReset('replay_reset'),
  replayComplete('replay_complete'),
  error('error'),
  unknown('unknown');

  const ChatEventType(this.wireName);

  final String wireName;

  static ChatEventType fromWire(String? value) {
    for (final type in ChatEventType.values) {
      if (type != ChatEventType.unknown && type.wireName == value) {
        return type;
      }
    }
    return ChatEventType.unknown;
  }
}

/// Parsed server-to-client WebSocket frame (event envelope or control message).
class WsEnvelope {
  const WsEnvelope({
    this.v = AppConfig.protocolVersion,
    required this.seq,
    this.sessionId,
    this.source,
    required this.type,
    required this.eventType,
    this.data = const {},
    this.oldestSeq,
    this.pendingPermissions = const [],
  });

  final int v;
  final int seq;
  final String? sessionId;
  final SessionSource? source;
  final String type;
  final ChatEventType eventType;
  final Map<String, dynamic> data;
  final int? oldestSeq;
  final List<PendingPermission> pendingPermissions;

  factory WsEnvelope.fromJson(Map<String, dynamic> json) {
    final type = json['type'] as String? ?? '';
    final eventType = ChatEventType.fromWire(type);
    final rawData = json['data'];
    final rawPerms = json['pending_permissions'] as List<dynamic>? ?? const [];

    return WsEnvelope(
      v: (json['v'] as num?)?.toInt() ?? AppConfig.protocolVersion,
      seq: (json['seq'] as num?)?.toInt() ?? 0,
      sessionId: json['session_id'] as String?,
      source: SessionSource.tryFromWire(json['source'] as String?),
      type: type,
      eventType: eventType,
      data: rawData is Map
          ? rawData.map((k, v) => MapEntry(k.toString(), v))
          : const {},
      oldestSeq: (json['oldest_seq'] as num?)?.toInt(),
      pendingPermissions: rawPerms
          .map((item) => PendingPermission.fromJson(
                Map<String, dynamic>.from(item as Map),
              ))
          .toList(growable: false),
    );
  }

  /// Converts this wire envelope into a typed [ChatEvent] domain representation.
  ChatEvent toChatEvent() => ChatEvent.fromEnvelope(this);
}

/// Typed domain event derived from a [WsEnvelope].
class ChatEvent {
  const ChatEvent({
    required this.seq,
    required this.type,
    this.sessionId,
    this.source,
    this.data = const {},
    this.text,
    this.callId,
    this.toolName,
    this.toolStatus,
    this.outputPreview,
    this.args,
    this.permission,
    this.requestId,
    this.decision,
    this.permissionStatus,
    this.sessionState,
    this.revision,
    this.sessions,
    this.oldestSeq,
    this.pendingPermissions = const [],
    this.errorCode,
    this.errorMessage,
    this.retryable = false,
  });

  final int seq;
  final ChatEventType type;
  final String? sessionId;
  final SessionSource? source;
  final Map<String, dynamic> data;

  final String? text;
  final String? callId;
  final String? toolName;
  final String? toolStatus;
  final String? outputPreview;
  final Map<String, dynamic>? args;
  final PendingPermission? permission;
  final String? requestId;
  final PermissionDecision? decision;
  final PermissionStatus? permissionStatus;
  final SessionState? sessionState;
  final int? revision;
  final List<SessionItem>? sessions;
  final int? oldestSeq;
  final List<PendingPermission> pendingPermissions;
  final String? errorCode;
  final String? errorMessage;
  final bool retryable;

  factory ChatEvent.fromEnvelope(WsEnvelope envelope) {
    final data = envelope.data;
    switch (envelope.eventType) {
      case ChatEventType.streamDelta:
      case ChatEventType.thought:
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          text: data['text'] as String? ?? '',
        );

      case ChatEventType.toolCall:
        final rawArgs = data['args'];
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          callId: data['call_id'] as String?,
          toolName: data['name'] as String?,
          toolStatus: data['status'] as String?,
          outputPreview: data['output_preview'] as String?,
          args: rawArgs is Map
              ? rawArgs.map((k, v) => MapEntry(k.toString(), v))
              : const {},
        );

      case ChatEventType.permissionRequest:
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          permission: PendingPermission.fromJson(data),
        );

      case ChatEventType.permissionResponse:
        final rawDecision = data['decision'] as String?;
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          requestId: data['request_id'] as String?,
          decision: rawDecision != null
              ? PermissionDecision.fromWire(rawDecision)
              : null,
          permissionStatus: PermissionStatus.fromWire(data['status'] as String?),
        );

      case ChatEventType.sessionState:
        final rawState = data['state'] as String?;
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          sessionState:
              rawState != null ? SessionState.fromWire(rawState) : null,
        );

      case ChatEventType.sessionsSync:
        final rawItems = data['items'] as List<dynamic>? ?? const [];
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          revision: (data['revision'] as num?)?.toInt(),
          sessions: rawItems
              .map((item) => SessionItem.fromJson(
                    Map<String, dynamic>.from(item as Map),
                  ))
              .toList(growable: false),
        );

      case ChatEventType.replayReset:
      case ChatEventType.replayComplete:
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          oldestSeq: envelope.oldestSeq,
          pendingPermissions: envelope.pendingPermissions,
        );

      case ChatEventType.error:
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
          errorCode: data['code'] as String?,
          errorMessage: data['message'] as String?,
          retryable: data['retryable'] as bool? ?? false,
        );

      case ChatEventType.authOk:
      case ChatEventType.unknown:
        return ChatEvent(
          seq: envelope.seq,
          type: envelope.eventType,
          sessionId: envelope.sessionId,
          source: envelope.source,
          data: data,
        );
    }
  }
}
