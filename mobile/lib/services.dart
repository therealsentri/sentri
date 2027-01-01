import 'dart:async';
import 'dart:io' show Platform;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show ValueListenable, debugPrint;
import 'package:flutter/services.dart' show rootBundle;
import 'package:permission_handler/permission_handler.dart';

import 'core/config.dart';
import 'core/contact_names.dart';
import 'core/contacts_restore.dart';
import 'core/crypto/device_keys.dart';
import 'core/i18n/i18n.dart';
import 'core/net/api.dart';
import 'core/phone.dart';
import 'core/platform/native_bridge.dart';
import 'core/profile.dart';
import 'core/settings.dart';
import 'core/theme.dart';
import 'core/storage/key_value_store.dart';
import 'core/user_data_backup.dart';
import 'core/timers.dart';
import 'features/battery/battery.dart';
import 'features/billing/premium_state.dart';
import 'features/battery/low_battery_alerter.dart';
import 'features/chat/chat_controller.dart';
import 'features/checkin/checkin_controller.dart';
import 'features/health/health_controller.dart';
import 'features/health/awards.dart';
import 'features/health/exercise_controller.dart';
import 'features/health/leaderboard_nudges.dart';
import 'features/health/progress_sync.dart';
import 'features/inbox/inbox_controller.dart';
import 'features/location/location.dart';
import 'features/offline/offline_mesh.dart';
import 'features/offline/offline_message.dart';
import 'features/offline/offline_transport.dart';
import 'features/police/police_directory.dart';
import 'features/share/share_controller.dart';
import 'features/onboarding/onboarding_controller.dart';
import 'features/push/push_service.dart';
import 'features/sos/contact_people.dart';
import 'features/sos/local_pin_vault.dart';
import 'features/sos/sos_controller.dart';

/// Builds and wires everything once at start-up.
class AppServices {
  /// The one live instance, set the moment [create] finishes building it. The
  /// session-expired closure reads this: inside the static factory no instance
  /// exists yet, but a session cannot expire before one does either.
  static AppServices? _liveServices;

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
    required this.nudges,
    required this.onboarding,
    required this.location,
    required this.inbox,
    required this.share,
    required this.checkin,
    required this.profile,
    required this.waking,
    required this.offline,
    required this.userBackup,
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

  /// Playful, real-data nudges to top the friends' leaderboard.
  final LeaderboardNudges nudges;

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

  /// The offline message outbox. With no active transports it holds messages
  /// locally and never claims delivery; offline SOS uses carrier SMS instead.
  final OfflineMesh offline;

  /// v92f: encrypted cloud backup of phone-only preferences and history.
  final UserDataBackup userBackup;

  /// The police directory, loaded once; the SOS screen and alert screens use it to show who to call.
  final Future<PoliceDirectory> police = rootBundle.loadString('assets/directory/police_directory.json').then(PoliceDirectory.parse).catchError((_) => PoliceDirectory(const []));
  StreamSubscription<List<ConnectivityResult>>? _net;
  Timer? _premiumTimer;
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
    // v88: voice notes record through the phone's own mic (MediaRecorder).
    voiceStart: () => bridge.startVoiceNote(),
    voiceStop: () => bridge.stopVoiceNote(),
    voiceLevel: () => bridge.voiceNoteLevel(),
    onIncomingMessage: (sender, body) => unawaited(showOfflineChatNote(sender, body)),
    // An incoming mesh SOS is a full alarm, never a chat bubble or chat note.
    onIncomingEmergency: (body, from) async {
      await showAlertNotification({'kind': 'sos', 'text': body});
    },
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

    final httpApi = HttpSentriApi(
      baseUrl: AppConfig.safeApiBaseUrl,
      // v90x: api.sentri.com.ng first when the render.com address is blocked.
      fallbackBaseUrls: AppConfig.apiFallbackUrls.split(',').map((u) => u.trim()).toList(),
      session: session,
    );
    final SentriApi api = httpApi;
    final bridge = MethodChannelBridge();
    final vault = LocalPinVault(store);
    final contacts = ContactStore(store);
    final people = ContactPeople(store);
    const timers = RealTimers();
    final location = GeolocatorSource();
    final battery = BatteryPlusSource();

    // v90p: the Bluetooth/Wi-Fi/Meshtastic rails are GONE - the owner removed
    // them. With zero active transports the mesh object is only a local outbox;
    // what actually leaves an offline phone is plain carrier SMS plus the
    // server's store-and-forward push as soon as data returns.
    final offline = OfflineMesh(
      store: OfflineMessageStore(store),
      deviceName: 'Sentri ${session.userId == null ? 'phone' : session.userId!.substring(0, 4)}',
      // v89: my own phone hash, so the relay knows which chain messages are
      // mine to open, answer and ack — and which are just passing through.
      selfPhoneHash: () {
        final p = normalizePhone(settings.lastPhone);
        return p == null ? '' : phoneHash(p);
      }(),
      transports: const <OfflineTransport>[],
      // BitChat relays up to 7 hops; match that, so a chains of phones truly
      // extends the reach.
      maxHops: 7,
      // Like other messaging apps: an offline chat message that arrives while
      // the app is not open still posts a notification, with the sender's name.
      // A `kind == 'sos'` message is NOT a chat note — it raises the full alarm.
      onIncomingMessage: (m) {
        if (m.kind == 'sos' || m.isEmergency || m.kind == 'offline') {
          unawaited(showAlertNotification({'kind': 'sos', 'text': m.body}));
        } else {
          unawaited(showOfflineChatNote(m.sender, m.body));
        }
      },
    );

    // v92f: everything that lives only on this phone is backed up to the
    // encrypted server record, so a reinstall restores it.
    final userBackup = UserDataBackup(store: store, api: api);

    final sos = SosController(
      api: api,
      vault: vault,
      location: location,
      battery: battery,
      timers: timers,
      pending: store,
      dataSaver: () => settings.dataSaver,
      contacts: contacts,
      // Offline emergency: real carrier SMS to each saved contact (works with
      // no mobile data when there is signal), plus an ongoing local siren after
      // the cancel window. The outbox callback only queues locally: there are
      // no mesh transports, so nothing is claimed as handed to nearby phones.
      sms: (phone, body) => bridge.sendEmergencySms(phone, body),
      onSirenStart: () => bridge.startLocalSiren(),
      onSirenStop: () => bridge.stopLocalSiren(),
      onOfflineAlert: (body) async {
        await offline.send(body, kind: 'sos');
      },
    );

    final inbox = InboxController(
      api,
      store: store,
      onOver: cancelAlertNotification,
      onUrgent: (e) => showAlertNotification({'kind': e.kind, 'text': e.text, 'inboxId': e.id}),
      onNew: (e) async {
        if (e.urgent) return; // onUrgent raises the full emergency alarm
        final title = switch (e.kind) {
          'low_battery' => '🔋 Low battery alert',
          'share_start' => '📍 Live location',
          'share_stop' => '📍 Sharing ended',
          'health_alert' => '❤️ Health note',
          'chat' => '💬 New message',
          _ => 'Sentri',
        };
        await showInboxPhoneNotification(title, e.text, tag: 'inbox.${e.kind}');
      },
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
    final nudges = LeaderboardNudges(store: store, api: api, contactNames: ContactNames(store, api));
    late final ExerciseController exercise;
    exercise = ExerciseController(
      store: store,
      location: location,
      awards: awards,
      onHistorySaved: () async {
        await publishExerciseProgress(api: api, exercise: exercise, awards: awards);
        await nudges.maybeSend(exercise: exercise);
      },
    );

    // Load exercise history and awards immediately, before any network call,
    // so the Health history and badges are ready the moment the screen opens.
    unawaited(exercise.load());
    unawaited(awards.load());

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
    // v90p: the session NEVER ends. When the server no longer knows this
    // device, the phone quietly signs itself back in with its own number and
    // keys — the same account returns by phone number — instead of throwing
    // the person back into onboarding. The service instance does not exist
    // yet inside this static factory, so the closure reads it from the box
    // the moment it is built.
    httpApi.onSessionExpired = () {
      final s = _liveServices;
      if (s != null) unawaited(s._healSession());
    };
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
      nudges: nudges,
      onboarding: onboarding,
      location: location,
      inbox: inbox,
      share: share,
      checkin: checkin,
      profile: profile,
      waking: httpApi.waking,
      offline: offline,
      userBackup: userBackup,
    );
    _liveServices = s;
    // Start waking a sleeping server now, so it is ready by the time the person taps anything.
    unawaited(httpApi.prewarm());
    await s._start();
    return s;
  }

  Future<void> _start() async {
    // OS-level triggers (Android: volume, power, floating button, quick-settings tile;
    // iOS: App Intent / Shortcut) arrive here.
    // An alert that never reached the server (phone restarted, app killed) is sent first of all.
    // One replay, once, on app start. Native no longer sends "resume" on every
    // service restart / keep-alive tick, so a stored alert cannot loop.
    if (settings.onboarded) unawaited(sos.resumePending().catchError((e, s) => debugPrint('resume: $e\n$s')));
    // v92f: restore phone-only history/preferences from the encrypted backup
    // and upload anything this phone knows that the server does not yet have.
    if (settings.onboarded) {
      unawaited(userBackup.sync().then((_) => _restoreProfile()));
      unawaited(publishExerciseProgress(api: api, exercise: exercise, awards: awards).catchError((e, s) => debugPrint('progress: $e\n$s')));
      // The server is authoritative for emergency contacts: restore them into
      // contacts.v1 on every launch so offline SOS and contacts never forget.
      unawaited(restoreContactsFromServer(store: store, api: api).catchError((e, s) => debugPrint('contacts restore: $e\n$s')));
      nudges.start();
      // A monthly plan unlocks for 30 days, then locks on this clock even if
      // the app stays open or the server is slow to answer.
      _premiumTimer = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(PremiumState.refreshAndNotify()));
    }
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
      unawaited(_healSession());
      unawaited(PremiumState.refresh());
      // Retry anything still sitting in the local outbox.
      unawaited(offline.retryPending());
      unawaited(userBackup.sync().then((_) => _restoreProfile()));
      unawaited(publishExerciseProgress(api: api, exercise: exercise, awards: awards).catchError((e, s) => debugPrint('progress: $e\n$s')));
      unawaited(restoreContactsFromServer(store: store, api: api).catchError((e, s) => debugPrint('contacts restore: $e\n$s')));
      // Flush any chat messages waiting for data the moment it returns.
      unawaited(chat.refresh());
      unawaited(nudges.maybeSend(exercise: exercise));
      final a = api;
      if (a is HttpSentriApi) unawaited(a.prewarm());
      unawaited(inbox.refresh());
    });
    // Incoming carrier SMS is how an offline "SOS via Sentri" text from
    // another phone reaches this one, with no data connection. Hook the live
    // delivery path and drain anything cached while Dart was not running.
    final nativeBridge = bridge;
    if (nativeBridge is MethodChannelBridge) {
      nativeBridge.onIncomingSos = (from, body) => unawaited(
        showAlertNotification({'kind': 'sos', 'text': 'Emergency from $from: $body'}),
      );
    }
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
    try {
      final pendingSos = nativeBridge is MethodChannelBridge ? await nativeBridge.takePendingSos() : null;
      if (pendingSos != null) {
        final from = '${pendingSos['from'] ?? ''}';
        final body = '${pendingSos['body'] ?? ''}';
        if (body.isNotEmpty) {
          unawaited(showAlertNotification({'kind': 'sos', 'text': 'Emergency from $from: $body'}));
        }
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
        // A fresh install finishes sign-up HERE, not at app start: this is the
        // moment a returning phone number restores its backed-up history and
        // preferences from the encrypted server copy.
        unawaited(userBackup.sync());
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

  /// v90p: the session NEVER ends. When the server no longer knows this device
  /// (a restored or replaced database, a wiped store), the phone quietly signs
  /// itself back in with its own number and keys — the same account returns by
  /// Quietly rotates the saved refresh token after a confirmed server refusal.
  /// A loss of network NEVER logs the person out: `session.v1` and `onboarded`
  /// stay on the device across outages and app upgrades, and only deleting the
  /// app removes them. Retry happens on reconnect as well.
  /// Reloads the local profile after cloud restore, and falls back to the
  /// server's encrypted copy of the name so it is never forgotten.
  Future<void> _restoreProfile() async {
    await profile.reload();
    if (profile.name.isNotEmpty) return;
    try {
      final name = await api.fetchProfileName();
      if (name != null && name.isNotEmpty) await profile.setName(name);
    } catch (_) {}
  }

  Future<void> _healSession() async {
    try {
      final ok = await api.refreshSession();
      if (ok) {
        unawaited(_push.start());
        unawaited(chat.start());
      }
    } catch (_) {
      // Offline or a roaming proxy: keep the session and try again on reconnect.
    }
  }
}
