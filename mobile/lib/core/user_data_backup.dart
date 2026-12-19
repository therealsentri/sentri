import 'package:flutter/foundation.dart';

import 'net/api.dart';
import 'storage/key_value_store.dart';

/// v92f: backs up the data that otherwise lives ONLY on the phone — exercise
/// history, awards, avatar, chat themes, settings — to the encrypted Postgres
/// backup on the server. Account, contacts, PINs, chat and the paid plan were
/// already server-side and survive a reinstall on their own.
///
/// Sensitive local keys (session, tokens, device keys, PIN verifiers, crash
/// notebook) are NEVER copied. A reinstall restores the missing preferences
/// from the server; the phone copy wins wherever it already has a value.
class UserDataBackup {
  UserDataBackup({required this.store, required this.api});

  final KeyValueStore store;
  final SentriApi api;
  bool _busy = false;

  static const _denied = ['session', 'token', 'device', 'pin', 'key', 'crash', 'otp', 'password'];

  bool _safe(String k) {
    final l = k.toLowerCase();
    return !_denied.any(l.contains);
  }

  Future<void> sync() async {
    if (_busy) return;
    _busy = true;
    try {
      final local = await store.readAll();
      final snapshot = <String, String>{
        for (final e in local.entries)
          if (_safe(e.key) && e.value.length <= 200000) e.key: e.value,
      };

      final remote = await api.fetchUserData();
      final saved = remote?['data'];
      if (saved is Map) {
        for (final e in saved.entries) {
          if (e.key is! String || e.value is! String) continue;
          if (_safe(e.key) && !snapshot.containsKey(e.key)) {
            await store.write(e.key, e.value);
            snapshot[e.key] = e.value;
          }
        }
      }

      await api.saveUserData(snapshot, DateTime.now());
    } catch (e) {
      // A failed backup is silent: it is retried on the next app open or the
      // next time the phone comes back online.
      debugPrint('user data backup skipped: $e');
    } finally {
      _busy = false;
    }
  }
}
