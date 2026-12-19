import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Small async key-value interface so storage can be swapped (secure storage in the app, memory in tests).
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);

  /// Everything on this phone, for the encrypted cloud backup. The default is
  /// empty so simple fakes in tests keep working; real stores override it.
  Future<Map<String, String>> readAll() async => const <String, String>{};
}

/// Android Keystore / iOS Keychain backed. Holds tokens, PIN verifiers, contacts and device keys.
class SecureKeyValueStore implements KeyValueStore {
  SecureKeyValueStore()
      : _s = const FlutterSecureStorage(
          aOptions: AndroidOptions(encryptedSharedPreferences: true),
          iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
        );
  final FlutterSecureStorage _s;

  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
  @override
  Future<Map<String, String>> readAll() async => _s.readAll();
}

class MemoryKeyValueStore implements KeyValueStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
  @override
  Future<Map<String, String>> readAll() async => Map<String, String>.from(data);
}
