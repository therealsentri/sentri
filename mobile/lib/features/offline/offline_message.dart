import 'dart:convert';

import '../../core/storage/key_value_store.dart';

/// How far an offline message has got. Only the phone knows these states — no
/// server is involved in a message that never had a data connection.
enum OfflineDelivery { queued, sent, delivered, relayed, failed }

/// A message that travels from phone to phone with no internet: over Nearby
/// (Bluetooth / Wi-Fi Direct) by default, and by SMS for an emergency alert.
///
/// The wire form is plain JSON so a test can stand in for a second device, and
/// so an older app simply ignores a message it does not understand.
class OfflineMessage {
  const OfflineMessage({
    required this.id,
    required this.body,
    required this.createdAt,
    this.kind = 'text',
    this.sender = '',
    this.recipient = '',

    /// The conversation this message belongs to. An empty/omitted value is the
    /// open broadcast thread used by an emergency alert.
    this.thread = 'broadcast',
    this.origin,
    this.status = OfflineDelivery.queued,
    this.hops = 0,
    this.ackAt,

    /// v86: hash of the SENDER's phone number (16 hex chars, FNV-1a over the
    /// normalised E.164 digits). This is how a mesh message is tied to the
    /// CONTACT it came from — the chat list shows people, not device names.
    /// A hash, not the number itself: a passer-by sniffing Bluetooth learns
    /// nothing. Null on older relays; those show as unverifiable nearby.
    this.senderPhoneHash,

    /// v89: hash of the RECIPIENT's phone number. This is what makes the mesh
    /// a true social relay: every phone in the chain can tell whether the
    /// message is FOR IT (my hash matches → open, answer, ack) or merely IN
    /// TRANSIT (relay it onward, say nothing, notify nobody).
    this.recipientPhoneHash,
  });

  final String id;
  final String body;
  final DateTime createdAt;

  /// 'text' | 'sos' | 'ack'. An ack names the message it confirms in [recipient].
  final String kind;
  final String sender;
  final String recipient;
  final String thread;

  /// The id of the message this one is relaying. Null for an original message.
  /// Relays get their own id so a relay can never overwrite the original's
  /// delivery status; [origin] is what deduplicates them across the mesh.
  final String? origin;
  final OfflineDelivery status;
  final int hops;
  final DateTime? ackAt;
  final String? senderPhoneHash;
  final String? recipientPhoneHash;

  bool get isAck => kind == 'ack';
  bool get isEmergency => kind == 'sos';
  bool get settled => status == OfflineDelivery.delivered || status == OfflineDelivery.relayed;

  OfflineMessage copyWith({
    OfflineDelivery? status,
    int? hops,
    DateTime? ackAt,
  }) =>
      OfflineMessage(
        id: id,
        body: body,
        createdAt: createdAt,
        kind: kind,
        sender: sender,
        recipient: recipient,
        thread: thread,
        origin: origin,
        status: status ?? this.status,
        hops: hops ?? this.hops,
        ackAt: ackAt ?? this.ackAt,
        // v89: the routing hashes must survive status updates (a bug where the
        // sender hash was lost on rebinding is exactly what this fixes).
        senderPhoneHash: senderPhoneHash,
        recipientPhoneHash: recipientPhoneHash,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'body': body,
        'createdAt': createdAt.toIso8601String(),
        'kind': kind,
        'sender': sender,
        'recipient': recipient,
        'thread': thread,
        if (origin != null) 'origin': origin,
        'status': status.name,
        'hops': hops,
        if (ackAt != null) 'ackAt': ackAt!.toIso8601String(),
        if (senderPhoneHash != null) 'ph': senderPhoneHash,
        if (recipientPhoneHash != null) 'rh': recipientPhoneHash,
      };

  factory OfflineMessage.fromJson(Map<String, dynamic> j) => OfflineMessage(
        id: j['id'] as String,
        body: j['body'] as String? ?? '',
        createdAt: DateTime.tryParse(j['createdAt'] as String? ?? '') ?? DateTime.now(),
        kind: j['kind'] as String? ?? 'text',
        sender: j['sender'] as String? ?? '',
        recipient: j['recipient'] as String? ?? '',
        thread: j['thread'] as String? ?? 'broadcast',
        origin: j['origin'] as String?,
        status: OfflineDelivery.values.firstWhere(
          (s) => s.name == j['status'],
          orElse: () => OfflineDelivery.queued,
        ),
        hops: (j['hops'] as num?)?.toInt() ?? 0,
        ackAt: j['ackAt'] == null ? null : DateTime.tryParse(j['ackAt'] as String),
        senderPhoneHash: j['ph'] as String?,
        recipientPhoneHash: j['rh'] as String?,
      );

  /// The payload sent between devices. `v` lets a future version refuse an
  /// unknown format without crashing.
  Map<String, dynamic> toWire() => {
        't': 'sentri.offline',
        'v': 1,
        'm': toJson(),
      };

  factory OfflineMessage.fromWire(Map<String, dynamic> w) =>
      OfflineMessage.fromJson((w['m'] as Map<String, dynamic>?) ?? const <String, dynamic>{});
}

/// The outbox lives on the phone. A message that failed to leave still survives
/// a restart and is offered again when a device or the network comes back.
class OfflineMessageStore {
  OfflineMessageStore(this._store);
  final KeyValueStore _store;
  static const _key = 'offline.messages.v1';

  Future<List<OfflineMessage>> load() async {
    try {
      final raw = await _store.read(_key);
      if (raw == null || raw.isEmpty) return const <OfflineMessage>[];
      return [for (final j in jsonDecode(raw) as List<dynamic>) OfflineMessage.fromJson(j as Map<String, dynamic>)];
    } catch (_) {
      return const <OfflineMessage>[];
    }
  }

  Future<void> save(List<OfflineMessage> messages) async {
    try {
      await _store.write(_key, jsonEncode([for (final m in messages) m.toJson()]));
    } catch (_) {
      // The queue is a convenience, never the only copy: an alert also goes by
      // SMS and through the app when data returns.
    }
  }
}
