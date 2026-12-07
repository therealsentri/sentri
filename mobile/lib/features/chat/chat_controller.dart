import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/net/api.dart';
import '../../core/phone.dart';
import '../../core/storage/key_value_store.dart';
import '../offline/offline_mesh.dart';

/// One chat bubble.
class ChatMessage {
  ChatMessage({
    required this.id,
    required this.body,
    required this.at,
    required this.mine,
    this.delivered = false,
    this.nearby = false,
  });

  final String id;
  String body;
  final DateTime at;

  /// True when I wrote it; false when the other side did.
  final bool mine;

  /// HONESTY: true only when the other side's phone actually took the message —
  /// a server ack, or a nearby phone receiving it over the mesh. A message that
  /// was merely handed to the server is delivered = false: one tick ("sent"),
  /// not two.
  bool delivered;

  /// Delivered over the device-to-device mesh (Bluetooth/Wi-Fi Direct) with no
  /// data on either phone.
  bool nearby;

  Map<String, dynamic> toJson() => {
        'id': id,
        'body': body,
        'at': at.millisecondsSinceEpoch,
        'mine': mine,
        'delivered': delivered,
        'nearby': nearby,
      };

  static ChatMessage fromJson(Map<String, dynamic> j) => ChatMessage(
        id: '${j['id'] ?? ''}',
        body: '${j['body'] ?? ''}',
        at: DateTime.fromMillisecondsSinceEpoch((j['at'] as num?)?.toInt() ?? 0),
        mine: j['mine'] == true,
        delivered: j['delivered'] == true,
        nearby: j['nearby'] == true,
      );
}

/// One conversation. [key] is the contact entry id for server-backed chats, or
/// the nearby phone's device name for mesh-only chats.
class ChatThread {
  ChatThread({required this.key, required this.title, this.contactId, this.phone = '', this.nearbyOnly = false, this.unread = 0});

  final String key;

  /// The contact entry id when this conversation is backed by the server
  /// (null for a phone we only know through the nearby mesh).
  final String? contactId;

  /// The contact's phone number (E.164) when known from the contact list.
  final String phone;

  /// Mutable: the server refresh may learn the real name after creation.
  String title;
  final List<ChatMessage> messages = <ChatMessage>[];

  /// v86: a thread keyed by a nearby DEVICE we could not yet tie to a contact.
  /// Such threads never pollute the chat list — they surface only on the
  /// offline status screen, honouring "chat with people, not gadgets".
  final bool nearbyOnly;
  int unread;

  bool get hasPending => messages.any((m) => m.mine && !m.delivered);
}

/// v85: the chat engine. Threads with accepted emergency contacts, plus any
/// nearby phone the mesh has discovered. Delivery rails, in honest order:
///
///  1. **Server** — the message is handed over once with a few bytes of data;
///     the server stores it and pushes it, keeping it for days, so the
///     recipient does NOT need data when the message is written. (This is the
///     honest version of Free Mode: no carrier deal can be claimed by an app,
///     so the "store and hand over on their next connect" is what really
///     happens — and it is exactly what the UI says.)
///  2. **Nearby mesh** — both phones with no data at all works when you are
///     within Bluetooth/Wi-Fi Direct reach: the message rides the mesh and is
///     marked delivered only when the other phone genuinely receives it.
///  3. Nothing invents a delivery. A message that could not leave shows
///     "waiting" and goes out on the next refresh or when a radio comes back.
class ChatController extends ChangeNotifier {
  ChatController({required this.api, required this.store, this.offline, this.selfName, this.selfPhoneHash = ''}) {
    // COMPOSE, never overwrite: the shell already hangs the lock-screen
    // notification on this callback. The chat adds the conversation routing
    // to the SAME hook so both keep working.
    final shellHook = offline?.onIncomingMessage;
    offline?.onIncomingMessage = (m) {
      shellHook?.call(m);
      _meshIncoming(m);
    };
  }

  final SentriApi api;
  final KeyValueStore store;
  final OfflineMesh? offline;

  /// This phone's own sender display name, so inbound mesh messages can be
  /// told apart from outbound ones (the mesh fills sender with deviceName).
  final String? selfName;

  /// v86: hash of MY phone number, stamped on outgoing mesh messages so the
  /// receiving phone routes them into MY contact's chat on their side.
  final String selfPhoneHash;

  static const _storeKey = 'chat.threads.v1';
  static const _themeKey = 'chat.themes.v1';

  final Map<String, ChatThread> threads = {};
  final Map<String, String> themeOf = {};
  bool _loading = false;
  Timer? _ticker;

  bool get loading => _loading;

  /// v86: the chat list is PEOPLE only — accepted emergency contacts from the
  /// phone's own cached contact list, so it works even with no network.
  List<ChatThread> get threadList {
    final list = threads.values.where((t) => !t.nearbyOnly).toList()
      ..sort((a, b) {
        final at = a.messages.isEmpty ? DateTime.fromMillisecondsSinceEpoch(0) : a.messages.last.at;
        final bt = b.messages.isEmpty ? DateTime.fromMillisecondsSinceEpoch(0) : b.messages.last.at;
        return bt.compareTo(at);
      });
    return list;
  }

  ChatThread? thread(String key) => threads[key];

  /// Mesh messages that could NOT be tied to a contact yet (their phone hash
  /// matches nobody in the contact list). Hidden from the chat list; the lock
  /// screen notification still announces them, and the offline status screen
  /// still lists them — nothing is lost, Chats just stays about PEOPLE.
  List<ChatThread> get strayNearbyThreads =>
      [for (final t in threads.values) if (t.nearbyOnly && t.messages.isNotEmpty) t];

  // ------------------------------------------------------------- themes

  String themeFor(String threadKey) => themeOf[threadKey] ?? 'classic';

  void setTheme(String threadKey, String themeId) {
    themeOf[threadKey] = themeId;
    unawaited(_persistThemes());
    notifyListeners();
  }

  Future<void> _loadThemes() async {
    try {
      final raw = await store.read(_themeKey);
      if (raw == null) return;
      final j = jsonDecode(raw);
      if (j is Map<String, dynamic>) themeOf.addAll(j.map((k, v) => MapEntry(k, '$v')));
    } catch (_) {}
  }

  Future<void> _persistThemes() async {
    try {
      await store.write(_themeKey, jsonEncode(themeOf));
    } catch (_) {}
  }

  // ------------------------------------------------------------- lifecycle

  Future<void> start() async {
    await _loadLocal();
    await _loadThemes();
    await _syncContactThreads();
    _ticker?.cancel();
    // The chat refreshes while the app lives. 15 s is messenger-gentle on
    // data and battery; a push wakes it sooner.
    _ticker = Timer.periodic(const Duration(seconds: 15), (_) => unawaited(refresh()));
    unawaited(refresh());
  }

  void stop() {
    _ticker?.cancel();
    _ticker = null;
  }

  Future<void> _loadLocal() async {
    try {
      final raw = await store.read(_storeKey);
      if (raw == null) return;
      final j = jsonDecode(raw);
      final threadsJson = j is Map<String, dynamic> && j['threads'] is Map<String, dynamic> ? j['threads'] as Map<String, dynamic> : null;
      if (threadsJson == null) return;
      for (final e in threadsJson.entries) {
        final v = e.value;
        if (v is! Map<String, dynamic>) continue;
        final t = ChatThread(
          key: e.key,
          title: '${v['title'] ?? e.key}',
          contactId: v['contactId'] is String ? v['contactId'] as String : null,
          phone: v['phone'] is String ? v['phone'] as String : '',
          nearbyOnly: v['nearbyOnly'] == true,
        );
        for (final m in (v['messages'] as List? ?? const [])) {
          if (m is Map<String, dynamic>) t.messages.add(ChatMessage.fromJson(m));
        }
        threads[e.key] = t;
      }
    } catch (_) {
      // A corrupt cache is ignored: the server thread listing rebuilds it.
    }
  }

  Future<void> _persistLocal() async {
    try {
      await store.write(
        _storeKey,
        jsonEncode({
          'threads': {
            for (final t in threads.entries)
              t.key: {
                'title': t.value.title,
                'contactId': t.value.contactId,
                'phone': t.value.phone,
                'nearbyOnly': t.value.nearbyOnly,
                'messages': [for (final m in t.value.messages) m.toJson()],
              },
          },
        }),
      );
    } catch (_) {}
  }

  // ------------------------------------------------------------- contacts

  static const _contactsCacheKey = 'contacts.server.cache.v1';
  static const _peopleKey = 'people.v1';

  /// Builds one thread per ACCEPTED emergency contact from the phone's cached
  /// contact list — names from the contacts tab, ids for the server, and the
  /// phone hash that ties incoming mesh messages to the right person.
  Future<void> _syncContactThreads() async {
    try {
      final raw = await store.read(_contactsCacheKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final names = await _peopleNames();
      for (final c in decoded) {
        if (c is! Map<String, dynamic>) continue;
        if (c['consent'] != 'accepted') continue; // chat only with people who said yes
        final phone = normalizePhone('${c['phone'] ?? ''}') ?? '${c['phone'] ?? ''}';
        if (phone.isEmpty) continue;
        final contactId = '${c['id'] ?? ''}';
        final key = contactId.isNotEmpty ? contactId : 'p$phone';
        final title = names[phone] ?? _prettyPhone(phone);
        final t = threads.putIfAbsent(key, () => ChatThread(key: key, title: title, contactId: contactId.isNotEmpty ? contactId : null, phone: phone));
        // The contacts-tab nickname is the user's truth for the title.
        if (names[phone] != null) {
          t.title = names[phone]!;
        } else if (t.title == t.phone || t.title.isEmpty) {
          t.title = title;
        }
        _phoneHashThread[phoneHash(phone)] = t;
      }
    } catch (_) {
      // No cached contacts: the chat list simply waits for the first sync.
    }
    // The server refresh may also have added contact threads; index their
    // phone hashes the same way (server threads know their peer only by id,
    // so the hash index comes from the local cache alone).
    notifyListeners();
  }

  final Map<String, ChatThread> _phoneHashThread = {};

  Future<Map<String, String>> _peopleNames() async {
    try {
      final raw = await store.read(_peopleKey);
      if (raw == null) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const {};
      final out = <String, String>{};
      for (final p in decoded) {
        if (p is! Map<String, dynamic>) continue;
        final phone = normalizePhone('${p['p'] ?? ''}') ?? '${p['p'] ?? ''}';
        final name = '${p['n'] ?? ''}'.trim();
        if (phone.isNotEmpty && name.isNotEmpty) out[phone] = name;
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  static String _prettyPhone(String phone) {
    if (phone.length < 11) return phone;
    // '+234' + the 10-digit local part: strip the '+' when slicing, then print one.
    final cc = phone.startsWith('+') ? phone.substring(1, phone.length - 10) : phone.substring(0, phone.length - 10);
    final tail = phone.substring(phone.length - 10);
    return '+$cc ${tail.substring(0, 3)} ${tail.substring(3, 6)} ${tail.substring(6)}';
  }

  // ------------------------------------------------------------- sending

  /// Sends a message in one thread. Returns the honest state it reached:
  /// 'delivered' (their phone has it), 'sent' (the server has it, their
  /// phone pending) or 'waiting' (nothing could take it yet).
  Future<String> send(ChatThread thread, String body) async {
    final text = body.trim();
    if (text.isEmpty || thread.key.isEmpty) return 'waiting';
    final m = ChatMessage(
      id: 'me-${DateTime.now().millisecondsSinceEpoch}-${thread.key.hashCode.abs()}',
      body: text,
      at: DateTime.now(),
      mine: true,
    );
    thread.messages.add(m);
    notifyListeners();
    unawaited(_persistLocal());
    return _deliver(thread, m);
  }

  Future<String> _deliver(ChatThread thread, ChatMessage m) async {
    // Rail 1: the server (works without data on THEIR phone).
    final contactId = thread.contactId;
    if (contactId != null && contactId.isNotEmpty) {
      try {
        final id = await api.sendChat(contactId, m.body);
        if (id != null && id.isNotEmpty) {
          _rebindLocalId(thread, m, id);
          notifyListeners();
          unawaited(_persistLocal());
          return 'sent';
        }
      } catch (_) {
        // Offline or refused: fall through to the nearby rail.
      }
    }

    // Rail 2: the nearby mesh (no data on EITHER phone, when you are close).
    final mesh = offline;
    if (mesh != null && mesh.hasTransport) {
      final ok = await mesh.sendDirect(thread.nearbyOnly ? thread.key : thread.title, m.body);
      if (ok) {
        m.delivered = true;
        m.nearby = true;
        notifyListeners();
        unawaited(_persistLocal());
        return 'delivered';
      }
    }

    // Nothing could take it. It stays honestly in the thread marked waiting,
    // and goes out on the next refresh / when a radio comes up.
    return 'waiting';
  }

  /// Swaps a local outbox id for the server's id, so delivered ticks track it.
  void _rebindLocalId(ChatThread thread, ChatMessage m, String serverId) {
    final i = thread.messages.indexOf(m);
    if (i < 0) return;
    thread.messages[i] = ChatMessage(
      id: serverId,
      body: m.body,
      at: m.at,
      mine: true,
      delivered: m.delivered,
      nearby: m.nearby,
    );
  }

  /// A nearby phone handed us a chat message over the mesh. [message] is the
  /// OfflineMessage; duck-typed so chat tests run without the mesh compiled in.
  ///
  /// Routing is by the SENDER'S PHONE HASH: the message lands inside the
  /// contact's chat when the hash matches someone in the contact list. An
  /// unmatched sender stays in a `nearbyOnly` thread that the chat list hides
  /// (it still notifies, and the offline status screen still lists it).
  void _meshIncoming(dynamic message) {
    try {
      final sender = '${(message as dynamic).sender}';
      final body = '${(message as dynamic).body}';
      final kind = '${(message as dynamic).kind}';
      final hash = '${(message as dynamic).senderPhoneHash ?? ''}';
      if (body.trim().isEmpty || kind == 'sos' || kind == 'ack') return;
      final meshName = offline?.deviceName ?? selfName ?? '';
      final isMine = sender == meshName && meshName.isNotEmpty;
      if (isMine) return; // my own relay echo: already in the thread as mine
      // 1. The happy path: they are one of MY accepted contacts.
      ChatThread? t;
      if (hash.isNotEmpty) t = _phoneHashThread[hash];
      // 2. No hash or no match: keep it safe in a hidden nearbyOnly thread.
      t ??= threads.putIfAbsent(
        'nearby-$sender',
        () => ChatThread(key: 'nearby-$sender', title: sender, nearbyOnly: true),
      );
      final serverId = '${(message as dynamic).id}';
      t.messages.add(ChatMessage(
        id: serverId.startsWith('me-') ? serverId : 'mesh-$serverId',
        body: body.trim(),
        at: DateTime.now(),
        mine: false,
        delivered: true, // the mesh handed it over directly — that IS a receipt
        nearby: true,
      ));
      t.unread++;
      notifyListeners();
      unawaited(_persistLocal());
    } catch (_) {
      // A mesh note must never break the chat.
    }
  }

  /// Marks a thread read when the user opens it.
  void openThread(ChatThread t) {
    t.unread = 0;
    notifyListeners();
    unawaited(_persistLocal());
  }

  /// Test hook: runs a raw mesh-shaped message through the exact route an
  /// incoming radio transmission takes.
  void injectMeshMessageForTest(dynamic message) => _meshIncoming(message);

  // ------------------------------------------------------------- sync

  /// Pulls the truth from the server: threads, message bodies, and which of MY
  /// messages the other side has taken (the ticks). Fully safe offline.
  Future<void> refresh() async {
    if (_loading) return;
    _loading = true;
    try {
      // 0. The contact list first: the threads are PEOPLE (works offline).
      await _syncContactThreads();
      // 1. Which of my messages the other side's phone took.
      try {
        final delivered = await api.chatDeliveredSince(0);
        for (final d in delivered) {
          final id = '${d['id'] ?? ''}';
          if (id.isEmpty) continue;
          for (final t in threads.values) {
            for (final m in t.messages) {
              if (m.id == id && m.mine && !m.delivered) m.delivered = true;
            }
          }
        }
      } catch (_) {}

      // 2. The thread listing: contacts who have the app.
      try {
        final serverThreads = await api.chatThreads();
        for (final st in serverThreads) {
          final contactId = '${st['contactId'] ?? ''}';
          if (contactId.isEmpty) continue;
          final t = threads.putIfAbsent(
            contactId,
            () => ChatThread(key: contactId, title: '${st['peerName'] ?? contactId}', contactId: contactId),
          );
          if (t.title.isEmpty) t.title = '${st['peerName'] ?? contactId}';
        }
        // A contact who just accepted appears even offline-cached threads refresh later.
      } catch (_) {}

      // 3. Message bodies for the server-backed threads (skips mesh-only ones).
      for (final t in threads.values.where((x) => (x.contactId ?? '').isNotEmpty)) {
        try {
          final list = await api.chatMessages(t.contactId!);
          _mergeServerMessages(t, list);
        } catch (_) {
          continue; // offline: local copies stay as they are
        }
      }

      // 4. Retry everything still waiting (server, then nearby mesh).
      for (final t in threads.values) {
        final waiting = t.messages.where((m) => m.mine && !m.delivered && m.id.startsWith('me-')).toList();
        for (final m in waiting) {
          await _deliver(t, m);
        }
      }

      // 5. Ack inbound: this phone tells the server which messages it holds,
      //    so the sender's ticks can honestly turn delivered.
      final held = <String>[];
      for (final t in threads.values) {
        for (final m in t.messages) {
          if (!m.mine && !m.id.startsWith('me-')) held.add(m.id);
        }
      }
      if (held.isNotEmpty) {
        try {
          await api.ackChat(held);
        } catch (_) {}
      }

      notifyListeners();
      unawaited(_persistLocal());
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Merges server truth into a thread without losing honest local state.
  void _mergeServerMessages(ChatThread t, List<Map<String, dynamic>> list) {
    final existing = {for (final m in t.messages) m.id: m};
    final merged = <ChatMessage>[];
    for (final j in list) {
      final id = '${j['id'] ?? ''}';
      final body = '${j['body'] ?? ''}';
      final atMs = (j['createdAt'] as num?)?.toInt() ?? 0;
      final mine = j['mine'] == true || existing[id]?.mine == true;
      final m = existing[id] ??
          ChatMessage(
            id: id,
            body: body,
            at: DateTime.fromMillisecondsSinceEpoch(atMs),
            mine: mine,
          );
      // The server is the truth for delivered ticks on my own messages.
      if (mine && (j['deliveredAt'] as num?) != null) m.delivered = true;
      merged.add(m);
    }
    // Keep locally-written messages that are not on the server yet (outbox).
    final locals = t.messages.where((m) => m.mine && !merged.any((x) => x.id == m.id)).toList();
    t.messages
      ..clear()
      ..addAll(merged)
      ..addAll(locals);
    t.messages.sort((a, b) => a.at.compareTo(b.at));
  }
}
