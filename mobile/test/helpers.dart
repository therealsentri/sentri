import 'dart:async';

import 'package:sentri/core/net/api.dart';
import 'package:sentri/core/platform/native_bridge.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/core/timers.dart';
import 'package:sentri/features/battery/battery.dart';
import 'package:sentri/features/location/location.dart';
import 'package:sentri/features/sos/local_pin_vault.dart';
import 'package:sentri/features/sos/sos_controller.dart';

/// Lets tests move time forward deterministically.
class FakeTimers implements Timers {
  DateTime _now = DateTime.utc(2026, 10, 13, 12);
  final List<_Job> _jobs = [];

  @override
  DateTime now() => _now;

  @override
  Cancelable once(Duration delay, void Function() fn) {
    final j = _Job(_now.add(delay), fn);
    _jobs.add(j);
    return j;
  }

  int get pendingCount => _jobs.where((j) => !j.cancelled).length;

  /// Runs every job due within [d], in time order, letting async work settle after each.
  Future<void> advance(Duration d) async {
    final target = _now.add(d);
    while (true) {
      final due = _jobs.where((j) => !j.cancelled && !j.ran && !j.at.isAfter(target)).toList()
        ..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) break;
      final j = due.first;
      j.ran = true;
      if (j.at.isAfter(_now)) _now = j.at;
      j.fn();
      await settle();
    }
    _now = target;
    await settle();
  }
}

class _Job implements Cancelable {
  _Job(this.at, this.fn);
  final DateTime at;
  final void Function() fn;
  bool cancelled = false;
  bool ran = false;
  @override
  void cancel() => cancelled = true;
}

/// Lets pending futures run.
Future<void> settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class FakeApi implements SentriApi {
  bool unreachable = false;
  /// The number already has an account: instant sign-up answers 409.
  bool instantTaken = false;
  @override
  Future<bool> refreshSession() async => false;
  @override
  Future<Map<String, dynamic>> billingStatus() async => {
        'plan': 'free', 'expiresAt': null, 'premium': true,
        'trialEndsAt': DateTime.now().add(const Duration(days: 14)).toIso8601String(),
      };
  @override
  Future<Map<String, dynamic>> billingConfig() async => {'paystack': true, 'creem': true};
  @override
  Future<String> billingCheckout(String rail, String plan, {String? email}) async => 'https://example.com/pay';
  @override
  Future<bool> ringMyPhone() async => false;
  // v85/v88: chat. `chatServer` can be flipped on per-test to act like the
  // real server; edits and reads are recorded for assertions.
  bool chatServer = false;
  int chatServerSeq = 0;
  final List<Map<String, dynamic>> chatSent = [];
  final List<({List<String> ids, bool read})> chatAcks = [];
  final Map<String, String> chatEdits = {};
  String? chatFailure;

  @override
  Future<String?> sendChat(String contactId, String body, {String? mediaMime, List<int>? mediaBytes}) async {
    _check();
    if (chatFailure != null) throw ApiUnreachable(chatFailure!);
    if (!chatServer || mediaBytes != null) return null; // media never faked here
    chatSent.add({'contactId': contactId, 'body': body, 'id': 'srv-${++chatServerSeq}'});
    return 'srv-$chatServerSeq';
  }

  @override
  Future<String?> editChat(String id, String body) async {
    _check();
    if (chatFailure != null) throw ApiUnreachable(chatFailure!);
    chatEdits[id] = body;
    return body;
  }

  final List<String> chatDeletes = [];

  @override
  Future<bool> deleteChat(String id) async {
    _check();
    if (chatFailure != null) throw ApiUnreachable(chatFailure!);
    chatDeletes.add(id);
    return true;
  }

  @override
  Future<List<int>?> fetchChatMedia(String id) async => null;

  @override
  String chatMediaUrl(String id) => 'https://test.local/v1/chat/media/$id';

  @override
  Map<String, String> chatMediaHeaders() => const {'authorization': 'Bearer test'};

  /// Test copy of the encrypted cloud backup: survives "reinstall" in tests.
  final Map<String, String> cloudData = {};
  @override
  Future<Map<String, dynamic>?> fetchUserData() async => {'data': Map<String, String>.from(cloudData), 'at': 0};
  @override
  Future<bool> saveUserData(Map<String, String> data, DateTime at) async {
    cloudData
      ..clear()
      ..addAll(data);
    return true;
  }
  final List<Map<String, dynamic>> presence = [];
  @override
  Future<bool> sendPresence(double lat, double lon, DateTime at, String message) async {
    presence.add({'lat': lat, 'lon': lon, 'at': at.millisecondsSinceEpoch, 'message': message});
    return true;
  }
  @override
  Future<List<Map<String, dynamic>>> contactsPresence() async => List<Map<String, dynamic>>.from(presence);
  @override
  Future<bool> sendProgress(Map<String, num> values, List<String> badges, DateTime at) async => true;
  @override
  Future<List<Map<String, dynamic>>> leaderboard(String period) async => const [];

  @override
  Future<List<Map<String, dynamic>>> chatThreads() async {
    _check();
    return const [];
  }

  @override
  Future<List<Map<String, dynamic>>> chatMessages(String contactId) async {
    _check();
    if (chatFailure != null) throw ApiUnreachable(chatFailure!);
    return const [];
  }

  @override
  Future<int> ackChat(List<String> ids, {bool read = false}) async {
    _check();
    chatAcks.add((ids: ids, read: read));
    return ids.length;
  }

  @override
  Future<List<Map<String, dynamic>>> chatDeliveredSince(int since) async {
    _check();
    return const [];
  }
  @override
  Future<List<Map<String, dynamic>>> familyMembers() async => const [];
  @override
  Future<bool> familyAdd(String phone) async => true;
  @override
  Future<bool> familyRemove(String userId) async => true;
  String locationState = 'active';
  int startCalls = 0;
  final List<String> pins = [];
  final List<({String? id, String pin})> pinCalls = [];
  final List<({String id, GeoFix geo})> locations = [];
  int lowBatteryCalls = 0;
  String sosId = 'sos-1';

  void _check() {
    if (unreachable) throw ApiUnreachable('offline');
  }

  @override
  Future<SosStartResult> startSos({required String trigger, GeoFix? geo}) async {
    startCalls++;
    _check();
    return SosStartResult(sosId, 'countdown');
  }

  ApiHttpError? locationError;

  @override
  Future<String> sendLocation(String id, GeoFix geo) async {
    _check();
    if (locationError != null) throw locationError!;
    locations.add((id: id, geo: geo));
    return locationState;
  }

  @override
  Future<PinResult> submitPin(String? id, String pin) async {
    _check();
    pinCalls.add((id: id, pin: pin));
    return PinResult.cancelled;
  }

  @override
  Future<void> lowBattery(GeoFix? geo) async {
    _check();
    lowBatteryCalls++;
  }

  int healthAlertCalls = 0;
  @override
  Future<void> healthAlert(GeoFix? geo) async {
    _check();
    healthAlertCalls++;
  }

  Place? place = const Place(street: 'Allen Avenue', area: 'Ikeja', state: 'Lagos', label: 'Allen Avenue, Ikeja, Lagos');
  @override
  Future<Place?> reverseGeocode(double lat, double lon) async {
    _check();
    return place;
  }

  /// Set to make route planning answer through the proxy (null = no answer).
  Map<String, dynamic>? routePlanResult;
  @override
  Future<Map<String, dynamic>?> routePlan({required String profile, required List<(double, double)> points, bool steps = false}) async {
    _check();
    return routePlanResult;
  }

  /// Set to make instant sign-up answer 429 (rate limited).
  bool rateLimited = false;
  int instantCalls = 0;
  int otpRequests = 0; // always 0: no code path exists any more
  int verifyCalls = 0; // always 0: no code path exists any more
  @override
  Future<SignInResult> signUpInstant({
    required String phone,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async {
    instantCalls++;
    _check();
    if (rateLimited) throw ApiHttpError(429, 'rate_limited');
    // An existing number must confirm its emergency code — never silently sign in.
    if (instantTaken) throw ApiHttpError(403, 'identity_required');
    return const SignInResult(userId: 'u', isNew: true);
  }

  int returningCalls = 0;
  /// The emergency code the returning account expects (null = accept any code).
  String? returningPin;
  ApiHttpError? returningError;
  @override
  Future<SignInResult> loginReturning({
    required String phone,
    required String emergencyCode,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async {
    returningCalls++;
    _check();
    if (rateLimited) throw ApiHttpError(429, 'rate_limited');
    if (returningError != null) throw returningError!;
    if (returningPin != null && emergencyCode != returningPin) throw ApiHttpError(401, 'invalid_credentials');
    return const SignInResult(userId: 'u', isNew: false);
  }

  @override
  Future<void> saveContacts(List<({String phone, String locale})> contacts) async {
    if (saveContactsError != null) throw saveContactsError!;
    contactsSaved.add([for (final c in contacts) c.phone]);
  }
  final List<List<String>> contactsSaved = [];

  /// Set to make saveContacts fail, e.g. the 409 the server answers with while an
  /// alert started earlier is still running on the account.
  ApiHttpError? saveContactsError;

  @override
  Future<void> savePins({required String cancelPin, required String duressPin}) async {
    pinsSaved++;
  }
  int pinsSaved = 0;
  @override
  Future<void> saveProfile({String? locale, bool? dataSaver, String? name}) async {}
  List<ContactStatus> contactStatuses = const [
    ContactStatus(phone: '+2348031111111', consent: 'accepted'),
    ContactStatus(phone: '+2348032222222', consent: 'pending'),
    ContactStatus(phone: '+2348033333333', consent: 'declined'),
  ];
  @override
  Future<List<ContactStatus>> listContacts() async {
    _check();
    return contactStatuses;
  }

  @override
  Future<List<ContactStatus>?> cachedContacts() async => null;

  @override
  Future<void> savePushToken(String token) async {}

  // ---- inbox and sharing ----
  InboxList inboxData = const InboxList();
  @override
  Future<InboxList> inbox() async {
    _check();
    return inboxData;
  }

  @override
  Future<InboxDetail?> inboxItem(String id) async => null;
  @override
  Future<String> respondToAlert(String id) async => 'ok';
  @override
  Future<void> decideInvite(String contactId, {required bool accept}) async {}
  @override
  Future<TestAlertResult> sendTestAlert() async => const TestAlertResult(sent: 1, reachable: 1, total: 3);

  final List<String> shareCalls = [];
  final List<({String id, GeoFix geo, List<List<double>> path, String? mode})> shareUpdates = [];
  ApiHttpError? shareUpdateError;
  String? noneReachable;
  @override
  Future<ShareStartResult> startShare(List<String> contactIds, {GeoFix? geo, double? hours}) async {
    _check();
    if (noneReachable != null) throw ApiHttpError(422, 'none_reachable');
    shareCalls.add('start');
    return ShareStartResult(id: 'share-1', expiresAt: DateTime.utc(2026, 10, 13, 20), reached: contactIds.length, unreachable: const []);
  }

  @override
  Future<void> updateShare(String id, GeoFix geo, {List<List<double>> path = const [], String? mode}) async {
    _check();
    if (shareUpdateError != null) throw shareUpdateError!;
    shareUpdates.add((id: id, geo: geo, path: path, mode: mode));
  }

  @override
  Future<void> stopShare(String id) async {
    _check();
    shareCalls.add('stop');
  }

  @override
  Future<DateTime> extendShare(String id, double hours) async {
    _check();
    return DateTime.utc(2026, 10, 13, 21);
  }

  List<ShareInfo> sharesNow = const [];
  @override
  Future<List<ShareInfo>> activeShares() async {
    _check();
    return sharesNow;
  }

  List<ShareRecord> shareHistoryNow = const [];
  @override
  Future<List<ShareRecord>> shareHistory() async {
    _check();
    return shareHistoryNow;
  }
}

class FakeLocation implements LocationSource {
  GeoFix? current = GeoFix(lat: 6.5244, lon: 3.3792, accuracyM: 10, at: DateTime.utc(2026, 10, 13, 12));
  @override
  Future<GeoFix?> fix({required bool highAccuracy, required Duration timeout}) async => current;
  @override
  Future<GeoFix?> lastKnown() async => current;
  @override
  Future<GeoFix?> preciseFix({Duration timeout = const Duration(seconds: 20)}) async => current;
  @override
  Stream<GeoFix> positions({double distanceFilterM = 5}) => const Stream.empty();
}

class FakeBattery implements BatterySource {
  int pct = 80;
  bool charging = false;
  @override
  Future<int> level() async => pct;
  @override
  Future<bool> isCharging() async => charging;
}

class Rig {
  Rig._(this.api, this.timers, this.sos, this.vault, this.location, this.battery, this.pending);
  final FakeApi api;
  final MemoryKeyValueStore pending;
  final FakeTimers timers;
  final SosController sos;
  final LocalPinVault vault;
  final FakeLocation location;
  final FakeBattery battery;

  static Future<Rig> create({
    bool dataSaver = false,
    MemoryKeyValueStore? pending,
    ContactStore? contacts,
    Future<void> Function(String body)? onOfflineAlert,
  }) async {
    final api = FakeApi();
    pending ??= MemoryKeyValueStore();
    final timers = FakeTimers();
    final location = FakeLocation();
    final battery = FakeBattery();
    // Few iterations: speed matters in tests, the algorithm is the same.
    final vault = LocalPinVault(MemoryKeyValueStore(), iterations: 100);
    await vault.save('1234', '4321');
    final sos = SosController(
      api: api,
      vault: vault,
      location: location,
      battery: battery,
      timers: timers,
      pending: pending,
      dataSaver: () => dataSaver,
      contacts: contacts,
      onOfflineAlert: onOfflineAlert,
    );
    return Rig._(api, timers, sos, vault, location, battery, pending);
  }
}

class FakeBridge implements NativeBridge {
  @override
  void onTrigger(void Function(TriggerType type) handler) {}
  @override
  Future<TriggerType?> takePendingTrigger() async => null;
  @override
  Future<void> startProtection(TriggerSettings settings) async {}
  @override
  Future<void> stopProtection() async {}
  @override
  Future<NativePermissions> permissions() async => const NativePermissions();
  @override
  Future<void> openSettings(String which) async {}
  @override
  Future<String?> lastNativeCrash({bool clear = true}) async => null;
  @override
  Future<List<Map<String, dynamic>>> exitInfo() async => const [];

  // v88 voice notes: the fake cannot record; null = honestly unsupported.
  @override
  Future<String?> startVoiceNote() async => null;

  @override
  Future<String?> stopVoiceNote() async => null;

  @override
  Future<double> voiceNoteLevel() async => 0;

  @override
  Future<bool> sendEmergencySms(String phone, String body) async => false;

  @override
  Future<void> startLocalSiren() async {}

  @override
  Future<void> stopLocalSiren() async {}
}
