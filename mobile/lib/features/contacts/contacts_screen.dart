import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_contacts/flutter_contacts.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/contacts_restore.dart';
import '../../core/emergency.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/phone.dart';
import '../billing/premium_state.dart';
import '../billing/upgrade_screen.dart';
import '../photos/photo_contacts.dart';
import '../sos/contact_people.dart';
import '../sos/guardian_badges.dart';

/// Shows the people who get your alerts, and whether each one agreed to it. Each
/// contact can be given a friendly name and one of twenty drawn "security team"
/// characters (saved on this phone only). Two people come from sign-up; the rest,
/// up to ten in total, are added right here with the Add contact button.
class ContactsScreen extends StatefulWidget {
  // v90x: ownPhone is this account's own E.164 number. Local-format numbers
  // (0803…) must resolve to ITS country, not the phone's UI locale — on a
  // locale set to en_US a Nigerian 0703… became +1 703…, a US number.
  const ContactsScreen({super.key, required this.api, required this.people, required this.i18n, this.ownPhone = ''});

  final String ownPhone;
  final SentriApi api;
  final ContactPeople people;
  final I18n i18n;

  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> {
  /// v45: the list on screen. It opens with the remembered answer from the
  /// last successful server call and quietly reconciles while the person
  /// reads - the old FutureBuilder blocked the WHOLE screen on a call that
  /// can wait for a cold server to wake, minutes on a bad day.
  List<ContactStatus>? _contacts;
  bool _syncing = false;
  bool _loadFailed = false; // nothing cached AND the server answer failed
  Map<String, Person> _people = const {};

  @override
  void initState() {
    super.initState();
    unawaited(_loadPeople());
    unawaited(_open());
  }

  /// Opens local-first: cached answer on screen at once, fresh server answer
  /// reconciling quietly behind it.
  Future<void> _open() async {
    List<ContactStatus>? cached;
    try {
      cached = await widget.api.cachedContacts();
    } catch (_) {
      cached = null; // a broken cache is just "none remembered"
    }
    if (mounted && cached != null && cached.isNotEmpty) setState(() => _contacts = cached);
    await _fetch();
  }

  Future<void> _loadPeople() async {
    final p = await widget.people.load();
    if (mounted) setState(() => _people = p);
  }

  /// One quiet reconcile with the server. With a list already on screen a
  /// failure changes nothing (the remembered answer stays); without one, the
  /// old retry note shows as before — and it now retries ITSELF every few
  /// seconds until the server answers (v90: no dead ends).
  Future<void> _fetch() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    final fresh = await _download();
    if (!mounted) return;
    setState(() {
      _syncing = false;
      if (fresh != null && (fresh.isNotEmpty || _contacts == null || _contacts!.isEmpty)) {
        _contacts = fresh;
        _loadFailed = false;
        _retryTimer?.cancel();
        // Keep the phone's offline emergency list in sync with the server.
        unawaited(restoreContactsFromServer(store: widget.people.store, api: widget.api).catchError((_) {}));
      } else {
        _loadFailed = _contacts == null;
        if (_loadFailed) _armRetry();
      }
    });
  }

  Timer? _retryTimer;

  void _armRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 8), () {
      if (mounted && _contacts == null) _reload();
    });
  }

  Future<List<ContactStatus>?> _download() async {
    try {
      return await widget.api.listContacts();
    } catch (_) {
      return null;
    }
  }

  void _reload() => unawaited(_fetch());

  /// Opens the add-contact sheet AT ONCE from the list already on screen
  /// (v91: the old version fetched a fresh copy from the server BEFORE showing
  /// the sheet, so on a slow network the button sat dead with no feedback for
  /// up to the whole wake budget. The screen's own list is the server's last
  /// answer for this user; the sheet's save sends the whole set again, so
  /// nothing is lost by opening instantly).
  Future<void> _addContact() async {
    // A plain final local copy: the builder closure below must not receive a
    // nullable.
    final List<ContactStatus> fresh = _contacts ?? const <ContactStatus>[];
    // Unlocked accounts keep the 5-contact safety limit; Premium removes it.
    if (!PremiumState.freeBuild && !PremiumState.instance.premium && fresh.length >= 5) {
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => UpgradeScreen(api: widget.api)));
      return;
    }
    // v90x: local-format numbers belong to the country of the person's OWN
    // number first (a Nigerian SIM types Nigerian numbers), then the phone's
    // locale region, then Nigeria.
    final dial = dialCodeFromE164(widget.ownPhone) ?? dialCodeForLocale(Platform.localeName) ?? '234';
    await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _AddSheet(api: widget.api, saved: fresh, appLocale: widget.i18n.code, i18n: widget.i18n, dial: dial),
    );
    _reload();
  }

  /// 0803 123 4567 style, so numbers are easy to recognise at a glance.
  static String pretty(String e164) {
    if (e164.startsWith('+234') && e164.length == 14) {
      final n = '0${e164.substring(4)}';
      return '${n.substring(0, 4)} ${n.substring(4, 7)} ${n.substring(7)}';
    }
    return e164;
  }

  Future<void> _editPerson(ContactStatus c) async {
    final bad = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _PersonSheet(phone: c.phone, existing: _people[c.phone], people: widget.people, i18n: widget.i18n),
    );
    // v90x: the sheet can also ask to remove the person from the emergency
    // list. The server list is replaced whole, so removal is a save without
    // that number.
    if (bad == 'removed') {
      await _removeContact(c);
      return;
    }
    if (bad == true) {
      final fresh = await widget.people.load();
      if (mounted) setState(() => _people = fresh);
    }
  }

  Future<void> _removeContact(ContactStatus c) async {
    final rest = [
      for (final x in (_contacts ?? const <ContactStatus>[]))
        if (x.phone != c.phone) (phone: x.phone, locale: x.locale),
    ];
    if (rest.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.i18n.t('contacts.min_one'))));
      }
      return;
    }
    try {
      await widget.api.saveContacts(rest);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(widget.i18n.t('common.error'))));
      }
      return;
    }
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final cs = Theme.of(context).colorScheme;
    final list = _contacts;
    final declined = (list ?? const <ContactStatus>[]).where((c) => c.consent == 'declined').length;
    return Scaffold(
      appBar: AppBar(title: Text(t('contacts.title'))),
      body: list == null
          ?
          // Nothing remembered and nothing fresh yet: the loading state as
          // before, with the retry note when the server answer failed.
          (_loadFailed
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(t('contacts.load_failed'), textAlign: TextAlign.center),
                      const SizedBox(height: 16),
                      OutlinedButton(onPressed: _reload, child: Text(t('contacts.retry'))),
                    ]),
                  ),
                )
              : const Center(child: CircularProgressIndicator()))
          : ListView(
        physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          // v45: the quiet reconcile indicator. The list is already on
          // screen; this only says a fresh copy is being checked for.
          if (_syncing)
            Padding(
              padding: const EdgeInsets.only(top: 8, bottom: 2),
              child: Row(children: [
                SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Text(t('contacts.syncing'), style: TextStyle(fontSize: 12.5, color: cs.onSurface.withValues(alpha: 0.55))),
              ]),
            ),
          // The tab opens on the kind of moment this section is about: friends
          // huddled together over one phone. Standing a little taller than the
          // other covers so the faces and the phone both stay fully in frame.
          ClipRRect(
                borderRadius: BorderRadius.circular(24),
                child: SizedBox(
                  height: 200,
                  width: double.infinity,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.memory(photoContactsBytes, fit: BoxFit.cover, gaplessPlayback: true),
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: Container(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [Color(0x66000000), Color(0x00000000)],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(t('contacts.help'), style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 16),
              Card(
                child: Column(
                  children: [
                    for (var i = 0; i < list.length; i++) ...[
                      if (i > 0) const Divider(height: 1),
                      ListTile(
                        onTap: () => unawaited(_editPerson(list[i])),
                        leading: GuardianAvatar(
                          badge: badgeById(_people[list[i].phone]?.badge ?? guardianBadges.first.id),
                          size: 46,
                        ),
                        // The name the person gave; falls back to the plain number.
                        title: Text(
                          _people[list[i].phone]?.name.isNotEmpty == true
                              ? _people[list[i].phone]!.name
                              : pretty(list[i].phone),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          _people[list[i].phone]?.name.isNotEmpty == true ? pretty(list[i].phone) : (list[i].reachable ? t('contacts.on_sentri') : t('contacts.not_on_sentri')),
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.15,
                            color: _people[list[i].phone]?.name.isNotEmpty == true
                                ? cs.onSurface.withValues(alpha: 0.55)
                                : (list[i].reachable ? cs.tertiary : cs.onSurface.withValues(alpha: 0.55)),
                          ),
                        ),
                        trailing: list[i].reachable
                            ? _Chip(list[i].consent, t)
                            : TextButton(onPressed: () => Share.share(t('share.invite_text')), child: Text(t('share.invite'))),
                      ),
                    ],
                  ],
                ),
              ),
              // Sign-up asked for two; the last slots stay open. The button disappears
              // at the ten cap, so there is no dead end to explain.
              if (list.length < 10) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                  onPressed: () => unawaited(_addContact()),
                  icon: const Icon(Icons.person_add_alt_1, size: 20),
                  label: Text(t('contacts.add')),
                ),
              ],
              const SizedBox(height: 12),
              Text(
                t('contacts.characters'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              Text(t('contacts.app_only'), style: Theme.of(context).textTheme.bodySmall),
              if (declined > 0) ...[
                const SizedBox(height: 16),
                Text(t('contacts.declined_note'), style: TextStyle(color: cs.error, fontWeight: FontWeight.w600)),
              ],
            ],
          ),
    );
  }
}

/// The editor for one contact: any name they like, plus one of the twenty drawn
/// characters. Saves to the phone's secure store; nothing leaves the device.
class _PersonSheet extends StatefulWidget {
  const _PersonSheet({required this.phone, required this.existing, required this.people, required this.i18n});
  final String phone;
  final Person? existing;
  final ContactPeople people;
  final I18n i18n;

  @override
  State<_PersonSheet> createState() => _PersonSheetState();
}

class _PersonSheetState extends State<_PersonSheet> {
  late final TextEditingController _name = TextEditingController(text: widget.existing?.name ?? '');
  late String _badge = widget.existing?.badge.isEmpty ?? true ? guardianBadges.first.id : widget.existing!.badge;

  String t(String k, [Map<String, String> a = const {}]) => widget.i18n.t(k, a);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pad = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(0, 12, 0, pad),
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.78,
        child: Column(children: [
          Container(width: 44, height: 4, decoration: BoxDecoration(color: cs.onSurface.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 14),
          Expanded(
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              children: [
                Text(t('contacts.title'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 14),
                TextField(
                  controller: _name,
                  keyboardType: TextInputType.name,
                  textCapitalization: TextCapitalization.words,
                  decoration: InputDecoration(hintText: t('contacts.name_hint'), isDense: true, counterText: ''),
                  maxLength: 24,
                ),
                const SizedBox(height: 4),
                Text(t('contacts.characters'), style: TextStyle(fontSize: 13, color: cs.onSurface.withValues(alpha: 0.6))),
                const SizedBox(height: 10),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 104,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 8,
                    childAspectRatio: 0.72,
                  ),
                  itemCount: guardianBadges.length,
                  itemBuilder: (context, i) {
                    final b = guardianBadges[i];
                    final selected = b.id == _badge;
                    return InkWell(
                      onTap: () => setState(() => _badge = b.id),
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: selected ? cs.primary : cs.onSurface.withValues(alpha: 0.12), width: selected ? 2 : 1),
                          color: selected ? cs.primary.withValues(alpha: 0.08) : Colors.transparent,
                        ),
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          GuardianAvatar(badge: b, size: 56),
                          const SizedBox(height: 5),
                          Flexible(
                            child: Text(
                              b.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, fontWeight: selected ? FontWeight.w700 : FontWeight.w500),
                            ),
                          ),
                        ]),
                      ),
                    );
                  },
                ),
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                  onPressed: () async {
                    await widget.people.put(Person(
                      phone: widget.phone,
                      name: _name.text.trim(),
                      badge: _badge,
                    ));
                    if (context.mounted) Navigator.of(context).pop(true);
                  },
                  child: Text(t('contacts.save')),
                ),
                // v90x: a way out. Until now a number added by mistake stayed on
                // the emergency list forever.
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size.fromHeight(44), foregroundColor: cs.error),
                  onPressed: () => Navigator.of(context).pop('removed'),
                  child: Text(t('contacts.remove')),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

/// The sheet for adding one more person: type a number, save, and the server
/// re-saves the whole list with that number appended (existing answers kept).
class _AddSheet extends StatefulWidget {
  const _AddSheet({required this.api, required this.saved, required this.appLocale, required this.i18n, required this.dial});
  final SentriApi api;
  final List<ContactStatus> saved;
  final String appLocale;
  final I18n i18n;

  /// v90x: the dial code local-format numbers get, decided by the screen's
  /// caller (own-number country first). Was guessed from the UI locale.
  final String dial;

  @override
  State<_AddSheet> createState() => _AddSheetState();
}

class _AddSheetState extends State<_AddSheet> {
  final _phone = TextEditingController();
  String? _error;
  bool _busy = false;
  bool _picking = false;

  String t(String k, [Map<String, String> a = const {}]) => widget.i18n.t(k, a);

  @override
  void dispose() {
    _phone.dispose();
    super.dispose();
  }

  /// v42: pick a number from the phone's own saved contacts, the thing Vic asked
  /// for so nobody has to type an 11-digit number by hand. Sentri asks for the
  /// phone's contacts permission explicitly, the system's own picker opens, and
  /// ONLY the one contact the person tapped comes back into the app - nothing
  /// else about the phone book is read, kept or sent anywhere. The number lands
  /// in the field, where the person can still correct it before saving.
  Future<void> _pickContact() async {
    if (_picking) return;
    setState(() {
      _picking = true;
      _error = null;
    });
    try {
      if (!await Permission.contacts.request().isGranted) {
        if (mounted) setState(() => _error = t('contacts.perm_denied'));
        return;
      }
      // v42: the phone's own picker (flutter_contacts 1.1.9+2 openExternalPick).
      // It already fetches the full record - id, name, phones - so there is no
      // second query; the number lands straight in the field.
      final picked = await FlutterContacts.openExternalPick();
      if (picked == null) return; // the person closed the picker: nothing happened
      final raw = picked.phones.isEmpty ? null : picked.phones.first.number;
      if (raw == null || raw.trim().isEmpty) {
        if (mounted) setState(() => _error = t('contacts.pick_no_number'));
        return;
      }
      if (mounted) setState(() => _phone.text = raw.trim());
    } catch (_) {
      if (mounted) setState(() => _error = t('contacts.pick_failed'));
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _save() async {
    // v40, global: local-format numbers (0803…, 020…) belong to the country this
    // phone is in, not to one hardcoded dial code. v90x: the caller decides —
    // own-number country first; a number typed with its + code ignores all of this.
    final p = normalizePhone(_phone.text, countryCode: widget.dial);
    // v90v: say exactly what was wrong. One vague message made a correct
    // refusal (own number) and a deadlock (one contact after a server wipe)
    // look like the same "number isn't valid" bug.
    if (p == null) {
      setState(() => _error = t('phone.invalid'));
      return;
    }
    if (widget.saved.any((c) => c.phone == p)) {
      setState(() => _error = t('contacts.duplicate'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.saveContacts([
        for (final c in widget.saved) (phone: c.phone, locale: c.locale),
        (phone: p, locale: widget.appLocale),
      ]);
      // v90p: the request to accept leaves the phone IMMEDIATELY — no extra
      // tap. The person gets the invite the moment they are added.
      if (context.mounted) {
        await Share.share('${t('share.invite_text')} https://sentri.com.ng');
      }
      if (context.mounted) Navigator.of(context).pop(true);
    } on ApiHttpError catch (e) {
      if (mounted) setState(() {
        _busy = false;
        // v90v: the server's error code says exactly what it refused.
        // Anything else (connection trouble) keeps the generic message.
        _error = t(switch (e) {
          _ when e.status == 400 && e.code == 'own_number' => 'contacts.own',
          _ when e.status == 400 && e.code == 'duplicate_contact' => 'contacts.duplicate',
          _ when e.status == 400 && e.code == 'too_many_contacts' => 'contacts.limit',
          _ when e.status == 400 => 'contacts.invalid',
          _ => 'common.error',
        });
      });
    } catch (_) {
      if (mounted) setState(() {
        _busy = false;
        _error = t('common.error');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pad = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(0, 12, 0, pad),
      child: SizedBox(
        height: 400,
        child: Column(children: [
          Container(width: 44, height: 4, decoration: BoxDecoration(color: cs.onSurface.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 14),
          Expanded(
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics()),
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              children: [
                Text(t('contacts.add'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 14),
                // v42: "choose from contacts" rides above the field - the natural
                // order is pick first, type only when the number is not saved.
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                  onPressed: _picking ? null : () => unawaited(_pickContact()),
                  icon: _picking
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.contacts_outlined, size: 20),
                  label: Text(t('contacts.pick')),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _phone,
                  keyboardType: TextInputType.phone,
                  autofillHints: const [AutofillHints.telephoneNumber],
                  decoration: InputDecoration(hintText: t('contacts.phone_hint'), isDense: true, counterText: ''),
                  maxLength: 20,
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => unawaited(_save()),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Text(_error!, style: TextStyle(fontSize: 13, height: 1.3, color: cs.error)),
                ],
                const SizedBox(height: 16),
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                  onPressed: _busy ? null : () => unawaited(_save()),
                  child: _busy
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(t('contacts.save')),
                ),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip(this.status, this.t);
  final String status;
  final String Function(String, [Map<String, String>]) t;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final warn = Theme.of(context).brightness == Brightness.dark ? const Color(0xFFE3A13A) : const Color(0xFFA8650A);
    final color = switch (status) { 'accepted' => cs.tertiary, 'declined' => cs.error, _ => warn };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(99), border: Border.all(color: color)),
      child: Text(t('contacts.$status'), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color)),
    );
  }
}
