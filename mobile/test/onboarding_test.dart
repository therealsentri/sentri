import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/i18n/i18n.dart';
import 'package:sentri/core/net/api.dart';
import 'package:sentri/core/settings.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/onboarding/onboarding_controller.dart';
import 'package:sentri/features/sos/local_pin_vault.dart';
import 'package:sentri/features/sos/sos_controller.dart';

import 'helpers.dart';

({OnboardingController c, FakeApi api, AppSettings settings}) _rig() {
  final store = MemoryKeyValueStore();
  final api = FakeApi();
  final settings = AppSettings(store);
  final c = OnboardingController(
    api: api,
    i18n: I18n(loader: (_) async => '{}'),
    session: Session(store),
    keyStore: store,
    vault: LocalPinVault(store, iterations: 1),
    contacts: ContactStore(store),
    settings: settings,
    bridge: FakeBridge(),
  );
  return (c: c, api: api, settings: settings);
}

void main() {
  group('instant sign-up: the phone number IS the sign-up, no code ever', () {
    test('a new number creates the account and goes straight to the contacts step', () async {
      final r = _rig();
      await r.c.submitPhone('0803 123 4567');
      expect(r.c.step, OnboardingStep.contacts);
      expect(r.c.phone, '+2348031234567');
      expect(r.c.errorKey, isNull);
      expect(r.c.busy, isFalse);
      expect(r.api.instantCalls, 1);
    });

    test('an EXISTING number asks only for the previous emergency code - no OTP', () async {
      final r = _rig();
      r.api.instantTaken = true;
      await r.c.submitPhone('08031234567');
      expect(r.c.step, OnboardingStep.returningCode);
      expect(r.c.errorKey, isNull);
      expect(r.api.verifyCalls, 0);
      expect(r.api.otpRequests, 0);
    });

    test('going back from contacts returns to the phone step', () async {
      final r = _rig();
      await r.c.submitPhone('08031234567');
      r.c.back();
      expect(r.c.step, OnboardingStep.phone);
    });

    test('a session the server no longer knows sends the person back to sign in, with a clear message', () async {
      final r = _rig();
      await r.c.submitPhone('08031234567');
      await r.settings.update(onboarded: true);
      await r.c.sessionExpired();
      expect(r.c.step, OnboardingStep.phone);
      expect(r.c.errorKey, 'auth.session_ended');
      expect(r.settings.onboarded, isFalse);
    });

    test('a bad number asks the server for nothing', () async {
      final r = _rig();
      await r.c.submitPhone('abc');
      expect(r.c.step, isNot(OnboardingStep.contacts));
      expect(r.c.errorKey, 'phone.invalid');
      expect(r.api.instantCalls, 0);
    });

    test('an unreachable server shows the server-did-not-answer message and does not move on', () async {
      final r = _rig();
      r.api.unreachable = true;
      await r.c.submitPhone('08031234567');
      expect(r.c.step, isNot(OnboardingStep.contacts));
      // v90r: a network failure is not a mystery — the phone step's own message
      // ("the Sentri server didn't answer…") is shown, never the vague one.
      expect(r.c.errorKey, 'phone.signup_failed');
      expect(r.c.busy, isFalse);
    });

    test('too many attempts from one place maps to a clear message', () async {
      final r = _rig();
      r.api.rateLimited = true;
      await r.c.submitPhone('08031234567');
      expect(r.c.errorKey, 'common.too_many');
      expect(r.c.step, isNot(OnboardingStep.contacts));
    });
  });

  // The server checks every one of these again. Stopping an obvious mistake on the phone saves a round trip and
  // tells the person what is wrong in their own language.
  group('obvious mistakes are stopped before anything is sent', () {
    test('a PIN of three digits is refused and nothing is saved', () async {
      final r = _rig();
      await r.c.submitPins('123', '123');
      expect(r.c.errorKey, 'pins.format');
      expect(r.api.pinsSaved, 0);
    });

    test('a PIN of nine digits is refused', () async {
      final r = _rig();
      await r.c.submitPins('123456789', '123456789');
      expect(r.c.errorKey, 'pins.format');
      expect(r.api.pinsSaved, 0);
    });

    test('a PIN with letters is refused', () async {
      final r = _rig();
      await r.c.submitPins('12ab', '12ab');
      expect(r.c.errorKey, 'pins.format');
      expect(r.api.pinsSaved, 0);
    });

    test('a confirm PIN that does not match is refused', () async {
      final r = _rig();
      await r.c.submitPins('1234', '4321');
      expect(r.c.errorKey, 'pins.mismatch');
      expect(r.api.pinsSaved, 0);
    });

    test('a good PIN is saved on the phone and on the server, then setup moves on', () async {
      final r = _rig();
      await r.c.submitPins('1234', '1234');
      expect(r.c.errorKey, isNull);
      expect(r.api.pinsSaved, 1);
      expect(await r.c.vault.isSet, isTrue);
      expect(r.c.step, OnboardingStep.permissions);
    });

    test('a single contact is refused: at least two are needed', () async {
      final r = _rig();
      await r.c.submitContacts(['08031111111']);
      expect(r.c.errorKey, 'contacts.need_more');
      expect(r.api.contactsSaved, isEmpty);
    });

    test('two numbers are enough now and are saved straight away', () async {
      final r = _rig();
      await r.c.submitContacts(['0803 111 1111', '08032222222']);
      expect(r.c.errorKey, isNull);
      expect(r.api.contactsSaved.single, ['+2348031111111', '+2348032222222']);
      expect(r.c.step, OnboardingStep.pins);
    });

    test('a contact number that is not a number is refused', () async {
      final r = _rig();
      await r.c.submitContacts(['08031111111', '08032222222', 'not a number']);
      expect(r.c.errorKey, 'contacts.invalid');
      expect(r.api.contactsSaved, isEmpty);
    });

    test('the same number twice is refused', () async {
      final r = _rig();
      await r.c.submitContacts(['08031111111', '08031111111', '08032222222']);
      expect(r.c.errorKey, 'contacts.invalid');
      expect(r.api.contactsSaved, isEmpty);
    });

    test('three different numbers are saved in the international form', () async {
      final r = _rig();
      await r.c.submitContacts(['08031111111', '0803 222 2222', '08033333333']);
      expect(r.c.errorKey, isNull);
      expect(r.api.contactsSaved.single, ['+2348031111111', '+2348032222222', '+2348033333333']);
      expect(r.c.step, OnboardingStep.pins);
    });

    test('a 409 from a still-running alert does not brick sign-up: the list is kept on the phone and onboarding can continue', () async {
      final r = _rig();
      // The contacts screen is where this happens: the person is on the contacts
      // step when the server answers 409 (an alert from an earlier install is
      // still running). The rig starts at the language step, so move it there first.
      r.c.step = OnboardingStep.contacts;
      r.api.saveContactsError = ApiHttpError(409, 'sos_active');
      await r.c.submitContacts(['08031111111', '08032222222']);
      expect(r.c.errorKey, 'sos.contacts_busy');
      expect(r.c.contactsPendingServer, isTrue);
      expect(r.c.step, OnboardingStep.contacts);
      expect((await r.c.contacts.load()).length, 2); // kept safe on this phone
      r.c.continuePastBlockedContacts();
      expect(r.c.step, OnboardingStep.pins);
      // And a later save (alert over) clears the pending state.
      r.api.saveContactsError = null;
      await r.c.submitContacts(['08031111111', '08032222222']);
      expect(r.c.contactsPendingServer, isFalse);
      expect(r.c.step, OnboardingStep.pins);
    });
  });
}
