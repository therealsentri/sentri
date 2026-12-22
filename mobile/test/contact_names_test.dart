import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/contact_names.dart';
import 'package:sentri/core/net/api.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/sos/contact_people.dart';

import 'helpers.dart';

class ApiWithCache extends FakeApi {
  ApiWithCache(this.cache);
  final List<ContactStatus> cache;

  @override
  Future<List<ContactStatus>?> cachedContacts() async => cache;
}

void main() {
  const uuidA = '11111111-2222-4333-8444-555555555555';
  const uuidB = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
  const uuidC = '99999999-8888-4777-8666-555555555555';

  Future<MemoryKeyValueStore> storeWithPeople() async {
    final store = MemoryKeyValueStore();
    await ContactPeople(store).put(const Person(phone: '+2348031111111', name: 'Ada'));
    return store;
  }

  test('load returns normalized phone -> saved name from people.v1', () async {
    final store = await storeWithPeople();
    await store.write('people.v1', jsonEncode([
      {'p': '08031111111', 'n': 'Ada', 'b': ''},
      {'p': '+2348032222222', 'n': '  Bob  ', 'b': ''},
      {'p': '+2348033333333', 'n': '', 'b': ''},
    ]));
    final names = ContactNames(store, FakeApi());
    expect(await names.phoneNames(), {
      '+2348031111111': 'Ada',
      '+2348032222222': 'Bob',
    });
  });

  test('contactIdToName joins cachedContacts with saved nicknames by phone', () async {
    final store = await storeWithPeople();
    final api = ApiWithCache([
      const ContactStatus(id: uuidA, phone: '+2348031111111', consent: 'accepted'),
      const ContactStatus(id: uuidB, phone: '+2348032222222', consent: 'accepted'),
    ]);
    final names = ContactNames(store, api);
    expect(await names.contactIdToName(), {uuidA: 'Ada'});
    expect(names.displayFor(uuidA, uuidA, await names.contactIdToName()), 'Ada');
  });

  test('label prefers saved nickname, then clean server name, then Contact, and never leaks a UUID', () async {
    final store = await storeWithPeople();
    final api = ApiWithCache([
      const ContactStatus(id: uuidA, phone: '+2348031111111', consent: 'accepted'),
    ]);
    final names = ContactNames(store, api);
    final rows = <Map<String, dynamic>>[
      {'id': uuidA, 'name': uuidA, 'lat': 6.5, 'me': false},
      {'id': uuidB, 'name': 'Bola', 'lat': 6.6, 'me': false},
      {'id': uuidC, 'name': uuidC, 'lat': 6.7, 'me': false},
      {'id': 'me', 'name': 'You', 'km': 4, 'me': true},
    ];

    final labelled = await names.label(rows);
    expect(labelled.map((r) => r['name']).toList(), ['Ada', 'Bola', 'Contact', 'You']);
    // Other keys are preserved and source rows are not mutated.
    expect(labelled.first['lat'], 6.5);
    expect(labelled.first['me'], false);
    expect(labelled.last['km'], 4);
    expect(rows.first['name'], uuidA);
    for (final r in labelled) {
      expect(r['name'], isNot(matches(RegExp(r'^[0-9a-f-]{36}$', caseSensitive: false))));
      expect(r['name'], isNot(''));
    }
  });

  test('displayFor rejects empty, UUID-shaped and phone-like server names', () {
    final names = ContactNames(MemoryKeyValueStore(), FakeApi());
    expect(names.displayFor('me', 'You', const {}, isMe: true), 'You');
    expect(names.displayFor('c1', uuidA, const {}), 'Contact');
    expect(names.displayFor('c1', '', const {}), 'Contact');
    expect(names.displayFor('c1', '+2348031111111', const {}), 'Contact');
    expect(names.displayFor('c1', '08031111111', const {}), 'Contact');
    expect(names.displayFor('c1', '  Grace  ', const {}), 'Grace');
    expect(names.displayFor(null, null, const {}), 'Contact');
  });
}
