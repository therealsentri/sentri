import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'storage/key_value_store.dart';

/// The crash notebook. Every uncaught Flutter or Dart error is written here
/// with a timestamp and the error's own words, newest first, kept on the
/// phone. When the app next starts, the last crash is waiting — so a crash
/// that "just happens" can be named and fixed even with no cable attached.
///
/// Nothing here can throw into the error path: a failure to record a crash is
/// silently dropped, because the crash itself is already in progress.
class CrashLog {
  CrashLog._();
  static const _key = 'crash.log.v1';
  static const _max = 8;
  static KeyValueStore? _store;
  static bool _installed = false;

  /// Called once at startup, BEFORE anything that can fail. [store] is the
  /// same secure storage the session uses.
  static void install(KeyValueStore store) {
    _store = store;
    if (_installed) return;
    _installed = true;
    FlutterError.onError = (details) {
      // A TLS handshake that was cut, a socket that timed out or a map tile that
      // could not be fetched is a NETWORK CONDITION, not a crash. Recording it
      // as one produced the "Sentri crash report: Handshake Exception / Connection
      // terminated during handshake" message that looked like the app had died.
      // It is still logged for the debugger; it just never reaches the notebook.
      if (!_networkNoise(details.exceptionAsString())) {
        _record('Flutter', details.exceptionAsString(), details.stack);
      }
      FlutterError.presentError(details);
    };
    PlatformDispatcher.instance.onError = (e, st) {
      if (!_networkNoise(e.toString())) _record('Uncaught', e.toString(), st);
      return true; // handled: keep the app alive
    };
  }

  /// Records any uncaught error from the main zone. The startup zone handler
  /// calls this: without it, an uncaught async error (the classic crash that
  /// kills the app moments after open) left NO trace in the notebook, because
  /// zone errors never reach PlatformDispatcher.onError.
  static void record(String message, StackTrace? st) {
    if (_networkNoise(message)) return;
    _record('Uncaught', message, st);
  }

  /// True for transient connection problems that must never be reported as a
  /// crash. Checked by wording as well as type: Flutter wraps socket errors in
  /// framework exceptions whose runtime type is not the original exception.
  static bool _networkNoise(String s) {
    final l = s.toLowerCase();
    return l.contains('handshakeexception') ||
        l.contains('handshake exception') ||
        l.contains('connection terminated during handshake') ||
        l.contains('socketexception') ||
        l.contains('clientexception') ||
        l.contains('timeoutexception') ||
        l.contains('failed host lookup') ||
        l.contains('network is unreachable') ||
        l.contains('connection reset') ||
        l.contains('connection refused') ||
        l.contains('tls') && l.contains('error');
  }

  /// The most recent crash, if the previous run ended in one. Clears the entry
  /// only when asked: a report read while an alert is on screen (where the
  /// dialog must not appear) must still be there for the next open.
  static Future<String?> takeLastCrash({bool clear = true}) async {
    try {
      final store = _store;
      if (store == null) return null;
      final raw = await store.read(_key);
      if (raw == null || raw.isEmpty) return null;
      final list = (jsonDecode(raw) as List).cast<String>();
      if (clear) await store.write(_key, jsonEncode(<String>[]));
      return list.isEmpty ? null : list.first;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _record(String kind, String message, StackTrace? st) async {
    // Never throw from the notebook, even when asked during the crash itself.
    try {
      debugPrint('$kind error: $message');
      final store = _store;
      if (store == null) return;
      final raw = await store.read(_key);
      final list = raw == null || raw.isEmpty ? <String>[] : (jsonDecode(raw) as List).cast<String>();
      final when = DateTime.now().toIso8601String();
      final first = st == null ? '' : st.toString().split('\n').take(6).join(' | ');
      list.insert(0, '$when [$kind] $message ${first.isEmpty ? '' : '-- $first'}');
      while (list.length > _max) {
        list.removeLast();
      }
      await store.write(_key, jsonEncode(list));
    } catch (_) {
      // Never let the notebook become the crash.
    }
  }
}
