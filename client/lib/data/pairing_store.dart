import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/config.dart';
import '../domain/models.dart';

/// Persists pairing configuration in `SharedPreferences` without Keychain
/// entitlements so unsigned iPadOS sideloads work reliably.
class PairingStore {
  PairingStore({this._prefs});

  SharedPreferences? _prefs;

  Future<SharedPreferences> _getPrefs() async {
    return _prefs ??= await SharedPreferences.getInstance();
  }

  /// Loads the saved [PairingConfig], or returns `null` if unset or corrupt.
  Future<PairingConfig?> load() async {
    final prefs = await _getPrefs();
    final raw = prefs.getString(AppConfig.pairingStorageKey);
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      return PairingConfig.fromJson(decoded);
    } on FormatException {
      return null;
    }
  }

  /// Saves [config] to local preferences.
  Future<void> save(PairingConfig config) async {
    final prefs = await _getPrefs();
    await prefs.setString(AppConfig.pairingStorageKey, config.toJsonString());
  }

  /// Removes any stored pairing configuration.
  Future<void> clear() async {
    final prefs = await _getPrefs();
    await prefs.remove(AppConfig.pairingStorageKey);
  }
}
