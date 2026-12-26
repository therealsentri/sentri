import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../core/net/api.dart';
import '../../core/storage/key_value_store.dart';
import '../../core/timers.dart';
import '../battery/battery.dart';
import '../location/location.dart';
import 'local_pin_vault.dart';

/// What the user's screen should show. After a DURESS PIN this reports [idle] on purpose, so a
/// watcher sees exactly what a real cancel looks like while the alert keeps going silently.
enum SosPhase { idle, countdown, active, acknowledged }

enum PinUiResult { cancelled, wrong, locked }

class LocalContact {
  const LocalContact({required this.phone, required this.locale});
  final String phone;
  final String locale;
  Map<String, String> toJson() => {'p': phone, 'l': locale};
  // v90o: stored fields are checked, not cast - a wrong-typed field becomes an
  // empty entry instead of a crash on the emergency path.
  factory LocalContact.fromJson(Map<String, dynamic> j) =>
      LocalContact(phone: j['p'] is String ? j['p'] as String : '', locale: j['l'] is String ? j['l'] as String : 'en');
}

/// Contacts are also kept on the phone, so the contacts screen works with no data.
class ContactStore {
  ContactStore(this._store);
  final KeyValueStore _store;
  static const _k = 'contacts.v1';

  Future<List<LocalContact>> load() async {
    // v90o: a garbled stored blob must degrade to "no contacts" - onboarding
    // and the contacts screen read this at startup, and a crash here would
    // lock a real person out of their safety list.
    try {
      final raw = await _store.read(_k);
      if (raw == null) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final j in decoded)
          if (j is Map<String, dynamic> && j['p'] is String) LocalContact.fromJson(j),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> save(List<LocalContact> c) => _store.write(_k, jsonEncode([for (final x in c) x.toJson()]));
}

class SosConfig {
  const SosConfig({
    this.cancelWindow = const Duration(seconds: 5),
    this.firstFixTimeout = const Duration(seconds: 2),
    this.fixTimeout = const Duration(seconds: 8),
    this.startRetry = const Duration(seconds: 10),
    this.locationFailuresBeforeWaiting = 3,
    this.pinRetry = const Duration(seconds: 5),
    this.pinRetries = 12,
  });
  final Duration cancelWindow;
  final Duration firstFixTimeout;
  final Duration fixTimeout;

  final Duration startRetry;
  final int locationFailuresBeforeWaiting;
  final Duration pinRetry;
  final int pinRetries;
}

bool _no() => false;
Future<bool> _noSms(String phone, String body) async => false;

/// The phone-side alert state machine.
///
///   idle -> countdown (5 s, PIN pad) -> active -> acknowledged
///
/// Tracking (position fixes sent to the server) runs through BOTH the active and the
/// acknowledged phase since v41: when a contact responds, the alert screen changes but
/// the person's path keeps updating until the alert is cancelled or they tap "I'm safe".
///
/// The alert is started on the server immediately (the server runs the same 5 s window), so if the
/// phone is taken or dies a moment later, the alert still goes out. If the server can't be reached,
/// the alert does NOT wait for a connection: after the cancel window it sends one plain SMS with the
/// person's last location to each locally saved emergency contact, using the carrier signal (no
/// mobile data needed). A true result from the SMS bridge means the carrier accepted the text, NOT
/// that it was delivered. If nothing could be sent, a loud local siren still raises the alarm and
/// the alert stays saved for when data returns. A duress PIN suppresses all SMS and the siren.
///
/// Every async continuation checks `epoch`, so a late response from an earlier alert can never
/// touch a newer one.
class SosController extends ChangeNotifier {
  SosController({
    required this.api,
    required this.vault,
    required this.location,
    required this.battery,
    required this.timers,
    this.pending,
    this.onOfflineAlert,
    this.contacts,
    this.sms = _noSms,
    this.onSirenStart,
    this.onSirenStop,
    this.dataSaver = _no,
    this.config = const SosConfig(),
  });

  /// Best-effort offline outbox callback. With no mesh transports active it
  /// stores the alert on this phone only; it never claims a hand-off.
  final Future<void> Function(String body)? onOfflineAlert;

  /// The contacts as they were saved on this phone — available with no data.
  final ContactStore? contacts;

  /// Sends one emergency SMS to a phone number. Injected so tests can record it.
  /// Returns true only when the carrier accepted the text (never a delivery claim).
  final Future<bool> Function(String phone, String body) sms;

  /// Starts / stops the ongoing local alarm after a real offline emergency.
  final Future<void> Function()? onSirenStart;
  final Future<void> Function()? onSirenStop;

  final SentriApi api;
  final LocalPinVault vault;
  final LocationSource location;
  final BatterySource battery;
  final Timers timers;

  /// Where an alert that has not reached the server yet is remembered, so it survives the app or phone restarting.
  final KeyValueStore? pending;
  final bool Function() dataSaver;
  final SosConfig config;

  SosPhase _s = SosPhase.idle;
  bool _duress = false;
  String? _duressPin;
  int _epoch = 0;
  String _trigger = 'floating';
  final Map<int, String> _sosIds = {};
  bool _serverOk = false;
  GeoFix? _lastGeo;
  DateTime? _windowEndsAt;
  Future<void>? _startFuture;
  Cancelable? _windowTimer, _trackTimer, _startRetryTimer;
  bool _waiting = false;
  int _locFailures = 0;

  // Real offline SMS state, bounded to one initial attempt per contact per alert.
  int _smsAttemptEpoch = -1;
  final Set<String> _smsAttemptedForEpoch = <String>{};
  final Set<String> _smsSentForEpoch = <String>{};
  Future<void> _smsOp = Future.value();
  bool _sirenRunning = false;

  // ---- what the UI sees ----
  SosPhase get phase => _duress ? SosPhase.idle : _s;
  DateTime? get windowEndsAt => _windowEndsAt;
  bool get serverConfirmed => _serverOk;

  /// The latest position fix of the running alert, used to find the police near it.
  GeoFix? get lastGeo => _lastGeo;

  /// "No connection: your alert is saved and will go out the moment you are online". Hidden after a duress PIN.
  bool get offlineQueued => !_duress && _waiting;

  /// How many emergency contacts had an SMS accepted by the carrier for this alert.
  int get smsSentCount => _duress ? 0 : _smsSentForEpoch.length;

  /// True only when at least one real SMS was accepted by the carrier offline.
  bool get offlineAlertSent => !_duress && _smsSentForEpoch.isNotEmpty;

  /// True while an alert is running that the screen is not showing (duress). The tracker keeps going.
  bool get silentAlertRunning => _duress && _s != SosPhase.idle;

  // ---- trigger ----

  /// Starts an alert. Safe to call again while one is running (it is ignored).
  Future<void> trigger(String type) async {
    if (_s != SosPhase.idle) return;
    final epoch = ++_epoch;
    _s = SosPhase.countdown;
    _duress = false;
    _duressPin = null;
    _trigger = type;
    _serverOk = false;
    _waiting = false;
    _locFailures = 0;
    _lastGeo = null;
    _smsAttemptEpoch = -1;
    _smsAttemptedForEpoch.clear();
    _smsSentForEpoch.clear();
    _windowEndsAt = timers.now().add(config.cancelWindow);
    _windowTimer = timers.once(config.cancelWindow, () => _onWindowEnd(epoch));
    unawaited(_savePending());
    notifyListeners();
    _startFuture = _startServer(epoch);
    await _startFuture;
  }

   Future<void> _startServer(int epoch) async {
    // The alert is told to the server with whatever position the phone already
    // has (cached fix), so no time is spent waiting on GPS first - and a better
    // fix follows right after, so contacts see the exact place moments later.
    _lastGeo ??= await location.lastKnown();
    await _tryStart(epoch);
    if (epoch != _epoch) return;
    final geo = await location.fix(highAccuracy: true, timeout: config.firstFixTimeout);
    if (epoch != _epoch || geo == null || _lastGeo == geo) return;
    _lastGeo = geo;
    if (_s == SosPhase.idle) return;
    final id = _sosIds[epoch];
    if (id != null) {
      try {
        await api.sendLocation(id, geo);
      } catch (_) {
        // The next tracking tick sends it again; nothing to do here.
      }
    }
  }

  Future<void>? _starting;
  Future<void> _tryStart(int epoch) async {
    if (epoch != _epoch || _serverOk) return;
    // Connectivity storms and the 10 s retry can overlap; only one start request
    // per alert may be in flight, or contacts get the same emergency many times.
    final inFlight = _starting;
    if (inFlight != null) return inFlight;
    final future = _doTryStart(epoch);
    _starting = future;
    try { await future; } finally { _starting = null; }
  }

  Future<void> _doTryStart(int epoch) async {
    try {
      final r = await api.startSos(trigger: _trigger, geo: _lastGeo);
      _sosIds[epoch] = r.sosId; // recorded even if the user has cancelled meanwhile
      if (epoch != _epoch) return;
      _serverOk = true;
      _waiting = false;
      if (_sirenRunning) unawaited(_stopSiren());
      await _deletePending();
      // submitPin() already syncs the duress PIN; don't send it twice.
      notifyListeners();
    } catch (_) {
      // Unreachable, 429, 5xx, auth trouble, even a garbled reply: keep trying, and keep the alert on the phone meanwhile.
      _retryStartLater(epoch);
      // The offline SMS rail fires only after the cancel window is over (the
      // alert is real from here), so a cancelled countdown never alerts anyone.
    }
  }

  /// The offline rail: plain SMS to each locally saved emergency contact, using
  /// the carrier's own signal (no mobile data). At most one initial SMS per
  /// contact per alert — repeated calls while offline never spam them. A duress
  /// PIN suppresses all SMS. The outbox callback is best-effort only; with no
  /// active mesh transport it does not put anything on the air.
  Future<void> _alertOffline(int epoch) async {
    if (epoch != _epoch || _duress || _s == SosPhase.idle) return;
    final firstForEpoch = _smsAttemptEpoch != epoch;
    if (firstForEpoch) {
      _smsAttemptEpoch = epoch;
      _smsAttemptedForEpoch.clear();
      _smsSentForEpoch.clear();
    }
    final geo = _lastGeo;
    final where = geo == null
        ? ''
        : ' Last location: https://maps.google.com/?q=${geo.lat.toStringAsFixed(5)},${geo.lon.toStringAsFixed(5)}'
            '${geo.accuracyM != null ? ' (±${geo.accuracyM!.round()} m)' : ''}';
    final body = 'SOS via Sentri — I need help now.$where';
    if (firstForEpoch && onOfflineAlert != null) {
      try {
        await onOfflineAlert!(body);
      } catch (_) {}
    }
    final store = contacts;
    if (store == null) return;
    List<LocalContact> saved;
    try {
      saved = await store.load();
    } catch (_) {
      return;
    }
    if (epoch != _epoch || _duress || _s == SosPhase.idle) return;
    for (final c in saved) {
      final phone = c.phone.trim();
      if (phone.isEmpty || !_smsAttemptedForEpoch.add(phone)) continue;
      bool accepted;
      try {
        accepted = await sms(phone, body);
      } catch (_) {
        accepted = false;
      }
      if (epoch != _epoch || _duress || _s == SosPhase.idle) return;
      if (accepted) {
        _smsSentForEpoch.add(phone);
        await _saveSmsRecord(epoch);
        notifyListeners();
      }
    }
  }

  /// Offline escalation AFTER the cancel window: try real SMS, then raise the
  /// local siren if the server is still unreachable (whether or not an SMS was
  /// accepted — in a dead zone the alarm itself is still useful).
  Future<void> _alertAndSirenOffline(int epoch, {bool forceSiren = false}) async {
    await _alertOffline(epoch);
    if (epoch != _epoch || (!forceSiren && _serverOk) || _duress || _s == SosPhase.idle) return;
    await _startSiren();
  }

  Future<void> _startSiren() async {
    if (_sirenRunning || _duress || _s == SosPhase.idle) return;
    _sirenRunning = true;
    try {
      await onSirenStart?.call();
    } catch (_) {}
  }

  Future<void> _stopSiren() async {
    if (!_sirenRunning) return;
    _sirenRunning = false;
    try {
      await onSirenStop?.call();
    } catch (_) {}
  }

  static const _smsKey = 'sos.sms.v1';

  Future<void> _saveSmsRecord(int epoch) => _smsOp = _smsOp.then((_) async {
        final store = pending;
        if (store == null) return;
        try {
          await store.write(
            _smsKey,
            jsonEncode({
              'epoch': epoch,
              'at': timers.now().millisecondsSinceEpoch,
              'phones': _smsSentForEpoch.toList(),
            }),
          );
        } catch (_) {}
      });

  Future<void> _deleteSmsRecord() => _smsOp = _smsOp.then((_) async {
        try {
          await pending?.delete(_smsKey);
        } catch (_) {}
      });

  void _retryStartLater(int epoch) {
    if (epoch != _epoch) return;
    _startRetryTimer?.cancel();
    _startRetryTimer = timers.once(config.startRetry, () {
      _startFuture = _tryStart(epoch);
    });
  }

  void _onWindowEnd(int epoch) {
    if (epoch != _epoch || _s != SosPhase.countdown) return;
    _s = SosPhase.active;
    notifyListeners();
    unawaited(_scheduleTrack(epoch));
    if (!_serverOk) {
      _waiting = true;
      notifyListeners();
      // Nothing went out during the cancel window. Now that it is over, alert
      // the saved contacts by SMS and raise the local siren if still offline.
      unawaited(_alertAndSirenOffline(epoch));
    }
  }

  // ---- tracking ----

  /// Tracking runs while the alert is live AND while it is acknowledged: since v41 the
  /// position keeps flowing after a contact responds, so they can follow the person
  /// until the alert is cancelled or the person taps "I'm safe". Only idle stops it.
  bool get _tracking => _s == SosPhase.active || _s == SosPhase.acknowledged;

  Future<int> _batteryLevel() async {
    try {
      return await battery.level();
    } catch (_) {
      return 50;
    }
  }

  Future<void> _scheduleTrack(int epoch) async {
    final level = await _batteryLevel();
    if (epoch != _epoch || !_tracking) return;
    final plan = locationPlan(batteryPct: level, dataSaver: dataSaver());
    _trackTimer = timers.once(plan.interval, () => unawaited(_trackTick(epoch, plan)));
  }

  Future<void>? _ticking;
  Future<void> _trackTick(int epoch, LocationPlan plan) async {
    if (epoch != _epoch || !_tracking) return;
    final inFlight = _ticking;
    if (inFlight != null) return inFlight;
    final future = _doTrackTick(epoch, plan);
    _ticking = future;
    try { await future; } finally { _ticking = null; }
  }

  Future<void> _doTrackTick(int epoch, LocationPlan plan) async {
    GeoFix? fix;
    try {
      fix = await location.fix(highAccuracy: plan.highAccuracy, timeout: config.fixTimeout);
    } catch (_) {
      fix = null;
    }
    if (epoch != _epoch || !_tracking) return;
    if (fix != null) _lastGeo = fix;

    final id = _sosIds[epoch];
    final geo = _lastGeo;
    if (id != null && geo != null) {
      try {
        final state = await api.sendLocation(id, geo);
        if (epoch != _epoch) return;
        _locFailures = 0;
        if (_waiting && _serverOk) {
          _waiting = false; // data is back, the server is alerting again
          notifyListeners();
        }
        if (_sirenRunning) unawaited(_stopSiren());
        if (state == 'acknowledged') {
          // The screen moves to "a contact is with you" - but the tracker keeps
          // going (v41): the tick below reschedules as normal, and the position
          // keeps updating until dismiss() or a cancel PIN resets everything.
          _onAcknowledged();
        }
      } on ApiUnreachable {
        if (epoch != _epoch) return;
        _locFailures++;
        _noteFailure(); // shows the saved-offline notice after the configured failures
        if (_locFailures >= config.locationFailuresBeforeWaiting) _serverOk = false;
        // Data dropped mid-alert (or there is no sos id yet): the offline SMS
        // rail still runs, bounded to one attempt per contact for this alert.
        unawaited(_alertAndSirenOffline(epoch, forceSiren: true));
      } on ApiHttpError catch (e) {
        if (epoch != _epoch) return;
        if (e.status == 404) {
          unawaited(_resetToIdle()); // the server says this alert is over
          return;
        }
        _locFailures++;
        _noteFailure();
      } catch (_) {
        // Anything unexpected must not break the loop: count it as a failure and carry on.
        if (epoch != _epoch) return;
        _locFailures++;
        _noteFailure();
      }
    } else if (id == null && !_serverOk) {
      // No sos id yet (the start request never got a reply) and no id to send a
      // location to: the offline SMS rail still runs once per contact.
      unawaited(_alertAndSirenOffline(epoch));
    }
    unawaited(_scheduleTrack(epoch));
  }

  void _onAcknowledged() {
    if (_s == SosPhase.acknowledged) return; // the tick runs on: no churn per update
    _waiting = false;
    _s = SosPhase.acknowledged;
    notifyListeners();
  }

  // ---- no connection ----

  void _noteFailure() {
    if (_locFailures >= config.locationFailuresBeforeWaiting && !_waiting) {
      _waiting = true;
      notifyListeners();
    }
  }

  /// Call when the phone gets a connection back. Sends a waiting alert at once instead of at the next retry.
  void networkRestored() {
    if (_s == SosPhase.idle) return;
    if (_serverOk && !_waiting) return; // nothing to catch up on
    final epoch = _epoch;
    if (!_serverOk) {
      _startRetryTimer?.cancel();
      _startFuture = _tryStart(epoch);
    }
    if (_s == SosPhase.active || _s == SosPhase.acknowledged) {
      _trackTimer?.cancel();
      unawaited(_trackTick(epoch, locationPlan(batteryPct: 50, dataSaver: dataSaver())));
    }
  }

  // ---- remembered alert ----

  static const _pendingKey = 'sos.pending.v1';

  Future<void> _pendingOp = Future.value();

  Future<void> _savePending() => _pendingOp = _pendingOp.then((_) async {
        final store = pending;
        if (store == null) return;
        try {
          await store.write(_pendingKey, jsonEncode({'t': _trigger, 'at': timers.now().millisecondsSinceEpoch}));
        } catch (_) {}
      });

  Future<void> _deletePending() => _pendingOp = _pendingOp.then((_) async {
        try {
          await pending?.delete(_pendingKey);
        } catch (_) {}
      });

  /// If the phone restarted (or the app was killed) while an alert had not reached the server, send it now.
  /// It skips the cancel window: the person has had their chance, and a late alert is better than none.
  Future<void> resumePending() async {
    final store = pending;
    if (store == null || _s != SosPhase.idle) return;
    String? raw;
    try {
      raw = await store.read(_pendingKey);
    } catch (_) {}
    if (raw == null) return;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      final age = timers.now().difference(DateTime.fromMillisecondsSinceEpoch(j['at'] as int));
      // v50: an alert can stay queued for a full day. Phones are often offline for
      // hours (flight mode, dead network, no data) - dropping the marker after 20
      // minutes was how a genuine emergency silently disappeared. The queue is
      // cleared only when the server confirms, or after a day when it is stale.
      if (age > const Duration(hours: 24)) {
        await _deletePending();
        return;
      }
      final epoch = ++_epoch;
      _s = SosPhase.active;
      _duress = false;
      _trigger = j['t'] as String? ?? 'floating';
      _serverOk = false;
      _waiting = true;
      _locFailures = 0;
      _lastGeo = await location.lastKnown();
      _smsAttemptEpoch = -1;
      _smsAttemptedForEpoch.clear();
      _smsSentForEpoch.clear();
      notifyListeners();
      unawaited(_scheduleTrack(epoch));
      _startFuture = _tryStart(epoch);
      await _startFuture;
      if (epoch != _epoch || _duress || _s == SosPhase.idle) return;
      if (!_serverOk) {
        // The cancel window already elapsed before the restart; alert contacts
        // by SMS now and start the local siren if the server is still down.
        unawaited(_alertAndSirenOffline(epoch));
      }
    } catch (_) {
      await _deletePending();
    }
  }

  // ---- PIN ----

  /// Checks the PIN on the phone (so it works with no data) and tells the server.
  /// A cancel PIN and a duress PIN both return [PinUiResult.cancelled]: they must look identical.
  Future<PinUiResult> submitPin(String pin) async {
    if (_s == SosPhase.idle) return PinUiResult.cancelled;
    final epoch = _epoch;
    final decision = await vault.evaluate(pin, timers.now());
    if (epoch != _epoch || _s == SosPhase.idle) return PinUiResult.cancelled;

    switch (decision) {
      case PinDecision.locked:
        return PinUiResult.locked;
      case PinDecision.wrong:
        return PinUiResult.wrong;
      case PinDecision.cancel:
        final startFuture = _startFuture;
        // Tell the server BEFORE touching local storage: contacts must stop
        // ringing the moment a cancel/duress PIN is entered.
        unawaited(_stopSiren());
        unawaited(_syncPin(epoch, startFuture, pin, config.pinRetries));
        await _resetToIdle();
        return PinUiResult.cancelled;
      case PinDecision.duress:
        _duress = true;
        _duressPin = pin;
        // Duress: the siren must stop too, so a watcher sees a normal cancel.
        unawaited(_stopSiren());
        unawaited(_syncPin(epoch, _startFuture, pin, config.pinRetries));
        notifyListeners();
        return PinUiResult.cancelled;
    }
  }

  /// Delivers the PIN to the server, retrying while offline. If the alert's id is unknown (the
  /// start request may have reached the server without the reply reaching us) the server resolves
  /// "the user's current alert" itself.
  Future<void> _syncPin(int epoch, Future<void>? startFuture, String pin, int retriesLeft) async {
    if (startFuture != null) {
      try {
        await startFuture;
      } catch (_) {}
    }
    try {
      await api.submitPin(_sosIds[epoch], pin);
    } on ApiUnreachable {
      if (retriesLeft > 0) timers.once(config.pinRetry, () => unawaited(_syncPin(epoch, null, pin, retriesLeft - 1)));
    } on ApiHttpError {
      // 404: nothing live on the server, so nothing to cancel.
    } catch (_) {
      // A garbled reply: nothing more to do.
    }
  }

  /// "I'm safe" after a contact responded.
  void dismiss() {
    unawaited(_stopSiren());
    if (_s == SosPhase.acknowledged) unawaited(_resetToIdle());
  }

  // ---- teardown ----

  void _cancelTimers() {
    _windowTimer?.cancel();
    _trackTimer?.cancel();
    _startRetryTimer?.cancel();
  }

  Future<void> _resetToIdle() async {
    _epoch++;
    _cancelTimers();
    _s = SosPhase.idle;
    _duress = false;
    _duressPin = null;
    _waiting = false;
    _serverOk = false;
    _windowEndsAt = null;
    _smsAttemptEpoch = -1;
    _smsAttemptedForEpoch.clear();
    _smsSentForEpoch.clear();
    await _deletePending();
    await _deleteSmsRecord();
    notifyListeners();
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++; // invalidate every in-flight continuation
    _cancelTimers();
    unawaited(_stopSiren());
    super.dispose();
  }
}
