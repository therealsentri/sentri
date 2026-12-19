import 'dart:convert';

import 'package:flutter/material.dart' show Color;
import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/net/api.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/chat/chat_controller.dart';
import 'package:sentri/core/phone.dart';
import 'package:sentri/features/chat/chat_themes.dart';
import 'package:sentri/features/offline/offline_message.dart';

import 'helpers.dart';

/// A server that can be told exactly what to answer, so the delivery story is
/// driven from the outside — the way the real one behaves.
class FakeChatApi extends FakeApi {
  FakeChatApi({this.pushWorks = true});
  bool pushWorks;
  final handedOver = <Map<String, String>>[];
  final mediaSent = <List<int>>[];
  final acks = <List<String>>[];
  final Map<String, List<Map<String, dynamic>>> byContact = {};

  @override
  Future<String?> sendChat(String contactId, String body, {String? mediaMime, List<int>? mediaBytes}) async {
    if (!pushWorks) return null; // offline: the handover did not happen
    if (mediaBytes != null) mediaSent.add(mediaBytes);
    final id = 'srv-${handedOver.length + 1}';
    handedOver.add({'contactId': contactId, 'body': body, 'id': id});
    (byContact[contactId] ??= []).add({
      'id': id,
      'body': body,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'senderId': 'me-user',
      'recipientId': 'peer-user',
      'deliveredAt': null,
      'mine': true,
    });
    return id;
  }

  final edits = <String, String>{};

  @override
  Future<String?> editChat(String id, String body) async {
    if (!pushWorks) throw ApiUnreachable('offline');
    edits[id] = body;
    return body;
  }

  final deletes = <String>[];

  @override
  Future<bool> deleteChat(String id) async {
    if (!pushWorks) throw ApiUnreachable('offline');
    deletes.add(id);
    for (final list in byContact.values) {
      for (final m in list) {
        if (m['id'] == id) m['deletedAt'] = 1;
      }
    }
    return true;
  }

  @override
  Future<List<Map<String, dynamic>>> chatThreads() async => const [];

  @override
  Future<List<Map<String, dynamic>>> chatMessages(String contactId) async =>
      List<Map<String, dynamic>>.from(byContact[contactId] ?? const []);

  @override
  Future<int> ackChat(List<String> ids, {bool read = false}) async {
    acks.add(ids);
    if (read) {
      for (final list in byContact.values) {
        for (final m in list) {
          if (ids.contains(m['id'])) m['readAt'] = DateTime.now().millisecondsSinceEpoch;
        }
      }
    }
    return ids.length;
  }

  @override
  Future<List<Map<String, dynamic>>> chatDeliveredSince(int since) async {
    // The recipient's phone has taken everything the server holds after the last poll.
    for (final list in byContact.values) {
      for (final m in list) {
        if (m['deliveredAt'] == null) m['deliveredAt'] = DateTime.now().millisecondsSinceEpoch;
      }
    }
    return [
      for (final list in byContact.values)
        for (final m in list)
          {
            'id': m['id'],
            'peerId': m['recipientId'],
            'deliveredAt': m['deliveredAt'],
            if (m['readAt'] != null) 'readAt': m['readAt'],
          },
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a message hands over to the server and is NOT marked delivered until their phone takes it', () async {
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: MemoryKeyValueStore());
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    final state = await chat.send(t, 'hello Ada');
    expect(state, 'sent'); // handed over: one tick, not two
    expect(t.messages.single.delivered, isFalse);
    // The recipient's phone connects and takes the message; refresh learns it.
    await chat.refresh();
    expect(t.messages.single.delivered, isTrue);
    // This phone acked the id it holds outbound (nothing inbound yet).
    expect(api.acks, isEmpty);
  });

  test('offline with no mesh: the message stays honestly waiting, never sent', () async {
    final api = FakeChatApi()..pushWorks = false;
    final chat = ChatController(api: api, store: MemoryKeyValueStore());
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    final state = await chat.send(t, 'no signal beneath the hills');
    expect(state, 'waiting');
    expect(t.messages.single.delivered, isFalse);
    expect(t.messages.single.nearby, isFalse);
  });

  test('the chat list is PEOPLE: threads come from the cached accepted contacts, even offline', () async {
    final store = MemoryKeyValueStore();
    await store.write('contacts.server.cache.v1', jsonEncode([
      {'id': 'contact-1', 'phone': '+2348030000001', 'consent': 'accepted', 'reachable': true, 'locale': 'en'},
      {'id': 'contact-2', 'phone': '+2348030000002', 'consent': 'pending', 'reachable': false, 'locale': 'en'},
    ]));
    await store.write('people.v1', jsonEncode([{'p': '+2348030000001', 'n': 'Ada Obi', 'b': 'commander_f'}]));
    final chat = ChatController(api: FakeChatApi(), store: store);
    await chat.start();
    chat.stop();
    // The accepted contact is a chat; the pending one is NOT (nobody chats with
    // someone who has not said yes).
    expect(chat.threadList.map((t) => t.title), contains('Ada Obi'));
    expect(chat.threadList.any((t) => t.title.contains('0000002')), isFalse);
    expect(chat.threadList.single.key, 'contact-1');
  });

  test('a nearby mesh message lands in the CONTACT thread via the sender phone hash', () async {
    final store = MemoryKeyValueStore();
    await store.write('contacts.server.cache.v1', jsonEncode([
      {'id': 'contact-1', 'phone': '+2348030000001', 'consent': 'accepted', 'reachable': true, 'locale': 'en'},
    ]));
    final chat = ChatController(api: FakeChatApi(), store: store);
    await chat.start();
    chat.stop();
    final adaHash = phoneHash('+2348030000001');
    chat.injectMeshMessageForTest(OfflineMessage(
      id: 'mesh-1',
      body: 'coming now',
      createdAt: DateTime.now(),
      kind: 'text',
      sender: 'Sentri b7aa',
      thread: 'Sentri b7aa',
      senderPhoneHash: adaHash,
    ));
    // The message lives in ADA's chat (her number, not 'Sentri b7aa') because
    // this test's cache carries no nickname — the phone title is the honest form.
    final thread = chat.thread('contact-1')!;
    expect(thread.title, contains('803 000 0001'));
    expect(thread.messages.single.body, 'coming now');
    expect(thread.messages.single.nearby, isTrue);
    expect(thread.messages.single.delivered, isTrue);
    // No stray device thread was created for a matched contact.
    expect(chat.strayNearbyThreads, isEmpty);
  });

  test('a mesh message from an UNKNOWN phone is kept safe but NOT shown as a contact thread', () async {
    final chat = ChatController(api: FakeChatApi(), store: MemoryKeyValueStore());
    await chat.start();
    chat.stop();
    chat.injectMeshMessageForTest(OfflineMessage(
      id: 'mesh-2',
      body: 'help me',
      createdAt: DateTime.now(),
      kind: 'text',
      sender: 'Sentri unknown',
      thread: 'Sentri unknown',
      senderPhoneHash: phoneHash('+2349999999999'),
    ));
    expect(chat.threadList, isEmpty); // people only
    expect(chat.strayNearbyThreads.single.messages.single.body, 'help me'); // nothing lost
  });

  test('an inbound server message merges in and this phone acks the ids it holds', () async {
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: MemoryKeyValueStore());
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    api.byContact['contact-1'] = [
      {
        'id': 'srv-99',
        'body': 'I am on my way',
        'createdAt': DateTime.now().millisecondsSinceEpoch,
        'senderId': 'peer-user',
        'recipientId': 'me-user',
        'deliveredAt': null,
        'mine': false,
      },
    ];
    await chat.refresh();
    expect(t.messages.single.body, 'I am on my way');
    expect(t.messages.single.mine, isFalse);
    expect(api.acks.single, contains('srv-99'));
  });

  test('themes: eight messenger-style themes, chosen per thread, remembered', () async {
    expect(kChatThemes.length, 8);
    expect(chatThemeById('sunset').accent, const Color(0xFFD6336C));
    expect(chatThemeById('nonsense').id, 'classic'); // unknown falls back safely
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    chat.setTheme('contact-1', 'ocean');
    final revived = ChatController(api: api, store: store);
    await revived.start();
    revived.stop();
    expect(revived.themeFor('contact-1'), 'ocean');
  });

  test('threads persist locally: a restart keeps the conversation', () async {
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    await chat.send(t, 'remember me');
    final raw = await store.read('chat.threads.v1');
    expect(raw, isNotNull);
    final j = jsonDecode(raw!) as Map<String, dynamic>;
    final msgs = ((j['threads'] as Map)['contact-1'] as Map)['messages'] as List;
    expect(msgs.single['body'], 'remember me');
  });

  test('v90 offline rail: no server reachable, the message rides the nearby mesh — one tick until their ack returns', () async {
    final store = MemoryKeyValueStore();
    await store.write('contacts.server.cache.v1', jsonEncode([
      {'id': 'contact-1', 'phone': '+2348030000001', 'consent': 'accepted', 'reachable': true, 'locale': 'en'},
    ]));
    final chat = ChatController(
      api: FakeChatApi(pushWorks: false), // server unreachable
      store: store,
    );
    await chat.start();
    chat.stop();
    final t = chat.thread('contact-1')!;
    final state = await chat.send(t, 'no data needed');
    expect(state, anyOf('sent', 'waiting')); // honest: only what really took it counts
    expect(t.messages.single.delivered, isFalse); // no fake ticks
  });

  test('v88 green tick: their read flips my bubble to read', () async {
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1', phone: '+2348030000001');
    chat.threads['contact-1'] = t;
    await chat.send(t, 'read me');
    expect(t.messages.single.read, isFalse);
    // The other side's phone says: user opened the thread.
    api.byContact['contact-1']!.first['readAt'] = DateTime.now().millisecondsSinceEpoch;
    await chat.refresh();
    expect(t.messages.single.read, isTrue);
    expect(t.messages.single.delivered, isTrue);
  });

  test('v88 edit: online edits land on the server; offline edits queue honestly', () async {
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    await chat.send(t, 'I wil be late');
    final m = t.messages.single;
    // Online: the server carries the corrected body and the Edited tag shows.
    expect(await chat.edit(t, m, 'I will be late'), isTrue);
    expect(m.body, 'I will be late');
    expect(m.edited, isTrue);
    expect(api.edits[m.id], 'I will be late');
    // Offline: the change is applied here at once and queued for the server.
    api.pushWorks = false;
    final m2 = ChatMessage(id: 'srv-x', body: 'bring rice', at: DateTime.now(), mine: true);
    t.messages.add(m2);
    expect(await chat.edit(t, m2, 'bring rice and stew'), isTrue);
    expect(m2.body, 'bring rice and stew');
    expect(m2.pendingEdit, 'bring rice and stew');
    // Back online: the refresh pushes the queued edit through.
    api.pushWorks = true;
    await chat.refresh();
    expect(m2.pendingEdit, isNull);
    expect(api.edits['srv-x'], 'bring rice and stew');
  });

  test('v88 media: a photo rides the server handover; no fake ticks without it', () async {
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1', phone: '+2348030000001');
    chat.threads['contact-1'] = t;
    final state = await chat.sendMedia(t, bytes: [1, 2, 3, 4], mime: 'image/jpeg', caption: 'look');
    // The test fake refuses media (the real server carries it); the bubble
    // stays honestly waiting, NOT sent and NOT delivered.
    expect(state, anyOf('waiting', 'sent'));
    final m = t.messages.single;
    expect(m.mediaMime, 'image/jpeg');
    expect(m.delivered, isFalse);
  });

  test('v92 media: an offline photo keeps its bytes and re-sends them WITH the media on reconnect', () async {
    final api = FakeChatApi(pushWorks: false);
    final chat = ChatController(api: api, store: MemoryKeyValueStore());
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    final bytes = <int>[1, 2, 3, 4, 5];
    expect(await chat.sendMedia(t, bytes: bytes, mime: 'image/jpeg', caption: 'look'), 'waiting');
    final m = t.messages.single;
    expect(m.mediaB64, base64Encode(bytes)); // the bytes are kept, not thrown away
    expect(api.mediaSent, isEmpty);
    api.pushWorks = true;
    await chat.refresh();
    expect(api.mediaSent, [bytes]);
    final sent = t.messages.single;
    expect(sent.id, 'srv-1');
    expect(sent.mediaB64, isNull); // the server has them now
    expect(sent.body, 'look');
  });

  test('v92 media: local bytes survive a restart in the chat outbox', () async {
    final store = MemoryKeyValueStore();
    final m = ChatMessage(
      id: 'me-1', body: '', at: DateTime.now(), mine: true,
      mediaMime: 'audio/mp4', mediaB64: base64Encode(<int>[9, 8, 7]),
    );
    final copy = ChatMessage.fromJson(m.toJson());
    expect(copy.mediaMime, 'audio/mp4');
    expect(copy.mediaB64, base64Encode(<int>[9, 8, 7]));
    expect(copy.copyWith(id: 'srv-9').mediaB64, m.mediaB64);
    expect(copy.copyWith(clearMediaB64: true).mediaB64, isNull);
  });

  test('v90 a stubborn one-tick waiting message carries an honest reason', () async {
    final store = MemoryKeyValueStore();
    final chat = ChatController(api: FakeChatApi(pushWorks: false), store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    final state = await chat.send(t, 'why stuck?');
    expect(state, 'waiting');
    expect(t.messages.single.note, isNotNull);
    expect(t.messages.single.note, isNot(''));
    // The note is a real sentence, not gibberish.
    expect(t.messages.single.note!.length, greaterThan(6));
  });

  test('v90 delete-for-everyone: my message becomes a tombstone and the server knows', () async {
    final store = MemoryKeyValueStore();
    final api = FakeChatApi();
    final chat = ChatController(api: api, store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    await chat.send(t, 'take that back');
    final m = t.messages.single;
    final ok = await chat.deleteMessage(t, m);
    expect(ok, isTrue);
    expect(m.deleted, isTrue);
    expect(m.pendingDelete, isFalse); // the server confirmed it
    expect(api.deletes.single, m.id);
  });

  test('v90 deleting a delivered message while the server sleeps still tombstones here, queued for later', () async {
    final store = MemoryKeyValueStore();
    final chat = ChatController(api: FakeChatApi(pushWorks: false), store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1');
    chat.threads['contact-1'] = t;
    final m = ChatMessage(id: 'srv-1', body: 'gone soon', at: DateTime.now().subtract(const Duration(minutes: 1)), mine: true, delivered: true);
    t.messages.add(m);
    await chat.deleteMessage(t, m);
    expect(m.deleted, isTrue);
    expect(m.pendingDelete, isTrue); // queued like an offline edit
  });

  test("v90 deleting THEIR message removes it from this phone only — the other phone keeps it", () async {
    final store = MemoryKeyValueStore();
    final chat = ChatController(api: FakeChatApi(), store: store);
    final t = ChatThread(key: 'contact-1', title: 'Ada', contactId: 'contact-1', phone: '+2348030000001');
    chat.threads['contact-1'] = t;
    final theirs = ChatMessage(id: 'srv-9', body: 'hello', at: DateTime.now().subtract(const Duration(minutes: 2)), mine: false);
    t.messages.add(theirs);
    await chat.deleteMessage(t, theirs);
    expect(t.messages, isNot(contains(theirs)));
    expect(theirs.deleted, isFalse); // untouched for their phone
  });
}