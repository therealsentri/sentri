import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/net/api.dart';
import '../../core/phone.dart';
import '../../core/storage/key_value_store.dart';
import '../offline/offline_mesh.dart';
import 'chat_themes.dart';

/// One chat bubble.
///
/// v88 ticks, WhatsApp-style and honest:
///  ⏱  waiting — nothing has taken it yet
///  ✓  sent — the server has taken the message
///  ✓✓ delivered — their phone genuinely received it
///  ✓✓ in green — they READ it (the other side's app said so)
class ChatMessage {
  ChatMessage({
    required this.id,
    required this.body,
    required this.at,
    required this.mine,
    this.delivered = false,
    this.nearby = false,
    this.read = false,
    this.edited = false,
    this.mediaMime,

    /// Local copy of the media bytes for a message that has not reached the
    /// server yet. Kept so a retry can actually re-send the photo/voice note
    /// (sending only the caption was why media never arrived offline).
    /// Cleared once the server confirms it holds the bytes.
    this.mediaB64,
    this.pendingEdit,
    this.deleted = false,
    this.pendingDelete = false,
    this.note,
  });

  final String id;
  String body;
  final DateTime at;

  /// True when I wrote it; false when the other side did.
  final bool mine;

  /// HONESTY: true only when the other side's phone actually took the message —
  /// a server ack, or an SMS the carrier took. A message that was merely
  /// handed over shows one tick, not two.
  bool delivered;

  /// Delivered device-to-device with no data on either phone.
  bool nearby;

  /// v88: the other side opened the thread — the GREEN tick.
  bool read;

  /// v88: the sender corrected this message ("Edited" tag).
  bool edited;

  /// v88: a photo / voice-note rides this message when set.
  String? mediaMime;
  String? mediaB64;

  /// v88: an edit written while offline, to push to the server on refresh.
  String? pendingEdit;

  /// v90: withdrawn. The bubble becomes a tombstone (they deleted it); the
  /// row stays so the other side sees the same tombstone. False = alive.
  bool deleted;

  /// v90: the server has not confirmed the withdrawal yet; retried on refresh.
  bool pendingDelete;

  /// v90: WHY a message is still waiting — shown on the bubble so a stuck
  /// message is diagnosable instead of a mystery. Cleared on success.
  String? note;

  /// Copy with a fresh id (used when the server rebinds the outbox id).
  ChatMessage copyWith({String? id, String? mediaB64, bool? clearMediaB64}) => ChatMessage(
        id: id ?? this.id,
        body: body,
        at: at,
        mine: mine,
        delivered: delivered,
        nearby: nearby,
        read: read,
        edited: edited,
        mediaMime: mediaMime,
        mediaB64: clearMediaB64 == true ? null : (mediaB64 ?? this.mediaB64),
        pendingEdit: pendingEdit,
        deleted: deleted,
        pendingDelete: pendingDelete,
        note: note,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'body': body,
        'at': at.millisecondsSinceEpoch,
        'mine': mine,
        'delivered': delivered,
        'nearby': nearby,
        'read': read,
        'edited': edited,
        'mediaMime': mediaMime,
        if (mediaB64 != null) 'mediaB64': mediaB64,
        'pendingEdit': pendingEdit,
        'deleted': deleted,
        'pendingDelete': pendingDelete,
        if (note != null) 'note': note,
      };

  static ChatMessage fromJson(Map<String, dynamic> j) => ChatMessage(
        id: '${j['id'] ?? ''}',
        body: '${j['body'] ?? ''}',
        at: DateTime.fromMillisecondsSinceEpoch((j['at'] as num?)?.toInt() ?? 0),
        mine: j['mine'] == true,
        delivered: j['delivered'] == true,
        nearby: j['nearby'] == true,
        read: j['read'] == true,
        edited: j['edited'] == true,
        mediaMime: j['mediaMime'] is String ? j['mediaMime'] as String : null,
        mediaB64: j['mediaB64'] is String ? j['mediaB64'] as String : null,
        pendingEdit: j['pendingEdit'] is String ? j['pendingEdit'] as String : null,
        deleted: j['deleted'] == true,
        pendingDelete: j['pendingDelete'] == true,
        note: j['note'] is String ? j['note'] as String : null,
      );
}

/// One conversation. [key] is the contact entry id for server-backed chats, or
/// the nearby phone's device name for mesh-only chats.
class ChatThread {
  ChatThread({required this.key, required this.title, this.contactId, this.phone = '', this.nearbyOnly = false, this.unread = 0});

  final String key;

  /// The contact entry id when this conversation is backed by the server
  /// (null for a phone we only know through the nearby mesh).
  String? contactId;

  /// The contact's phone number (E.164) when known from the contact list.
  String phone;

  /// Mutable: the server refresh may learn the real name after creation.
  String title;
  final List<ChatMessage> messages = <ChatMessage>[];

  /// v86: a thread keyed by a nearby DEVICE we could not yet tie to a contact.
  /// Such threads never pollute the chat list — they surface only on the
  /// offline status screen, honouring "chat with people, not gadgets".
  final bool nearbyOnly;
  int unread;

  /// v88: the character this person wears on the Emergency contacts screen,
  /// so the SAME picture shows in chat (badge id from people.v1).
  String badge = '';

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
  ChatController({required this.api, required this.store, this.offline, this.selfName, this.selfPhoneHash = '', this.voiceStart, this.voiceStop, this.voiceLevel, this.onIncomingMessage, this.onIncomingEmergency}) {
    // COMPOSE, never overwrite: the shell already hangs the lock-screen
    // notification on this callback. The chat adds the conversation routing
    // to the SAME hook so both keep working.
    final shellHook = offline?.onIncomingMessage;
    offline?.onIncomingMessage = (m) {
      shellHook?.call(m);
      _meshIncoming(m);
    };
    // v89: when the mesh ACK genuinely comes back over the chain of phones,
    // the bubble turns ✓✓ — the honest nearby-delivered moment.
    offline?.onDelivered = (id) => _meshDelivered(id);
  }

  final SentriApi api;
  final KeyValueStore store;
  final OfflineMesh? offline;

  /// v88: voice notes through the phone's MIC (native MediaRecorder). Both
  /// return the recording file's path; null means "cannot right now".
  final Future<String?> Function()? voiceStart;
  final Future<String?> Function()? voiceStop;

  /// Live microphone level (0..1) while a voice note is recording, for the
  /// frequency bar meter in the chat UI.
  final Future<double> Function()? voiceLevel;

  /// Called for a newly arrived message from someone else, so the app can post
  /// a WhatsApp-style conversation notification even without FCM.
  final void Function(String sender, String body)? onIncomingMessage;

  /// Called for an incoming `kind == 'sos'` mesh message: a full emergency
  /// alarm, NEVER a chat bubble or a WhatsApp-style chat note.
  final void Function(String body, String from)? onIncomingEmergency;

  Future<double> currentVoiceLevel() async {
    try {
      return (await voiceLevel?.call() ?? 0).clamp(0.0, 1.0).toDouble();
    } catch (_) {
      return 0;
    }
  }

  /// Starts recording a voice note. False honestly means "no mic right now".
  Future<bool> startVoice() async {
    final f = voiceStart;
    if (f == null) return false;
    return await f() != null;
  }

  /// Stops and returns the finished voice note's bytes (null = nothing came).
  Future<List<int>?> stopVoice() async {
    final f = voiceStop;
    if (f == null) return null;
    try {
      final path = await f();
      if (path == null || path.isEmpty) return null;
      final file = File(path);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      await file.delete();
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  /// This phone's own sender display name, so inbound mesh messages can be
  /// told apart from outbound ones (the mesh fills sender with deviceName).
  final String? selfName;

  /// v86: hash of MY phone number, stamped on outgoing mesh messages so the
  /// receiving phone routes them into MY contact's chat on their side.
  final String selfPhoneHash;

  static const _storeKey = 'chat.threads.v1';
  static const _themeKey = 'chat.themes.v1';
  static const _backgroundKey = 'chat.backgrounds.v1';

  final Map<String, ChatThread> threads = {};
  final Map<String, String> themeOf = {};
  final Map<String, ChatBackground> backgroundOf = {};
  bool _loading = false;
  Timer? _ticker;
  Timer? _outboxTimer;
  bool _retryingOutbox = false;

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

  // ------------------------------------------------------------- wallpaper

  /// v99: the wallpaper for one conversation, defaulting to the dark doodle
  /// pattern. Stored separately from the bubble themes so either can change
  /// without touching the other.
  ChatBackground backgroundFor(String threadKey) =>
      backgroundOf[threadKey] ?? kDefaultChatBackground;

  void setBackground(String threadKey, ChatBackground background) {
    backgroundOf[threadKey] = background;
    unawaited(_persistBackgrounds());
    notifyListeners();
  }

  Future<void> _loadBackgrounds() async {
    try {
      final raw = await store.read(_backgroundKey);
      if (raw == null) return;
      final j = jsonDecode(raw);
      if (j is Map<String, dynamic>) {
        for (final e in j.entries) {
          if (e.value is Map<String, dynamic>) {
            backgroundOf[e.key] = ChatBackground.fromJson(e.value as Map<String, dynamic>);
          }
        }
      }
    } catch (_) {}
  }

  Future<void> _persistBackgrounds() async {
    try {
      await store.write(_backgroundKey, jsonEncode({
            for (final e in backgroundOf.entries) e.key: e.value.toJson(),
          }));
    } catch (_) {}
  }

  // ------------------------------------------------------------- lifecycle

  Future<void> start() async {
    await _loadLocal();
    await _loadThemes();
    await _loadBackgrounds();
    await _syncContactThreads();
    _ticker?.cancel();
    // The chat refreshes while the app lives. 15 s is messenger-gentle on
    // data and battery; a push wakes it sooner.
    _ticker = Timer.periodic(const Duration(seconds: 15), (_) => unawaited(refresh()));
    // Dedicated fast outbox retry: a message that failed to hand over is
    // retried within seconds, never queued behind slow message polling.
    _outboxTimer = Timer.periodic(const Duration(seconds: 4), (_) => unawaited(_retryOutbox()));
    unawaited(refresh());
  }

  void stop() {
    _ticker?.cancel();
    _ticker = null;
    _outboxTimer?.cancel();
    _outboxTimer = null;
  }

  /// Retry every waiting outbound message with bounded concurrency (<=3), so
  /// one unreachable host never holds up the rest of the outbox.
  Future<void> _retryOutbox() async {
    if (_retryingOutbox) return;
    _retryingOutbox = true;
    try {
      final jobs = <Future<void>>[];
      for (final t in threads.values) {
        final waiting = t.messages.where((m) => m.mine && !m.delivered && m.id.startsWith('me-')).toList();
        for (final m in waiting) {
          jobs.add(() async {
            if (m.mediaMime != null && m.mediaB64 == null) {
              m.note = 'media could not be re-sent - open it from your photos';
              return;
            }
            if (m.mediaMime != null && m.mediaB64 != null) {
              final contact = t.contactId ?? t.key;
              if (contact.isEmpty) return;
              try {
                final id = await api.sendChat(contact, m.body, mediaMime: m.mediaMime, mediaBytes: base64Decode(m.mediaB64!));
                if (id != null && id.isNotEmpty) {
                  m.mediaB64 = null;
                  _rebindLocalId(t, m, id);
                  m.note = null;
                  notifyListeners();
                  unawaited(_persistLocal());
                  return;
                }
                m.note = 'media is waiting for the server - retrying';
              } catch (e) {
                m.note = _reason(e);
              }
              return;
            }
            await _deliver(t, m);
          }());
          // Bounded concurrency: launch in small waves.
          if (jobs.length >= 3) {
            await Future.wait(jobs);
            jobs.clear();
          }
        }
      }
      if (jobs.isNotEmpty) await Future.wait(jobs);
    } finally {
      _retryingOutbox = false;
    }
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
    final names = await _peopleNames();
    try {
      final raw = await store.read(_contactsCacheKey);
      if (raw == null) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final badges = await _peopleBadges();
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
        t.badge = badges[phone] ?? t.badge;
        _phoneHashThread[phoneHash(phone)] = t;
      }
    } catch (_) {
      // No cached contacts: the chat list simply waits for the first sync.
    }
    // Any thread for a saved contact uses the saved name, never a raw number.
    for (final t in threads.values) {
      if (t.phone.isEmpty) continue;
      final name = names[t.phone] ?? names[normalizePhone(t.phone) ?? ''];
      if (name != null) t.title = name;
    }
    // The server refresh may also have added contact threads; index their
    // phone hashes the same way (server threads know their peer only by id,
    // so the hash index comes from the local cache alone).
    _dedupeThreadsByPhone();
    notifyListeners();
  }

  /// One person = one thread, even if the contact id changed after a
  /// re-registration or the server listed a thread under a different id.
  /// Merges any duplicates that share a normalised phone number so a saved
  /// contact never shows up twice (once by name, once as a raw phone number).
  void _dedupeThreadsByPhone() {
    final byPhone = <String, ChatThread>{};
    for (final t in List<ChatThread>.from(threads.values)) {
      if (t.phone.isEmpty) continue;
      final key = normalizePhone(t.phone) ?? t.phone.replaceAll(RegExp(r'[\s\-().]'), '');
      final other = byPhone[key];
      if (other == null) {
        byPhone[key] = t;
        _phoneHashThread[phoneHash(key)] = t;
        continue;
      }
      // Prefer an accepted contact thread over a nearby-only one, then the one
      // that has a server contact id.
      ChatThread keep = other;
      ChatThread drop = t;
      if (t.nearbyOnly && !other.nearbyOnly) { keep = other; drop = t; }
      else if (other.nearbyOnly && !t.nearbyOnly) { keep = t; drop = other; }
      else if ((other.contactId ?? '').isEmpty && (t.contactId ?? '').isNotEmpty) { keep = t; drop = other; }
      final phoneLike = RegExp(r'^\+?\d[\d\s\-().]{6,}$');
      if (phoneLike.hasMatch(keep.title) && !phoneLike.hasMatch(drop.title) && drop.title.isNotEmpty) {
        keep.title = drop.title;
      }
      if ((keep.contactId ?? '').isEmpty && (drop.contactId ?? '').isNotEmpty) keep.contactId = drop.contactId;
      if (keep.badge.isEmpty) keep.badge = drop.badge;
      keep.unread += drop.unread;
      for (final m in drop.messages) {
        if (!keep.messages.any((x) => x.id == m.id)) keep.messages.add(m);
      }
      threads.remove(drop.key);
      byPhone[key] = keep;
      _phoneHashThread[phoneHash(key)] = keep;
    }
  }

  Future<Map<String, String>> _contactIdPhones() async {
    try {
      final raw = await store.read(_contactsCacheKey);
      if (raw == null) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const {};
      final out = <String, String>{};
      for (final c in decoded) {
        if (c is! Map<String, dynamic>) continue;
        final id = '${c['id'] ?? ''}';
        if (id.isEmpty) continue;
        final phone = normalizePhone('${c['phone'] ?? ''}');
        if (phone != null) out[id] = phone;
      }
      return out;
    } catch (_) {
      return const {};
    }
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

  /// v88: the avatar badge id each person wears on the Emergency contacts
  /// screen — chats show the SAME picture.
  Future<Map<String, String>> _peopleBadges() async => _peopleField('b');

  Future<Map<String, String>> _peopleField(String field) async {
    try {
      final raw = await store.read(_peopleKey);
      if (raw == null) return const {};
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const {};
      final out = <String, String>{};
      for (final p in decoded) {
        if (p is! Map<String, dynamic>) continue;
        final phone = normalizePhone('${p['p'] ?? ''}') ?? '${p['p'] ?? ''}';
        final v = '${p[field] ?? ''}'.trim();
        if (phone.isNotEmpty && v.isNotEmpty) out[phone] = v;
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

  /// v88: a photo or a voice note. Media needs the server (SMS cannot carry
  /// photos honestly, and the mesh carries text only), so until the handover
  /// lands the bubble says "waiting" — never a fake tick.
  Future<String> sendMedia(ChatThread thread, {required List<int> bytes, required String mime, String caption = ''}) async {
    if (thread.key.isEmpty || thread.contactId == null || thread.contactId!.isEmpty) return 'waiting';
    final m = ChatMessage(
      id: 'me-${DateTime.now().millisecondsSinceEpoch}-${thread.key.hashCode.abs()}',
      body: caption.trim(),
      at: DateTime.now(),
      mine: true,
      mediaMime: mime,
      mediaB64: base64Encode(bytes),
    );
    // v90p: WhatsApp-style — a media bubble carries no filler label. The
    // voice note shows its own player; the photo shows itself.
    thread.messages.add(m);
    notifyListeners();
    unawaited(_persistLocal());
    try {
      final id = await api.sendChat(thread.contactId!, m.body, mediaMime: mime, mediaBytes: bytes);
      if (id != null && id.isNotEmpty) {
        // The server has the bytes now: drop the local copy so storage stays small.
        m.mediaB64 = null;
        _rebindLocalId(thread, m, id);
        notifyListeners();
        unawaited(_persistLocal());
        return 'sent';
      }
      return 'waiting';
    } catch (e) {
      m.note = _reason(e); // honest, not a mystery clock
      notifyListeners();
      return 'waiting'; // retries from the outbox on the next refresh
    }
  }

  /// v88: WhatsApp-style correction of a message already sent. Works offline:
  /// the change is applied locally at once and pushed to the server, and if
  /// the server cannot be reached the edit rides the next refresh.
  Future<bool> edit(ChatThread thread, ChatMessage m, String newText) async {
    final text = newText.trim();
    if (text.isEmpty || !m.mine || text == m.body) return false;
    m.body = text;
    m.edited = true;
    notifyListeners();
    unawaited(_persistLocal());
    if (!m.id.startsWith('me-')) {
      try {
        final stored = await api.editChat(m.id, text);
        if (stored != null) {
          m.pendingEdit = null;
          unawaited(_persistLocal());
          notifyListeners();
          return true;
        }
      } catch (_) {
        // fall through to the pending queue
      }
      // Keep it honest: marked edited here, queued for the server.
      if (m.pendingEdit == null) {
        m.pendingEdit = text;
        unawaited(_persistLocal());
      }
    }
    return true;
  }

  /// v90: delete a message. For MY messages this is WhatsApp-style delete for
  /// everyone: the server tombstones it and both phones show "This message
  /// was deleted" (queued for later if the server is asleep). For THEIR
  /// messages it deletes only on THIS phone. Returns true when it took effect.
  Future<bool> deleteMessage(ChatThread thread, ChatMessage m) async {
    if (m.mine) {
      m.deleted = true;
      m.edited = false;
      m.body = '';
      m.mediaMime = null;
      m.note = null;
      notifyListeners();
      unawaited(_persistLocal());
      if (m.id.startsWith('me-')) {
        m.pendingDelete = false; // never reached the server; nothing to withdraw
        return true;
      }
      try {
        m.pendingDelete = !(await api.deleteChat(m.id));
      } catch (_) {
        m.pendingDelete = true; // server asleep: queued like an offline edit
      }
      unawaited(_persistLocal());
      notifyListeners();
      return true;
    }
    // Their message: gone from MY phone only.
    thread.messages.remove(m);
    notifyListeners();
    unawaited(_persistLocal());
    return true;
  }

  Future<String> _deliver(ChatThread thread, ChatMessage m) async {
    m.note = null; // a fresh attempt clears any old complaint
    // Rail 1: the server (works without data on THEIR phone). Also carries
    // photos and voice notes — the only rail media can ride.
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
        m.note = 'server did not take the message - retrying';
      } catch (e) {
        // v90: an honest reason beats a mystery tick.
        m.note = _reason(e);
      }
    }

    // Rail 2: the nearby direct radio (both phones with NO data at all).
    // v89: the message now carries the CONTACT's phone hash, so any chain of
    // phones between here and there can carry it SILENTLY until it reaches
    // that person. The first tick is earned when a phone takes the message;
    // ✓✓ comes only when their ack genuinely travels back over the chain.
    final mesh = offline;
    if (mesh != null && mesh.hasTransport) {
      final target = thread.nearbyOnly ? thread.key : thread.title;
      final targetHash = thread.phone.isEmpty ? '' : phoneHash(thread.phone);
      final ok = await mesh.sendDirect(target, body: m.body, messageId: m.id, recipientPhoneHash: targetHash);
      if (ok) {
        m.note = null; // a phone of the chain took it: one tick is earned
        notifyListeners();
        unawaited(_persistLocal());
        return 'sent';
      }
    }

    // Nothing could take it. It stays honestly in the thread marked waiting,
    // and goes out on the next refresh.
    return 'waiting';
  }

  /// v90: a human sentence for why a handover failed (from the exception).
  String _reason(Object e) {
    if (e is ApiHttpError) {
      if (e.status == 403) return 'chat needs the contact accepted on both phones';
      if (e.status == 401) return 'signed out - open the app and sign in';
      if (e.status == 422) return 'their phone has not joined Sentri yet';
      return 'server refused (code ${e.status})';
    }
    return 'no connection - trying again';
  }

  /// Swaps a local outbox id for the server's id, so delivered ticks track it.
  void _rebindLocalId(ChatThread thread, ChatMessage m, String serverId) {
    final i = thread.messages.indexOf(m);
    if (i < 0) return;
    thread.messages[i] = m.copyWith(id: serverId);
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
      if (kind == 'sos') {
        // An emergency is an alarm, not a chat bubble. OfflineMesh has already
        // relayed and acked it; tell the shell so it rings immediately.
        try {
          onIncomingEmergency?.call(body.trim(), sender);
        } catch (_) {}
        return;
      }
      if (body.trim().isEmpty || kind == 'ack') return;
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

  /// Marks a thread read when the user opens it — locally, AND on the server:
  /// the other side's ticks turn the honest green only when the user really
  /// opened this conversation.
  /// Removes an entire conversation from this phone (messages, outbox and
  /// cached media reference), so "Delete chat" removes the whole chat.
  Future<void> deleteThread(ChatThread t) async {
    threads.remove(t.key);
    _phoneHashThread.removeWhere((_, v) => identical(v, t));
    unawaited(_persistLocal());
    notifyListeners();
  }

  void openThread(ChatThread t) {
    t.unread = 0;
    notifyListeners();
    unawaited(_persistLocal());
    final seen = <String>[
      for (final m in t.messages)
        if (!m.mine && !m.read && !m.id.startsWith('me-')) m.id,
    ];
    if (seen.isNotEmpty) {
      unawaited(() async {
        try {
          await api.ackChat(seen, read: true);
          for (final m in t.messages) {
            if (!m.mine && seen.contains(m.id)) m.read = true; // read locally
          }
          unawaited(_persistLocal());
          notifyListeners();
        } catch (_) {}
      }());
    }
  }

  /// Test hook: runs a raw mesh-shaped message through the exact route an
  /// incoming radio transmission takes.
  void injectMeshMessageForTest(dynamic message) => _meshIncoming(message);

  /// v89: a mesh ack reached me for one of MY messages — the honest ✓✓.
  void _meshDelivered(String messageId) {
    if (messageId.isEmpty) return;
    try {
      for (final t in threads.values) {
        for (final m in t.messages) {
          if (m.mine && m.id == messageId && !m.delivered) {
            m.delivered = true;
            m.nearby = true; // it travelled over the phones' own radio
            notifyListeners();
            unawaited(_persistLocal());
            return;
          }
        }
      }
    } catch (_) {}
  }

  // ------------------------------------------------------------- sync

  /// Pulls the truth from the server: threads, message bodies, and which of MY
  /// messages the other side has taken (the ticks). Fully safe offline.
  Future<void> refresh() async {
    if (_loading) return;
    _loading = true;
    try {
      // 0. The contact list first: the threads are PEOPLE (works offline).
      await _syncContactThreads();
      // 0b. Hand over anything still waiting BEFORE slow polling reads.
      await _retryOutbox();
      // 1. Which of my messages the other side's phone took.
      try {
        final delivered = await api.chatDeliveredSince(0);
        for (final d in delivered) {
          final id = '${d['id'] ?? ''}';
          if (id.isEmpty) continue;
          for (final t in threads.values) {
            for (final m in t.messages) {
              if (m.id != id || !m.mine) continue;
              if ((d['readAt'] as num?) != null) {
                m.read = true;
                m.delivered = true; // read implies delivered
              } else if (!m.delivered) {
                m.delivered = true;
              }
            }
          }
        }
      } catch (_) {}

      // 2. The thread listing: contacts who have the app.
      try {
        final serverThreads = await api.chatThreads();
        final savedNames = serverThreads.isEmpty ? const <String, String>{} : await _peopleNames();
        final idPhones = serverThreads.isEmpty ? const <String, String>{} : await _contactIdPhones();
        final uuidLike = RegExp(r'^[0-9a-f-]{36}$', caseSensitive: false);
        final phoneLike = RegExp(r'^\+?\d[\d\s\-().]{6,}$');
        String labelFor(String contactId, Object? peerName) {
          final clean = (peerName?.toString() ?? '').trim();
          if (clean.isNotEmpty && !uuidLike.hasMatch(clean) && !phoneLike.hasMatch(clean)) return clean;
          final phone = threads[contactId]?.phone ?? idPhones[contactId];
          if (phone != null && savedNames[phone] != null) return savedNames[phone]!;
          return 'Contact';
        }
        for (final st in serverThreads) {
          final contactId = '${st['contactId'] ?? ''}';
          if (contactId.isEmpty) continue;
          final title = labelFor(contactId, st['peerName']);
          final phone = idPhones[contactId] ?? '';
          final t = threads.putIfAbsent(
            contactId,
            () => ChatThread(key: contactId, title: title, contactId: contactId, phone: phone),
          );
          if (t.phone.isEmpty && phone.isNotEmpty) t.phone = phone;
          final saved = t.phone.isNotEmpty ? savedNames[t.phone] : null;
          if (saved != null) t.title = saved;
          else if (t.title.isEmpty || t.title == contactId || uuidLike.hasMatch(t.title)) t.title = title;
        }
        _dedupeThreadsByPhone();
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

      // 4. Queued edits and withdrawals (outbox sends already ran in 0b).
      for (final t in threads.values) {
        for (final m in t.messages.where((x) => x.pendingEdit != null && !x.id.startsWith('me-'))) {
          try {
            final stored = await api.editChat(m.id, m.pendingEdit!);
            if (stored != null) {
              m.body = stored;
              m.edited = true;
              m.pendingEdit = null;
            }
          } catch (_) {}
        }
        for (final m in t.messages.where((x) => x.pendingDelete && !x.id.startsWith('me-'))) {
          try {
            if (await api.deleteChat(m.id)) {
              m.pendingDelete = false;
              unawaited(_persistLocal());
            }
          } catch (_) {}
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
      // Only RECENT messages announce themselves: polling pulls years of
      // history on a reinstall or a cold start, and old texts must never
      // produce a burst of stale notifications.
      final ageMs = DateTime.now().millisecondsSinceEpoch - atMs;
      if (!mine && !existing.containsKey(id) && body.trim().isNotEmpty && j['deletedAt'] == null &&
          atMs > 0 && ageMs >= 0 && ageMs <= 120_000) {
        onIncomingMessage?.call(t.title, body.trim());
      }
      // The server is the truth for delivered ticks on my own messages.
      if (mine && (j['deliveredAt'] as num?) != null) m.delivered = true;
      if (mine && (j['readAt'] as num?) != null) {
        m.read = true; // v88: the GREEN tick — they read it
        m.delivered = true;
      }
      // v88: edits and attachments come from the server truth.
      if ((j['editedAt'] as num?) != null) {
        m.edited = true;
        m.pendingEdit = null; // the server now holds the new body
        m.body = body; // and the body IS the edited one
      }
      if (j['mediaMime'] is String && (j['mediaMime'] as String).isNotEmpty) {
        m.mediaMime = j['mediaMime'] as String;
      }
      // v90: withdrawal is server truth — the tombstone reaches both phones.
      if ((j['deletedAt'] as num?) != null) {
        m.deleted = true;
        m.body = '';
        m.mediaMime = null;
        m.pendingDelete = false; // the server has it
      }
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
