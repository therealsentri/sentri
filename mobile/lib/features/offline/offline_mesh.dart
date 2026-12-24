import 'dart:async';

import 'package:flutter/foundation.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// The offline messaging system. Owns the outbox, peer list, acknowledgements
/// and store-and-forward relaying. Each transport is replaceable and optional:
/// if one is unavailable the others still work, and nothing pretends to have
/// delivered a message that never left the phone.
///
/// Satellite mode (v82) is honestly gated: it works through a paired gateway
/// (a MeshSat-style Iridium node), and until one is attached nothing is
/// claimed - the messages simply wait in the queue (see [satelliteStatus]).
class OfflineMesh extends ChangeNotifier {
  OfflineMesh({
    required this.store,
    required this.deviceName,
    this.selfPhoneHash = '',
    List<OfflineTransport>? transports,
    this.maxHops = 7,
    this.onIncomingMessage,
  }) : _transports = transports ?? const <OfflineTransport>[];

  final OfflineMessageStore store;
  final String deviceName;

  /// v86: hash of this phone's number, stamped on every outgoing mesh message
  /// so the receiving phone can route it into the right CONTACT's chat.
  final String selfPhoneHash;
  final int maxHops;

  /// Called with every message that arrives over any transport, so the shell can
  /// post a notification the way other messaging apps do when the app is not open.
  /// v89: ONLY for messages addressed to THIS phone — a transit phone carrying
  /// a stranger's message says nothing and notifies nobody.
  void Function(OfflineMessage message)? onIncomingMessage;

  /// v89: fires when a mesh ACK genuinely travels back over the chain and
  /// reaches this phone — the honest moment a chat bubble turns ✓✓ (nearby).
  /// The argument is the id the sender put on the message (the chat outbox id).
  void Function(String messageId)? onDelivered;
  List<OfflineTransport> _transports; // replaceable at runtime (tests, settings)
  final List<OfflineMessage> messages = <OfflineMessage>[];
  final List<String> peers = <String>[];
  final Set<String> _seen = <String>{};
  bool _started = false;

  /// Shown next to the transport controls. No fake: satellite mode is real
  /// once a gateway is paired (a MeshSat-style Iridium node), and until then
  /// the queue holds the messages without claiming anything left the phone.
  String get satelliteStatus =>
      'Satellite mode needs a paired satellite gateway (for example a MeshSat node using Iridium SBD). Messages wait in the queue and are never marked sent until the gateway accepts them. Without a gateway it is Not supported on this phone.';

  bool get started => _started;
  bool get hasTransport => _transports.any((t) => t.isAvailable);
  String get transportLabel => _transports.where((t) => t.isAvailable).map((t) => t.name).join(' + ');
  List<OfflineMessage> get pending => messages.where((m) => !m.settled && !m.isAck).toList();

  /// v85: per-rail truth, for the screen. A rail that is not up says exactly
  /// WHY (permission denied, Bluetooth off, no hotspot, no node paired) —
  /// this is how "offline messaging does not work" turns into something the
  /// person can actually fix in two taps.
  List<String> get diagnostics {
    final out = <String>[];
    for (final t in _transports) {
      if (t is UnavailableTransport) continue;
      out.add(t.isAvailable ? '● ${t.name} — up' : '○ ${t.name} — ${t.statusNote}');
    }
    return out;
  }

  /// Restart after the person fixes something (granted a permission, turned
  /// Bluetooth on, opened the hotspot). Same honest path as the first start.
  Future<void> restart() async {
    await stop();
    await start();
  }

  /// Conversations, newest message first. Every device is its own chat; the
  /// open thread is where an emergency broadcast is written.
  List<String> get threads {
    final seen = <String>{};
    final out = <String>[];
    for (final m in messages) {
      if (m.isAck || m.origin != null) continue;
      final t = m.thread.isEmpty ? 'broadcast' : m.thread;
      if (seen.add(t)) out.add(t);
    }
    return out;
  }

  List<OfflineMessage> messagesIn(String thread) {
    final list = messages.where((m) => !m.isAck && m.origin == null && (m.thread.isEmpty ? 'broadcast' : m.thread) == thread).toList();
    list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return list;
  }

  String lastIn(String thread) {
    final list = messagesIn(thread);
    return list.isEmpty ? '' : list.last.body;
  }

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
  Future<OfflineMessage> send(
    String body, {
    String kind = 'text',
    String recipient = '',
    String thread = 'broadcast',
    String recipientPhoneHash = '',
  }) async {
    final m = OfflineMessage(
      id: '${deviceName}-${DateTime.now().microsecondsSinceEpoch}',
      body: body.trim(),
      createdAt: DateTime.now(),
      kind: kind,
      sender: deviceName,
      recipient: recipient,
      thread: thread,
      senderPhoneHash: selfPhoneHash.isEmpty ? null : selfPhoneHash,
      recipientPhoneHash: recipientPhoneHash.isEmpty ? null : recipientPhoneHash,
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

  /// v85: sends a text straight to ONE nearby device (used by the chat with
  /// emergency contacts). True only when the mesh genuinely accepted it —
  /// the honest counterpart of a server handover.
  /// v89: the message now carries the RECIPIENT's phone hash, so every phone
  /// in the chain can route it — and phones between here and there carry it
  /// SILENTLY (no notification, no ack) until it truly reaches the person.
  Future<bool> sendDirect(String deviceName, {required String body, String? messageId, String? recipientPhoneHash}) async {
    final text = body.trim();
    if (text.isEmpty) return false;
    final m = OfflineMessage(
      id: messageId ?? '${deviceName.hashCode.abs()}-${DateTime.now().millisecondsSinceEpoch}',
      body: text,
      createdAt: DateTime.now(),
      kind: 'text',
      sender: this.deviceName, // receivers see MY name and route it into my thread
      recipient: deviceName,
      thread: deviceName,
      senderPhoneHash: selfPhoneHash.isEmpty ? null : selfPhoneHash,
      recipientPhoneHash: (recipientPhoneHash == null || recipientPhoneHash.isEmpty) ? null : recipientPhoneHash,
    );
    bool ok = false;
    for (final t in _transports) {
      if (!t.isAvailable) continue;
      try {
        if (await t.send(m)) {
          ok = true;
          break;
        }
      } catch (e) {
        debugPrint('offline direct send failed on ${t.name}: $e');
      }
    }
    return ok;
  }

  void _update(OfflineMessage old, OfflineMessage next) {
    final i = messages.indexWhere((m) => m.id == old.id);
    if (i < 0) return;
    // A nearby device can acknowledge before the send call returns. Do not let
    // that late "sent" confirmation overwrite a real "delivered" receipt.
    if (next.status == OfflineDelivery.sent && messages[i].status == OfflineDelivery.delivered) return;
    messages[i] = next;
    notifyListeners();
    unawaited(_persist());
  }

  /// Is this message addressed to THIS phone? v89: either the recipient's
  /// phone hash matches mine, or it names this device, or it is a broadcast
  /// (no recipient) — which is how emergency alerts travel.
  ///
  /// When the message CARRIES a recipient hash, the hash decides — the name
  /// field is display text and two phones could share a similar name. Only a
  /// legacy (v85, hashless) directed message falls back to name matching.
  bool _isForMe(OfflineMessage m) {
    if (m.recipient.isEmpty) return true; // broadcast: everyone's business
    final rh = m.recipientPhoneHash;
    if (rh != null && rh.isNotEmpty) return selfPhoneHash.isNotEmpty && rh == selfPhoneHash;
    return m.recipient == deviceName;
  }

  Future<void> _received(OfflineMessage wire) async {
    // A relayed copy carries a new id but the same origin: one message must
    // only be acknowledged and relayed once, however many phones pass it on.
    final key = wire.origin ?? wire.id;
    if (_seen.contains(key)) return;
    _seen.add(key);
    _seen.add(wire.id);

    // ---- acks resolve by the OUTBOX first (legacy broadcast acks carry no
    // routing hash at all — equality against MY outbox ids is the only truth).
    if (wire.isAck) {
      final i = messages.indexWhere((m) => m.id == wire.recipient);
      if (i >= 0) {
        final m = messages[i];
        messages[i] = m.copyWith(status: OfflineDelivery.delivered, ackAt: DateTime.now());
        notifyListeners();
        unawaited(_persist());
      }
      final rh = wire.recipientPhoneHash;
      final mine = rh == null || rh.isEmpty || rh == selfPhoneHash;
      if (mine && wire.recipient.isNotEmpty) {
        // v89: the chat learns the honest ✓✓ — bubble flips to delivered.
        onDelivered?.call(wire.recipient);
      } else if (rh != null && rh.isNotEmpty && rh != selfPhoneHash && wire.hops < maxHops) {
        // A routable ack for someone else on the chain: pass it on SILENTLY.
        final relay = OfflineMessage(
          id: '${wire.id}-h${wire.hops + 1}',
          body: wire.body,
          createdAt: wire.createdAt,
          kind: wire.kind,
          sender: wire.sender,
          recipient: wire.recipient,
          thread: wire.thread.isEmpty ? (wire.sender.isEmpty ? 'broadcast' : wire.sender) : wire.thread,
          origin: key,
          status: OfflineDelivery.relayed,
          hops: wire.hops + 1,
          senderPhoneHash: wire.senderPhoneHash,
          recipientPhoneHash: wire.recipientPhoneHash,
        );
        messages.insert(0, relay);
        _seen.add(relay.id);
        unawaited(_persist());
        unawaited(_trySend(relay));
      }
      return;
    }

    final forMe = _isForMe(wire);

    // ---- transit: carry the chain silently ----
    if (!forMe) {
      if (wire.hops < maxHops) {
        final relay = OfflineMessage(
          id: '${wire.id}-h${wire.hops + 1}',
          body: wire.body,
          createdAt: wire.createdAt,
          kind: wire.kind,
          sender: wire.sender,
          recipient: wire.recipient,
          thread: wire.thread.isEmpty ? (wire.sender.isEmpty ? 'broadcast' : wire.sender) : wire.thread,
          origin: key,
          status: OfflineDelivery.relayed,
          hops: wire.hops + 1,
          // v89: the routing hashes ride every hop, or the chain breaks.
          senderPhoneHash: wire.senderPhoneHash,
          recipientPhoneHash: wire.recipientPhoneHash,
        );
        messages.insert(0, relay);
        _seen.add(relay.id);
        unawaited(_persist());
        notifyListeners();
        unawaited(_trySend(relay));
      }
      return; // transit phones never notify and never ack
    }

    // ---- addressed to me ----
    // Every addressed message — including `kind == 'sos'` — is handed to the
    // shell, acknowledged with a routed ack, and (for a broadcast SOS) relayed
    // on up to maxHops so the alarm spreads beyond direct Bluetooth/Wi-Fi reach.
    onIncomingMessage?.call(wire);
    // The FINAL recipient acknowledges — and the ack is ROUTED BACK to the
    // sender's own phone hash, so it can cross the same chain in reverse.
    // It names the ORIGINAL id (the relay hop's own id is transport noise).
    await send('', kind: 'ack', recipient: key, recipientPhoneHash: wire.senderPhoneHash ?? '');
    // An emergency broadcast is EVERYONE'S business: it also fans onward so
    // phones beyond direct range hear the alarm (legacy v81 behaviour).
    if (wire.recipient.isEmpty && wire.hops < maxHops) {
      final relay = OfflineMessage(
        id: '${wire.id}-h${wire.hops + 1}',
        body: wire.body,
        createdAt: wire.createdAt,
        kind: wire.kind,
        sender: wire.sender,
        recipient: wire.recipient,
        thread: wire.thread.isEmpty ? (wire.sender.isEmpty ? 'broadcast' : wire.sender) : wire.thread,
        origin: key,
        status: OfflineDelivery.relayed,
        hops: wire.hops + 1,
        senderPhoneHash: wire.senderPhoneHash,
        recipientPhoneHash: wire.recipientPhoneHash,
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
      if (m.isAck) continue;
      if (m.status == OfflineDelivery.sent || m.status == OfflineDelivery.delivered) continue;
      // Directed relays keep trying — the chain may connect later. Broadcast
      // relays fire ONCE (an SOS must not be shouted by every phone forever).
      if (m.status == OfflineDelivery.relayed && m.recipient.isEmpty) continue;
      await _trySend(m);
    }
  }

  Future<void> _persist() async {
    final copy = List<OfflineMessage>.from(messages.take(100));
    await store.save(copy);
  }
}
