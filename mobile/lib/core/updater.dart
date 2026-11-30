import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'storage/key_value_store.dart';

/// Detects a newly published APK on the GitHub release and offers to install it.
/// Works for sideloaded builds: Android needs one user tap to approve the install.
class AppUpdater {
  AppUpdater(this.store);
  final KeyValueStore store;
  // Version metadata lives on Sentri's own website, not GitHub.
  static const _api = 'https://sentri.com.ng/releases/latest.json';
  static const _assetKey = 'update.assetid.v1';
  static const _lastCheckKey = 'update.lastcheck.v1';
  static const _skippedKey = 'update.skipped.v1';
  static const bool _freeBuild = bool.fromEnvironment('SENTRI_FREE_BUILD', defaultValue: false);

  Future<Map<String, dynamic>?> check() async {
    try {
      final now = DateTime.now();
      final rawLast = await store.read(_lastCheckKey);
      if (rawLast != null) {
        final last = DateTime.tryParse(rawLast);
        if (last != null && now.difference(last) < const Duration(hours: 6)) return null;
      }
      await store.write(_lastCheckKey, now.toIso8601String());

      final res = await http.get(Uri.parse(_api), headers: {'User-Agent': 'Sentri'}).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final wanted = _freeBuild ? 'sentri-VIC-FREE.apk' : 'sentri-latest.apk';
      final assets = (body['assets'] as List<dynamic>? ?? const <dynamic>[]).whereType<Map<String, dynamic>>();
      Map<String, dynamic>? asset;
      for (final a in assets) {
        if (a['name'] == wanted) {
          asset = a;
          break;
        }
      }
      if (asset == null || asset['browser_download_url'] is! String) return null;
      final id = (asset['id'] ?? '').toString();
      final previous = await store.read(_assetKey);
      await store.write(_assetKey, id);
      if (previous == null || previous == id || await store.read(_skippedKey) == id) return null;
      return {
        'notes': 'A newer Sentri build is available. Install it to keep your protection up to date.',
        'apk': asset['browser_download_url'] as String,
        'id': id,
      };
    } catch (_) {
      // An update check must never break the app.
      debugPrint('update check skipped');
      return null;
    }
  }

  Future<void> skip(String id) async {
    try {
      await store.write(_skippedKey, id);
    } catch (_) {}
  }
}
