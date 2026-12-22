import 'dart:convert';

import '../features/sos/contact_people.dart';
import 'net/api.dart';
import 'phone.dart';
import 'storage/key_value_store.dart';

/// Resolves a human display name for a contact.
///
/// Priority: caller's own saved nickname on this phone (`people.v1`, joined by
/// contactId -> phone via the cached contacts list) > a clean server-provided
/// name > "Contact". Never returns a raw UUID or a phone number as a name.
class ContactNames {
  ContactNames(this.store, this.api);
  final KeyValueStore store;
  final SentriApi api;

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);
  static final _phoneLike = RegExp(r'^\+?\d[\d\s\-().]{6,}$');

  static String? clean(String? raw) {
    final name = (raw ?? '').trim();
    if (name.isEmpty) return null;
    if (_uuid.hasMatch(name)) return null;
    if (_phoneLike.hasMatch(name)) return null;
    return name;
  }

  /// Normalised phone -> saved nickname from `people.v1`.
  Future<Map<String, String>> phoneNames() async {
    final people = await ContactPeople(store).load();
    final byPhone = <String, String>{};
    for (final p in people.values) {
      final name = p.name.trim();
      if (name.isEmpty) continue;
      final norm = normalizePhone(p.phone) ?? p.phone.replaceAll(RegExp(r'[\s\-().]'), '');
      byPhone[norm] = name;
    }
    return byPhone;
  }

  /// contactId -> saved nickname from the phone's people store.
  Future<Map<String, String>> contactIdToName() async {
    final byPhone = await phoneNames();
    final people = await ContactPeople(store).load();
    for (final p in people.values) {
      final name = p.name.trim();
      if (name.isNotEmpty && p.phone.trim() != (normalizePhone(p.phone) ?? '')) {
        byPhone[p.phone.trim()] = name;
      }
    }
    final cached = await api.cachedContacts() ?? const <ContactStatus>[];
    final out = <String, String>{};
    for (final c in cached) {
      if (c.id.isEmpty) continue;
      final norm = normalizePhone(c.phone) ?? c.phone.replaceAll(RegExp(r'[\s\-().]'), '');
      final name = byPhone[norm] ?? byPhone[c.phone.trim()];
      if (name != null && name.isNotEmpty) out[c.id] = name;
    }
    return out;
  }

  String displayFor(String? contactId, String? serverName, Map<String, String> local, {bool isMe = false}) {
    if (isMe) return 'You';
    final saved = contactId == null ? null : clean(local[contactId]);
    if (saved != null) return saved;
    final server = clean(serverName);
    if (server != null) return server;
    return 'Contact';
  }

  /// Returns copies of rows with a resolved human `name`.
  Future<List<Map<String, dynamic>>> label(List<Map<String, dynamic>> rows) async {
    final local = await contactIdToName();
    return [
      for (final r in rows)
        <String, dynamic>{
          ...r,
          'name': displayFor(r['id']?.toString(), r['name']?.toString(), local, isMe: r['me'] == true),
        },
    ];
  }
}
