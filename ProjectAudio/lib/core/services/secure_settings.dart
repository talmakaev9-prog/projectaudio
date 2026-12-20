/// Secrets kept in the platform keystore (Android Keystore / iOS Keychain):
/// the Radiko proxy key and the optional SoundCloud OAuth token.
///
/// Values are read once at start-up into an in-memory cache so synchronous
/// callers (URL builders handed to the player) never wait on the keystore.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'prefs_service.dart';

/// Minimal key/value backend so tests can swap the platform keystore out.
abstract class SecureStore {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

class FlutterSecureStore implements SecureStore {
  FlutterSecureStore([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String? value) => value == null
      ? _storage.delete(key: key)
      : _storage.write(key: key, value: value);
}

/// In-memory backend for tests and unsupported platforms.
class MemorySecureStore implements SecureStore {
  MemorySecureStore([Map<String, String>? initial]) : _map = {...?initial};
  final Map<String, String> _map;

  @override
  Future<String?> read(String key) async => _map[key];

  @override
  Future<void> write(String key, String? value) async =>
      value == null ? _map.remove(key) : _map[key] = value;
}

class SecureSettings {
  SecureSettings._(this._store, this._cache);

  static const kRadikoProxyKey = 'radiko_proxy_key';
  static const kSoundcloudAuthToken = 'soundcloud_auth_token';
  static const _keys = [kRadikoProxyKey, kSoundcloudAuthToken];

  final SecureStore _store;
  final Map<String, String> _cache;

  /// Loads every secret into memory. When [prefs] still holds a plaintext
  /// proxy key from an older build, it is moved into the keystore and
  /// removed from shared_preferences.
  static Future<SecureSettings> load({
    SecureStore? store,
    PrefsService? prefs,
  }) async {
    final s = store ?? FlutterSecureStore();
    final cache = <String, String>{};
    for (final k in _keys) {
      try {
        final v = await s.read(k);
        if (v != null && v.isNotEmpty) cache[k] = v;
      } catch (_) {
        // A corrupted keystore entry must not stop the app from starting;
        // the user can re-enter the value in Settings.
      }
    }
    final settings = SecureSettings._(s, cache);

    final legacy = prefs?.getString(PrefsService.kRadikoProxyKey);
    if (legacy != null && legacy.isNotEmpty) {
      if (settings.radikoProxyKey.isEmpty) {
        await settings.setRadikoProxyKey(legacy);
      }
      await prefs!.remove(PrefsService.kRadikoProxyKey);
    }
    return settings;
  }

  /// Synchronous in-memory instance (widget tests, previews).
  factory SecureSettings.inMemory([Map<String, String>? initial]) =>
      SecureSettings._(MemorySecureStore(initial), {...?initial});

  String get radikoProxyKey => _cache[kRadikoProxyKey] ?? '';
  Future<void> setRadikoProxyKey(String value) =>
      _set(kRadikoProxyKey, value.trim());

  String get soundcloudAuthToken => _cache[kSoundcloudAuthToken] ?? '';
  Future<void> setSoundcloudAuthToken(String value) =>
      _set(kSoundcloudAuthToken, value.trim());

  Future<void> _set(String key, String value) async {
    if (value.isEmpty) {
      _cache.remove(key);
      await _store.write(key, null);
    } else {
      _cache[key] = value;
      await _store.write(key, value);
    }
  }
}
