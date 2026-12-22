import '../features/sos/sos_controller.dart' show ContactStore, LocalContact;
import 'net/api.dart';
import 'phone.dart';
import 'storage/key_value_store.dart';

/// The server's `/v1/me/contacts` is authoritative for the emergency contacts
/// of the account. Mirrors it into the phone's `contacts.v1` store so offline
/// SOS SMS, the contacts screen and the chat list never "forget" the list after
/// a reinstall, a returning-code sign-in, or a wiped local cache.
///
/// Never wipes a non-empty local list on an empty/failed server answer: an
/// empty reply during a flaky moment must not cost someone their safety net.
Future<void> restoreContactsFromServer({
  required KeyValueStore store,
  required SentriApi api,
}) async {
  final list = await api.listContacts();
  if (list.isEmpty) return;
  final clean = <LocalContact>[];
  for (final c in list) {
    final phone = normalizePhone(c.phone) ?? c.phone.trim();
    if (phone.isEmpty) continue;
    clean.add(LocalContact(phone: phone, locale: c.locale.isEmpty ? 'en' : c.locale));
  }
  if (clean.isEmpty) return;
  await ContactStore(store).save(clean);
}
