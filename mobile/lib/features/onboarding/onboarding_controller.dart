import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/contacts_restore.dart';
import '../../core/emergency.dart';
import '../../core/crypto/device_keys.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/phone.dart';
import '../../core/platform/native_bridge.dart';
import '../../core/settings.dart';
import '../../core/user_data_backup.dart';
import '../billing/premium_state.dart';
import '../../core/storage/key_value_store.dart';
import '../sos/local_pin_vault.dart';
import '../sos/sos_controller.dart';

enum OnboardingStep { language, phone, returningCode, contacts, pins, permissions, done }

/// Drives sign-up: language -> phone -> contacts -> PINs -> permissions.
/// A brand-new phone number IS the sign-up: no Telegram, no verification code.
/// An existing number proves ownership with its previous emergency code
/// (returningCode) and skips contacts and PINs entirely.
/// Each step saves to the server AND to the phone (contacts and PINs are needed offline).
class OnboardingController extends ChangeNotifier {
  OnboardingController({
    required this.api,
    required this.i18n,
    required this.session,
    required this.keyStore,
    required this.vault,
    required this.contacts,
    required this.settings,
    required this.bridge,
    this.countryCode = '234',
    this.platform = 'android',
    this.userDataBackup,
  });

  final SentriApi api;
  final I18n i18n;
  final Session session;
  final KeyValueStore keyStore;
  final LocalPinVault vault;
  final ContactStore contacts;
  final AppSettings settings;
  final NativeBridge bridge;
  final UserDataBackup? userDataBackup;

  /// The dial code local-format numbers belong to ('234' for 0803…). v40: not
  /// final - the first phone the person types tells us their country, and from
  /// then on their contacts normalize with THEIR dial code, not a hardcoded one.
  String countryCode;
  final String platform;

  OnboardingStep step = OnboardingStep.language;
  bool busy = false;

  /// i18n key of the error to show, or null.
  String? errorKey;
  String phone = '';

  /// True when the server refused the contacts save because an alert started earlier
  /// is still running on this account. The list is safe on this phone and a quiet
  /// retry keeps trying to sync it, so onboarding is never held hostage by the 409.
  bool contactsPendingServer = false;
  List<({String phone, String locale})>? _pendingContacts;
  Timer? _contactRetry;

  /// Picks up where the user left off if they quit part-way.
  Future<void> resume() async {
    if (settings.onboarded) {
      step = OnboardingStep.done;
    } else if (session.signedIn) {
      if ((await contacts.load()).isEmpty) {
        step = OnboardingStep.contacts;
      } else if (!await vault.isSet) {
        step = OnboardingStep.pins;
      } else {
        step = OnboardingStep.permissions;
      }
    }
    notifyListeners();
  }

  void _go(OnboardingStep s) {
    step = s;
    errorKey = null;
    notifyListeners();
  }

  /// The server no longer knows this phone (for example after the server was reset). Protection cannot work until
  /// the person signs in again, so say so plainly and start sign-in at the phone number.
  Future<void> sessionExpired() async {
    // A stored session survives offline stretches and app upgrades: never wipe
    // onboarded or show the sign-in flow while tokens are still on the phone.
    if (session.signedIn && settings.onboarded) return;
    if (settings.onboarded) return;
    _go(OnboardingStep.phone);
    errorKey = 'auth.session_ended';
    notifyListeners();
  }

  void back() {
    switch (step) {
      case OnboardingStep.phone:
        _go(OnboardingStep.language);
      case OnboardingStep.returningCode:
      case OnboardingStep.contacts:
        _go(OnboardingStep.phone);
      default:
        break;
    }
  }

  Future<void> _run(Future<void> Function() body, {String failKey = 'common.error', String? unauthorizedKey}) async {
    busy = true;
    errorKey = null;
    notifyListeners();
    try {
      await body();
    } on ApiHttpError catch (e) {
      errorKey = e.status == 409
          ? 'sos.contacts_busy'
          : e.status == 429
              ? 'common.too_many'
              : e.status == 401 && unauthorizedKey != null
                  ? unauthorizedKey
                  : failKey;
    } on ApiUnreachable {
      // v90r: a network failure is NOT a mystery — the step's own failKey says
      // exactly what happened ("the Sentri server didn't answer…"). The vague
      // "something went wrong" made an unreachable server look like a broken app.
      errorKey = failKey;
    } catch (_) {
      errorKey = 'common.error';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> chooseLanguage(String code) async {
    await i18n.setLanguage(code);
    await settings.update(language: code);
    _go(OnboardingStep.phone);
  }

  Future<void> submitPhone(String raw) async {
    final p = normalizePhone(raw, countryCode: countryCode);
    if (p == null) {
      errorKey = 'phone.invalid';
      notifyListeners();
      return;
    }
    await _run(() async {
      // A brand-new phone and this device's own keys create the account and a
      // session in one step; an existing number must confirm its emergency code.
      final keys = await DeviceKeys.loadOrCreate(keyStore);
      try {
        await api.signUpInstant(
          phone: p,
          platform: platform,
          publicKey: keys.publicKeyB64,
          boxPublicKey: keys.boxPublicKeyB64,
          locale: i18n.code,
        );
      } on ApiHttpError catch (e) {
        if (e.status == 403 && e.code == 'identity_required') {
          phone = p;
          final dc = dialCodeFromE164(p);
          if (dc != null) countryCode = dc;
          await settings.update(lastPhone: p);
          _go(OnboardingStep.returningCode);
          return;
        }
        rethrow;
      } on TimeoutException {
        // v90r: cap the wake wait. The API's patient retry chain can hold a
        // request for ~9 minutes on an unreachable server; sign-up is an
        // interactive screen and must hand control back inside a minute.
        throw ApiUnreachable('sign-up wait capped at 50s (server unreachable)');
      }
      phone = p;
      final dc = dialCodeFromE164(p);
      if (dc != null) countryCode = dc;
      await settings.update(lastPhone: p);
      // The 7-day trial clock starts at the FIRST billing-status call — fire it
      // right here, so the trial (and its banner, and the >5-contacts allowance)
      // begins at sign-up instead of whenever the upgrade screen is first opened.
      // Best-effort: a failure just defers the start to the next refresh.
      unawaited(PremiumState.refresh(force: true));
      // Straight to the people they trust — the slowest part of sign-up is gone.
      _go(OnboardingStep.contacts);
    }, failKey: 'phone.signup_failed');
  }

  /// Returning user: phone + previous emergency (cancel) code restores the whole
  /// account. No OTP, no contacts step, no PIN re-creation — the server keeps its
  /// PINs and contacts untouched, and only the local offline verifier is rebuilt
  /// if this install does not have one yet.
  Future<void> submitReturningCode(String code) async {
    if (!LocalPinVault.isValidFormat(code)) {
      errorKey = 'pins.format';
      notifyListeners();
      return;
    }
    await _run(() async {
      final keys = await DeviceKeys.loadOrCreate(keyStore);
      // A sleeping server can take a moment on a roaming network: retry quietly
      // instead of telling the person the server did not answer on the first try.
      Object? lastFailure;
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          await api.loginReturning(
            phone: phone,
            emergencyCode: code,
            platform: platform,
            publicKey: keys.publicKeyB64,
            boxPublicKey: keys.boxPublicKeyB64,
            locale: i18n.code,
          );
          lastFailure = null;
          break;
        } catch (e) {
          lastFailure = e;
          if (e is ApiHttpError) break; // a wrong code will not fix itself
          await Future<void>.delayed(Duration(seconds: 3 + attempt * 2));
        }
      }
      if (lastFailure != null) throw lastFailure;
      // Offline cancel needs a local verifier; recreate pin.v1 from the code the
      // person just proved, with an unknown throwaway duress PIN. Never call
      // api.savePins here — the server's existing PINs are authoritative.
      if (!await vault.isSet) {
        final rnd = Random.secure();
        var unused = '';
        do {
          unused = List.generate(4, (_) => rnd.nextInt(10)).join();
        } while (unused == code);
        await vault.save(code, unused);
      }
      // Restore the authoritative server contacts into the phone's contacts.v1
      // so offline SOS, chat and the contacts screen remember them immediately.
      try {
        await restoreContactsFromServer(store: keyStore, api: api);
      } catch (_) {
        // Best effort: app start and connectivity restore retry this.
      }
      await settings.update(onboarded: true);
      await userDataBackup?.sync();
      try {
        await bridge.startProtection(settings.triggers);
      } catch (e) {
        debugPrint('startProtection: $e');
      }
      _go(OnboardingStep.done);
    }, failKey: 'phone.signup_failed');
  }

  /// Returns a problem key if the list is not acceptable.
  Future<void> submitContacts(List<String> raw, {List<String> locales = const []}) async {
    final r = validateContactNumbers(raw, ownPhone: phone, countryCode: countryCode);
    if (r.phones == null) {
      errorKey = r.problem == ContactsProblem.tooFewOrMany ? 'contacts.need_more' : 'contacts.invalid';
      notifyListeners();
      return;
    }
    await _run(() async {
      final list = [for (var i = 0; i < r.phones!.length; i++) (phone: r.phones![i], locale: i < locales.length ? locales[i] : 'en')];
      try {
        await api.saveContacts(list);
      } on ApiHttpError catch (e) {
        if (e.status == 409) {
          // The server has an alert for this account that is still running (one started
          // before this install and never ended). It ends by itself, so: keep the list
          // safe on this phone, quietly retry the sync until the alert is over, tell the
          // person plainly, and let them continue - sign-up must not be bricked by it.
          await contacts.save([for (final c in list) LocalContact(phone: c.phone, locale: c.locale)]);
          _pendingContacts = list;
          contactsPendingServer = true;
          _startContactRetry();
          errorKey = 'sos.contacts_busy';
          return;
        }
        rethrow;
      }
      _pendingContacts = null;
      contactsPendingServer = false;
      _stopContactRetry();
      await contacts.save([for (final c in list) LocalContact(phone: c.phone, locale: c.locale)]);
      _go(OnboardingStep.pins);
    });
  }

  /// Continues past the blocked contacts step. The list is already saved on this
  /// phone and [_startContactRetry] keeps syncing it; the alert ends by itself.
  void continuePastBlockedContacts() {
    if (step != OnboardingStep.contacts) return;
    _go(OnboardingStep.pins);
  }

  /// Quietly re-tries the contacts sync once a minute while the app is open. The
  /// server only refuses while an alert is running, and alerts end on their own
  /// (they are capped by the repeat loop and swept if the backend restarted).
  /// Capped at 120 tries (~2 h), the longest a stuck alert can live server-side.
  void _startContactRetry() {
    _stopContactRetry();
    _contactTries = 0;
    _contactRetry = Timer.periodic(const Duration(seconds: 60), (_) => unawaited(_retryPendingContacts()));
    unawaited(_retryPendingContacts());
  }

  int _contactTries = 0;

  void _stopContactRetry() {
    _contactRetry?.cancel();
    _contactRetry = null;
  }

  Future<void> _retryPendingContacts() async {
    final list = _pendingContacts;
    if (list == null) {
      _stopContactRetry();
      return;
    }
    if (++_contactTries > 120) {
      _stopContactRetry();
      return;
    }
    try {
      await api.saveContacts(list);
      _pendingContacts = null;
      contactsPendingServer = false;
      _stopContactRetry();
      notifyListeners();
    } catch (_) {
      // The alert is still running, or the network is down. Try again next minute.
    }
  }

  @override
  void dispose() {
    _stopContactRetry();
    super.dispose();
  }

  /// One cancel PIN, typed twice. The server and the phone still expect a second "silent alert" PIN, so
  /// the app generates a random one nobody sees or knows. It can never be typed by accident, which
  /// leaves the duress path switched off in practice.
  Future<void> submitPins(String cancelPin, String confirmPin) async {
    if (!LocalPinVault.isValidFormat(cancelPin)) {
      errorKey = 'pins.format';
      notifyListeners();
      return;
    }
    if (cancelPin != confirmPin) {
      errorKey = 'pins.mismatch';
      notifyListeners();
      return;
    }
    final rnd = Random.secure();
    var unused = '';
    do {
      unused = List.generate(4, (_) => rnd.nextInt(10)).join();
    } while (unused == cancelPin);
    await _run(() async {
      await api.savePins(cancelPin: cancelPin, duressPin: unused);
      await vault.save(cancelPin, unused);
      _go(OnboardingStep.permissions);
    });
  }

  Future<void> finish() async {
    await settings.update(onboarded: true);
    // A refused foreground-service start (Android 12+ background restriction, OEM
    // battery policy, missing plugin) must not strand the person on the last step
    // with no error and no way forward: startup already treats startProtection as
    // best effort and retries it on the next app open (see services.dart).
    try {
      await bridge.startProtection(settings.triggers);
    } catch (e) {
      debugPrint('startProtection: $e');
    }
    _go(OnboardingStep.done);
  }
}
