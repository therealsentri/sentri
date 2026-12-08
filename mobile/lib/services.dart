import 'dart:async';
import 'dart:io' show Platform;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show ValueListenable, debugPrint;
import 'package:flutter/services.dart' show rootBundle;

import 'core/config.dart';
import 'core/i18n/i18n.dart';
import 'core/net/api.dart';
import 'core/phone.dart';
import 'core/platform/native_bridge.dart';
import 'core/profile.dart';
import 'core/settings.dart';
import 'core/theme.dart';
import 'core/storage/key_value_store.dart';
import 'core/timers.dart';
import 'features/battery/battery.dart';
import 'features/battery/low_battery_alerter.dart';
import 'features/chat/chat_controller.dart';
import 'features/checkin/checkin_controller.dart';
import 'features/health/health_controller.dart';
import 'features/health/awards.dart';
import 'features/health/exercise_controller.dart';
import 'features/inbox/inbox_controller.dart';
import 'features/location/location.dart';
import 'features/offline/nearby_transport.dart';
import 'features/offline/ble_mesh_transport.dart';
import 'features/offline/meshtastic_transport.dart';
import 'features/offline/offline_mesh.dart';
import 'features/offline/offline_message.dart';
import 'features/offline/offline_transport.dart';
import 'features/offline/satellite_transport.dart';
import 'features/offline/udp_lan_transport.dart';
import 'features/police/police_directory.dart';
import 'features/share/share_controller.dart';
import 'features/onboarding/onboarding_controller.dart';
import 'features/push/push_service.dart';
import 'features/sos/contact_people.dart';
import 'features/sos/local_pin_vault.dart';
import 'features/sos/sos_controller.dart';

/// Builds and wires everything once at start-up.
class AppServices {
  AppServices._({
    required this.store,
    required this.session,
    required this.api,
    required this.i18n,
    required this.bridge,
    required this.vault,
    required this.contacts,
    required this.people,
    required this.settings,
    required this.sos,
    required this.lowBattery,
    required this.health,
    required this.awards,
    required this.exercise,
    required this.onboarding,
    required this.location,
    required this.inbox,
    required this.share,
    required this.checkin,
    required this.profile,
    required this.waking,
    required this.offline,
  });

  final KeyValueStore store;
  final Session session;
  final SentriApi api;
  final I18n i18n;
  final NativeBridge bridge;
  final LocalPinVault vault;
  final ContactStore contacts;

  /// Names and drawn guardian characters for the contacts (saved on this phone only).
  final ContactPeople people;
  final AppSettings settings;
  final SosController sos;
  final LowBatteryAlerter lowBattery;

  /// The Health tab's watch: heart-rate readings, drink-water reminders, nearby hospitals and gyms.
  final HealthController health;

  /// Exercise awards: the badges earned for milestones and broken records.
  final AwardStore awards;

  /// The exercise engine: live walk/run/bike tracking with steps, distance and history.
  final ExerciseController exercise;

  final OnboardingController onboarding;
  final LocationSource location;
  final InboxController inbox;
  final ShareController share;

  /// The "Check on me" watch: a timed safety check that raises a full alert when missed.
  final CheckInController checkin;

  /// The person's own name and photo, kept on this phone (the name also goes to the server).
  final Profile profile;

  /// True while the app waits for a sleeping server to wake up.
  final ValueListenable<bool> waking;

  /// v81: real device-to-device messaging with no internet (Bluetooth /
  /// Wi-Fi Direct). Emergency alerts, queued messages and acknowledgements
  /// all flow through here when the data network is down.
  final OfflineMesh offline;

  /// The police directory, loaded once; the SOS screen and alert screens use it to show who to call.
  final Future<PoliceDirectory> police = rootBundle.loadString('assets/directory/police_directory.json').then(PoliceDirectory.parse).catchError((_) => PoliceDirectory(const []));
  StreamSubscription<List<ConnectivityResult>>? _net;
  void Function()? _settingsListener;
  bool _wasOnboarded = false;
  late final PushService _push = PushService(api, onAlert: () => unawaited(inbox.refresh()));

  /// v85: chats with emergency contacts — server store-and-forward plus the
  /// nearby mesh, with honest delivery ticks. v86: mesh messages are routed to
  /// the right CONTACT via this phone's own number hash.
  late final ChatController chat = ChatController(
    api: api,
    store: store,
    offline: offline,
    selfName: offline.deviceName,
    selfPhoneHash: () {
      final p = normalizePhone(settings.lastPhone);
      return p == null ? '' : phoneHash(p);
    }(),
    // v88: when the server cannot be reached, a text message goes out as a
    // plain SMS through the SIM — the real no-data rail, short or international.
    sendSms: (numbers, body) => bridge.sendSms(numbers, body),
    // v88: voice notes record through the phone's own mic (MediaRecorder).
    voiceStart: () => bridge.startVoiceNote(),
    voiceStop: () => bridge.stopVoiceNote(),
  );

  static Future<AppServices> create() async {
    final store = SecureKeyValueStore();
    final session = Session(store);
    await session.load();
    final settings = AppSettings(store);
    await settings.load();
    ThemeChoice.mode.value = ThemeChoice.parse(settings.theme);
    ThemeChoice.persist = (n) => settings.update(theme: n);

    final i18n = I18n();
    await i18n.init(settings.language);

    final httpApi = HttpSentriApi(baseUrl: AppConfig.safeApiBaseUrl, session: session);
    final SentriApi api = httpApi;
    final bridge = MethodChannelBridge();
    final vault = LocalPinVault(store);
    final contacts = ContactStore(store);
    final people = ContactPeople(store);
    const timers = RealTimers();
    final location = GeolocatorSource();
    final battery = BatteryPlusSource();

    // v81: the offline mesh is built before SOS so an emergency can be handed
    // to nearby phones as well as to the contacts by SMS. Six rails (v84)
    // stand beside each other: Nearby (Bluetooth + Wi-Fi Direct), the BitChat-
    // style Bluetooth advertise mesh, the Wi-Fi broadcast for a shared hotspot,
    // Meshtastic (kilometres per hop when a LoRa node is paired), the satellite
    // gateway slot, and SMS. The first rail that is actually available carries
    // the message; the queue keeps trying until one does.
    final offline = OfflineMesh(
      store: OfflineMessageStore(store),
      deviceName: 'Sentri ${session.userId == null ? 'phone' : session.userId!.substring(0, 4)}',
      // v89: my own phone hash, so the relay knows which chain messages are
      // mine to open, answer and ack — and which are just passing through.
      selfPhoneHash: () {
        final p = normalizePhone(settings.lastPhone);
        return p == null ? '' : phoneHash(p);
      }(),
      transports: <OfflineTransport>[NearbyTransport(), BleMeshTransport(), UdpLanTransport(), MeshtasticTransport(), SatelliteTransport()],
      // BitChat relays up to 7 hops; match that, so a chains of phones truly
      // extends the reach.
      maxHops: 7,
      // Like other messaging apps: an offline chat message that arrives while
      // the app is not open still posts a notification, with the sender's name.
      onIncomingMessage: (m) => unawaited(showOfflineChatNote(m.sender, m.body, emergency: m.isEmergency || m.kind == 'offline')),
    );

    final sos = SosController(
      api: api,
      vault: vault,
      location: location,
      battery: battery,
      timers: timers,
      pending: store,
      dataSaver: () => settings.dataSaver,
      contacts: contacts,
      // The offline rail: when the data network is down, the emergency goes to
      // the contacts by SMS straight through the mobile network.
      sendSms: (numbers, body) => bridge.sendSms(numbers, body),
      // v81: the same alert is also offered to nearby phones over Bluetooth /
      // Wi-Fi Direct. Nothing is claimed unless a device actually accepts it.
      onOfflineAlert: (body) async {
        await offline.send(body, kind: 'sos');
      },
    );

    final inbox = InboxController(
      api,
      store: store,
      onOver: cancelAlertNotification,
      onUrgent: (e) => showAlertNotification({'kind': e.kind, 'text': e.text, 'inboxId': e.id}),
    );
    // Show already-received alerts immediately, even before the network is back.
    unawaited(inbox.restore());
    final share = ShareController(api: api, location: location, battery: battery, timers: timers, store: store, dataSaver: () => settings.dataSaver);

    final checkin = CheckInController(sos: sos, timers: timers, store: store);

    final profile = Profile(store);
    await profile.load();

    final lowBattery = LowBatteryAlerter(
      api: api,
      battery: battery,
      location: location,
      timers: timers,
    );

    final health = HealthController(
      api: api,
      settings: settings,
      location: location,
      i18n: i18n,
    );

    final awards = AwardStore(store);
    final exercise = ExerciseController(store: store, location: location, awards: awards);

    final onboarding = OnboardingController(
      api: api,
      i18n: i18n,
      session: session,
      keyStore: store,
      vault: vault,
      contacts: contacts,
      settings: settings,
      bridge: bridge,
      countryCode: AppConfig.defaultCountryCode,
      platform: Platform.isIOS ? 'ios' : 'android',
    );
    // If the server says it no longer knows this phone, start sign-in again instead of failing quietly.
    httpApi.onSessionExpired = () => unawaited(onboarding.sessionExpired());
    await onboarding.resume();

    final s = AppServices._(
      store: store,
      session: session,
      api: api,
      i18n: i18n,
      bridge: bridge,
      vault: vault,
      contacts: contacts,
      people: people,
      settings: settings,
      sos: sos,
      lowBattery: lowBattery,
      health: health,
      awards: awards,
      exercise: exercise,
      onboarding: onboarding,
      location: location,
      inbox: inbox,
      share: share,
      checkin: checkin,
      profile: profile,
      waking: httpApi.waking,
      offline: offline,
    );
    // Start waking a sleeping server now, so it is ready by the time the person taps anything.
    unawaited(httpApi.prewarm());
    await s._start();
    return s;
  }

  Future<void> _start() async {
    // OS-level triggers (Android: shake, volume, power, floating button, quick-settings tile;
    // iOS: App Intent / Shortcut) arrive here.
    // An alert that never reached the server (phone restarted, app killed) is sent first of all.
    // One replay, once, on app start. Native no longer sends "resume" on every
    // service restart / keep-alive tick, so a stored alert cannot loop.
    if (settings.onboarded) unawaited(sos.resumePending().catchError((e, s) => debugPrint('resume: $e\n$s')));
    bool wasOffline = true;
    DateTime? lastConnectivityAction;
    _net = Connectivity().onConnectivityChanged.listen((r) {
      final online = r.any((c) => c != ConnectivityResult.none);
      final transition = online && wasOffline;
      wasOffline = !online;
      if (!online || !transition) return; // ignore WiFi/mobile handoffs
      final now = DateTime.now();
      final last = lastConnectivityAction;
      if (last != null && now.difference(last) < const Duration(seconds: 2)) return;
      lastConnectivityAction = now;
      sos.networkRestored();
      // v81: a returning connection is a chance to deliver anything that was
      // waiting on the offline mesh.
      unawaited(offline.retryPending());
      final a = api;
      if (a is HttpSentriApi) unawaited(a.prewarm());
      unawaited(inbox.refresh());
    });
    bridge.onTrigger((t) {
      // "resume" is no longer produced natively; keep the branch harmless.
      if (t.name == 'resume') return;
      unawaited(sos.trigger(t.name).catchError((e, s) => debugPrint('trigger ${t.name}: $e\n$s')));
    });
    try {
      final pending = await bridge.takePendingTrigger();
      if (pending != null) {
        if (pending.name == 'resume') unawaited(sos.resumePending().catchError((e, s) => debugPrint('resume pending: $e\n$s')));
        else unawaited(sos.trigger(pending.name).catchError((e, s) => debugPrint('pending: $e\n$s')));
      }
    } catch (_) {
      // MissingPluginException must not abort the rest of startup.
    }
    // A "check on me" window armed before the app last closed re-arms (or fires if it just ended).
    if (settings.onboarded) unawaited(checkin.resume());

    // Protection is the app's whole purpose: the triggers stay armed even when the session has
    // slipped (for example after the server restarted), so help always works.
    try {
      await bridge.startProtection(settings.triggers);
    } catch (e) {
      // A refused foreground-service start (device policy, OEM restriction) must not
      // block the whole app from opening: the next app open or settings change retries it.
      debugPrint('startProtection: $e');
    }
    if (settings.onboarded) {
      lowBattery.start();
      health.start();
      unawaited(offline.start());
      unawaited(exercise.load());
      unawaited(awards.load());
      unawaited(_push.start());
      unawaited(chat.start());
      unawaited(inbox.refresh());
      unawaited(share.resume());
    }
    _wasOnboarded = settings.onboarded;
    _settingsListener = () {
      // Only a real false -> true transition (finishing sign-in) starts the
      // background workers. Any other settings edit must not restart them.
      if (settings.onboarded && !_wasOnboarded) {
        lowBattery.start();
        health.start();
        unawaited(offline.start());
        unawaited(_push.start());
        unawaited(chat.start());
      }
      _wasOnboarded = settings.onboarded;
    };
    settings.addListener(_settingsListener!);
  }

  Future<void> dispose() async {
    await _net?.cancel();
    if (_settingsListener != null) settings.removeListener(_settingsListener!);
    lowBattery.stop();
    unawaited(offline.stop());
    chat.stop();
    health.dispose();
    exercise.dispose();
    awards.dispose();
    checkin.dispose();
    sos.dispose();
    share.dispose();
  }
}
