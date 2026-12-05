/// Application-wide protocol and networking constants for the Antigravity Remote client.
abstract final class AppConfig {
  /// Wire protocol version expected by the Python bridge.
  static const int protocolVersion = 1;

  /// Default bridge TCP port when omitted from a pairing URI.
  static const int defaultPort = 8787;

  /// Custom URI scheme used by bridge QR pairing payloads.
  static const String pairingScheme = 'antigravity-rc';

  /// Expected URI host/action for pairing links (`antigravity-rc://pair?...`).
  static const String pairingHost = 'pair';

  /// Keep-alive ping interval for WebSocket connections (iPadOS background resilience).
  static const Duration wsPingInterval = Duration(seconds: 15);

  /// Maximum wait for initial `auth_ok` frame after opening a WebSocket.
  static const Duration wsAuthTimeout = Duration(seconds: 5);

  /// Default timeout for REST API calls to the local bridge.
  static const Duration httpTimeout = Duration(seconds: 10);

  /// Key used by [PairingStore] in `SharedPreferences`.
  static const String pairingStorageKey = 'antigravity_rc_pairing_v1';
}
