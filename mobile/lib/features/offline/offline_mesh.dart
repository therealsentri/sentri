import 'dart:async';

import 'package:flutter/foundation.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// The offline messaging system. Owns the outbox, peer list, acknowledgements
/// and store-and-forward relaying. Each transport is replaceable and optional:
/// if one is unavailable the others still work, and nothing pretends to have
/// delivered a message that never left the phone.
///
/// Satellite is deliberately NOT claimed: it needs satellite hardware and a
/// provider account. The UI says so plainly (see [satelliteStatus]).
class OfflineMesh extends ChangeNotifier {
  OfflineMesh({
    required this.store,
    required this.deviceName,
    List<OfflineTransport>? transports,
    this.maxHops = 4,
  }) : _transports = transports ?? const <OfflineTransport>[];

  final OfflineMessageStore store;
  final String deviceName;
  final int maxHops;
  List<OfflineTransport> _transports; // replaceable at runtime (tests, settings)
  final List<OfflineMessage> messages = <OfflineMessage>[];
  final List<String> peers = <String>[];
  final Set<String> _seen = <String>{};
  bool _started = false;

  /// Shown next to the transport controls. No fake: satellite is only ever
  /// available once a real provider integration supplies a transport.
  String get satelliteStatus =>
      'Satellite messaging needs satellite hardware and a provider account. Not supported on this phone.';

  bool get started => _started;
  bool get hasTransport => _transports.any((t) => t.isAvailable);
  String get transportLabel => _transports.where((t) => t.isAvailable).map((t) => t.name).join(' + ');
  List<OfflineMessage> get pending => messages.where((m) => !m.settled && !m.isAck).toList();

  Future<void> start() async {
    if (_started) return;
    _started = true;
    final saved = await store.load();
    messages
      ..clear()
      ..addAll(saved);
    _seen
      ..clear()
      ..addAll(saved.map((m) => m.id));
    for (final t in _transports) {
      // One transport refusing to start (missing plugin, denied permission)
      // must never take the whole messaging system down with it.
      try {
        await t.start(
          deviceName: deviceName,
          onMessage: (msg) => unawaited(_received(msg)),
          onDeviceFound: _found,
          onDeviceLost: _lost,
        );
      } catch (e) {
        debugPrint('offline transport ${t.name} did not start: $e');
      }
    }
    notifyListeners();
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    for (final t in _transports) {
      try {
        await t.stop();
      } catch (_) {}
    }
    peers.clear();
    notifyListeners();
  }

  void replaceTransports(List<OfflineTransport> transports) => _transports = transports;

  void _found(String name) {
    if (name.isEmpty || peers.contains(name)) return;
    peers.add(name);
    notifyListeners();
    unawaited(_flush()); // a returning device gets the messages waiting for it
  }

  void _lost(String name) {
    if (peers.remove(name)) notifyListeners();
  }

  /// Creates a message, remembers it, and tries every transport in order.
  Future<OfflineMessage> send(String body, {String kind = 'text', String recipient = ''}) async {
    final m = OfflineMessage(
      id: '${deviceName}-${DateTime.now().microsecondsSinceEpoch}',
      body: body.trim(),
      createdAt: DateTime.now(),
      kind: kind,
      sender: deviceName,
      recipient: recipient,
    );
    messages.insert(0, m);
    _seen.add(m.id);
    await _persist();
    notifyListeners();
    await _trySend(m);
    return m;
  }

  Future<void> _trySend(OfflineMessage m) async {
    for (final t in _transports) {
      if (!t.isAvailable) continue;
      bool ok = false;
      try {
        ok = await t.send(m);
      } catch (e) {
        debugPrint('offline send failed on ${t.name}: $e');
      }
      if (ok) {
        _update(m, m.copyWith(status: OfflineDelivery.sent));
        return;
      }
    }
    // Nothing left the phone: it stays honestly queued for the next attempt.
  }

  void _update(OfflineMessage old, OfflineMessage next) {
    final i = messages.indexWhere((m) => m.id == old.id);
    if (i < 0) return;
    // A nearby device can acknowledge before the send call returns. Do not let
    // that late "sent" confirmation overwrite a real "delivered" receipt.
    if (next.status == OfflineDelivery.sent && messages[i].status != OfflineDelivery.queued) return;
    messages[i] = next;
    notifyListeners();
    unawaited(_persist());
  }

  Future<void> _received(OfflineMessage wire) async {
    // A relayed copy carries a new id but the same origin: one message must
    // only be acknowledged and relayed once, however many phones pass it on.
    final key = wire.origin ?? wire.id;
    if (_seen.contains(key)) return;
    _seen.add(key);
    _seen.add(wire.id);
    if (wire.isAck) {
      final i = messages.indexWhere((m) => m.id == wire.recipient);
      if (i >= 0) {
        final m = messages[i];
        messages[i] = m.copyWith(status: OfflineDelivery.delivered, ackAt: DateTime.now());
        notifyListeners();
        unawaited(_persist());
      }
      return;
    }
    // An incoming message is always acknowledged, so the sender knows it
    // actually arrived rather than guessing from a missing error.
    await send('', kind: 'ack', recipient: wire.id);
    if (wire.hops < maxHops) {
      final relay = OfflineMessage(
        id: '${wire.id}-h${wire.hops + 1}',
        body: wire.body,
        createdAt: wire.createdAt,
        kind: wire.kind,
        sender: wire.sender,
        recipient: wire.recipient,
        origin: key,
        status: OfflineDelivery.relayed,
        hops: wire.hops + 1,
      );
      messages.insert(0, relay);
      _seen.add(relay.id);
      unawaited(_persist());
      notifyListeners();
      unawaited(_trySend(relay));
    }
  }

  /// Retries everything still queued. Called on reconnect and when a device
  /// comes into range — delivery after reconnection without a server.
  Future<void> retryPending() => _flush();

  Future<void> _flush() async {
    for (final m in List<OfflineMessage>.from(messages)) {
      if (m.settled || m.isAck) continue;
      if (m.status == OfflineDelivery.sent) continue; // already handed over, waiting for an ack
      await _trySend(m);
    }
  }

  Future<void> _persist() async {
    final copy = List<OfflineMessage>.from(messages.take(100));
    await store.save(copy);
  }
}
