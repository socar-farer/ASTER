import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where API keys live.
///
/// Keys are never written to SQLite: [ProviderProfile.secretRef] is only a
/// pointer. That keeps `aster.db` — and any backup the user shares — free of
/// credentials, which is the one privacy promise that must hold even when every
/// other switch is on.
abstract class SecretStore {
  Future<String?> read(String ref);

  Future<void> write(String ref, String value);

  Future<void> delete(String ref);

  Future<Set<String>> refs();
}

class FlutterSecretStore implements SecretStore {
  FlutterSecretStore({FlutterSecureStorage? storage, this.prefix = 'aster.secret.'})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
            );

  final FlutterSecureStorage _storage;
  final String prefix;

  @override
  Future<String?> read(String ref) => _storage.read(key: '$prefix$ref');

  @override
  Future<void> write(String ref, String value) => _storage.write(key: '$prefix$ref', value: value);

  @override
  Future<void> delete(String ref) => _storage.delete(key: '$prefix$ref');

  @override
  Future<Set<String>> refs() async {
    final Map<String, String> all = await _storage.readAll();
    return <String>{
      for (final String k in all.keys)
        if (k.startsWith(prefix)) k.substring(prefix.length),
    };
  }
}

/// Test double; also used on platforms without a keychain.
class MemorySecretStore implements SecretStore {
  MemorySecretStore([Map<String, String>? initial]) : _values = <String, String>{...?initial};

  final Map<String, String> _values;

  @override
  Future<String?> read(String ref) async => _values[ref];

  @override
  Future<void> write(String ref, String value) async {
    _values[ref] = value;
  }

  @override
  Future<void> delete(String ref) async {
    _values.remove(ref);
  }

  @override
  Future<Set<String>> refs() async => _values.keys.toSet();
}
