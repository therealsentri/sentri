import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/net/api.dart';
import '../../core/storage/key_value_store.dart';

/// What the message bar and the Messages screen show. Refreshed when the app opens, when a push
/// arrives, and when the person pulls to refresh.
class InboxController extends ChangeNotifier {
  InboxController(this.api, {this.onOver, this.onUrgent, this.onNew, this.store});
  final SentriApi api;

  /// Alerts already received are kept on the phone, so the Messages screen still
  /// works with no data. A live emergency that was missed while offline rings as
  /// soon as the connection returns and the server is reconciled.
  final KeyValueStore? store;
  static const _cacheKey = 'inbox.cache.v1';

  Future<void> restore() async {
    final s = store;
    if (s == null) return;
    try {
      final raw = await s.read(_cacheKey);
      if (raw == null) return;
      _data = InboxList.fromJson(jsonDecode(raw) as Map<String, dynamic>);
      _seen.addAll(_data.items.map((e) => e.id));
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _cache() async {
    final s = store;
    if (s == null) return;
    try {
      await s.write(_cacheKey, jsonEncode(_data.toJson()));
    } catch (_) {}
  }

  /// Called for an urgent alert that is no longer waiting for anyone (answered or ended), so its
  /// ringing notification can be removed.
  final Future<void> Function(String inboxId)? onOver;

  /// Called once for a live emergency that is still waiting for someone, so a phone that was offline or locked
  /// when the push was due still rings the moment it is back online and the app reconciles with the server.
  final Future<void> Function(InboxEntry e)? onUrgent;

  /// Called for each newly arrived inbox item (battery, alert, share, health)
  /// so it shows on the phone immediately, not only when the app is opened.
  final Future<void> Function(InboxEntry e)? onNew;
  final Set<String> _rung = {};
  final Set<String> _seen = {};

  InboxList _data = const InboxList();
  bool loading = false;
  bool failed = false;

  /// True when the last refresh failed because this phone's session is no longer valid (401).
  /// The screen then asks the person to sign in again instead of blaming the connection.
  bool failedAuth = false;

  InboxList get data => _data;
  int get unread => _data.unread + _data.invites.length;

  /// The newest unread alert that needs action, for the bar on the home screen.
  InboxEntry? get headline {
    final unread = _data.items.where((i) => !i.read && !i.isShare && i.kind != 'test').toList();
    final urgent = unread.where((i) => i.urgent && i.live).toList();
    return urgent.isNotEmpty ? urgent.first : (unread.isNotEmpty ? unread.first : null);
  }

  Future<void> refresh() async {
    loading = true;
    notifyListeners();
    try {
      _data = await api.inbox();
      failed = false;
      failedAuth = false;
      unawaited(_cache());
      for (final e in _data.items) {
        if (_seen.add(e.id) && DateTime.now().difference(e.at) <= const Duration(minutes: 2) && e.kind != 'test') {
          unawaited(onNew?.call(e));
        }
        if (e.urgent && e.state != 'active') unawaited(onOver?.call(e.id));
        // Only recent, still-unanswered emergencies ring again; the push may already have rung this phone.
        if (e.urgent && e.live && e.state == 'active' && !e.read && DateTime.now().difference(e.at) < const Duration(minutes: 30) && _rung.add(e.id)) {
          unawaited(onUrgent?.call(e));
        }
      }
    } catch (e) {
      failed = true;
      failedAuth = e is ApiHttpError && e.status == 401;
    }
    loading = false;
    notifyListeners();
  }

  Future<void> decide(InboxInvite i, {required bool accept}) async {
    try {
      await api.decideInvite(i.contactId, accept: accept);
    } catch (_) {}
    await refresh();
  }
}
