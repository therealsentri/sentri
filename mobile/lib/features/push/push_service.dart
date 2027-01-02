import 'dart:async';
import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel, MissingPluginException, PlatformException;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../../core/net/api.dart';
import 'firebase_config.dart';

final _local = FlutterLocalNotificationsPlugin();

/// Set by the app shell so tapping a WhatsApp-style chat notification opens
/// the conversation directly.
void Function(String? payload)? onNotificationTap;

/// Every contact-facing notification vibrates in the same alarm rhythm, with the app
/// open or closed: SOS and duress, but also "Ada started sharing her location" - a
/// push Vic can miss silently while the phone is in a pocket. The channel plays at
/// the ALARM volume stream, so an emergency rings like an alarm clock would, even
/// when media volume is turned down.
///
/// v46: the pattern is stretched to about nine seconds of pulse-pause. The server
/// re-sends a live alert every 25 seconds, and each send re-posts the notification
/// (fresh sound + fresh vibration), so a long pattern keeps the phone buzzing for
/// most of that gap - close to the "keeps ringing until someone responds" feel,
/// with the app open or closed.
final _alarmPattern = Int64List.fromList([
  0, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200, 900, 200,
]);

final _channel = AndroidNotificationChannel(
  'sentri_alerts',
  'Sentri alerts',
  description: 'Emergency alerts from people who chose you as a contact.',
  importance: Importance.max,
  enableVibration: true,
  vibrationPattern: _alarmPattern,
  playSound: true,
  audioAttributesUsage: AudioAttributesUsage.alarm,
);

/// v46: the silent twin of the alerts channel. When someone responds or the alert
/// ends, the server sends the "clear" copy ON THIS CHANNEL with the same tag, and
/// Android replaces the ringing notification with this silent one - the alarm stops
/// the moment somebody is dealing with the alert, even if the app is not open.
final _quietChannel = AndroidNotificationChannel(
  'sentri_quiet',
  'Sentri updates',
  description: 'Quiet updates: an alert that stopped ringing because someone responded or it ended.',
  importance: Importance.defaultImportance,
  enableVibration: false,
  playSound: false,
);

/// Location-sharing updates are important but not an emergency, so they do not ring like one.
final _shareChannel = AndroidNotificationChannel(
  'sentri_shares',
  'Location sharing',
  description: 'When someone starts or stops sharing their location with you.',
  importance: Importance.high,
  enableVibration: true,
  vibrationPattern: _alarmPattern,
);

/// Health notes (heart-rate warnings, drink-water reminders): noticeable, but they never
/// ring like an emergency, because they are not one.
final _healthChannel = AndroidNotificationChannel(
  'sentri_health',
  'Health',
  description: 'Drink-water reminders and gentle heart-rate notes from your own Health tab.',
  importance: Importance.high,
  enableVibration: true,
);

/// v82: offline chat messages, delivered like the chats in other messaging apps. A
/// message from a nearby phone is noticeable the moment it lands, but it is a chat,
/// not an alarm - so it never rings like one. Emergency messages keep the alarm.
final _offlineChatChannel = AndroidNotificationChannel(
  'sentri_offline_chat',
  'Offline messages',
  description: 'Messages that arrived over Bluetooth or Wi-Fi Direct while the app was not open.',
  importance: Importance.high,
  enableVibration: true,
);

/// Posts a normal message notification for an offline chat message. [emergency]
/// keeps the full alarm path for wordless emergencies (an SOS relayed by phone).

/// One notification per alert: repeats of the same alert replace it (and ring again) instead of piling up.
int _idFor(Map<String, dynamic> data) => ((data['inboxId'] ?? data['sosId'] ?? data['text'] ?? '').toString().hashCode) & 0x7fffffff;

/// v85: who sent a chat push — the server puts the sender's display name in
/// `chatFrom`; without it the note simply says Sentri.
String _chatSenderName(Map<String, dynamic> data) {
  final n = data['chatFrom'];
  return n is String && n.trim().isNotEmpty ? n.trim() : 'Sentri';
}

/// Fixed ids so each kind can cancel or replace exactly itself.
const _waterId = 7201;
const _healthNoteId = 7202;

/// v43: the channel into the NATIVE water alarm chain (WaterReminderReceiver on
/// Android). A receiver the system itself wakes, which re-arms the next alarm before
/// returning, cannot be pruned by battery managers that used to cut the plugin's
/// pre-laid chain down to its first link.
const _waterNative = MethodChannel('ng.sentri/water');

/// The honest state of the drink-water reminder on this phone, as the app can verify it:
/// * [off] - the person has not chosen a pace (or chose "off").
/// * [ok] - the reminder really is scheduled and the phone allows notifications.
/// * [noPermission] - the phone blocks Sentri's notifications entirely.
/// * [notScheduled] - notifications are allowed but the recurring alarm could not
///   be placed on the phone's alarm system at all.
enum WaterStatus { off, ok, noPermission, notScheduled }

/// Checks what actually became of the reminder on this phone instead of assuming it
/// works: is the notification permission granted, and is the reminder (native alarm
/// or a link of the plugin chain) still among the phone's pending scheduled alarms.
/// v43: asks the NATIVE receiver first; the plugin-chain check below remains as the
/// fallback for older installs and non-Android platforms.
Future<WaterStatus> waterReminderStatus(int minutes) async {
  if (minutes <= 0) return WaterStatus.off;
  try {
    final m = await _waterNative.invokeMapMethod<String, dynamic>('status');
    if (m != null && ((m['minutes'] as num?) ?? 0) > 0) {
      // The native receiver still holds the pace and its next alarm.
      return m['notifications'] == true ? WaterStatus.ok : WaterStatus.noPermission;
    }
  } on MissingPluginException {
    // No native receiver in this build - fall back to the plugin chain below.
  } catch (_) {
    // A failed native readback falls through to the plugin check rather than
    // reporting a state nobody verified.
  }
  await _ensureLocal();
  try {
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    var enabled = true;
    try {
      final a = await android?.areNotificationsEnabled();
      if (a == false) enabled = false;
    } catch (_) {}
    if (!enabled) return WaterStatus.noPermission;
    var scheduled = false;
    try {
      final pending = await _local.pendingNotificationRequests();
      scheduled = pending.any((p) => p.id >= _waterChainFirst && p.id <= _waterChainLast);
    } catch (_) {}
    if (!scheduled) return WaterStatus.notScheduled;
    return WaterStatus.ok;
  } catch (_) {
    // If even the check fails, say the reminder is not verified rather than pretend.
    return WaterStatus.notScheduled;
  }
}

/// The drink-water reminder, rebuilt as a CHAIN of independent one-shot alarms.
///
/// Why: the plugin's repeating schedule (`periodicallyShowWithDuration`) turned out to
/// be the one part of this feature that no code could make trustworthy - on several
/// phone brands it never fires at all, with every permission granted. So the app now
/// lays down its OWN chain: up to 48 separate one-shot alarms on the phone's alarm
/// system (alarm-clock mode, the one phone makers promise not to swallow), one per
/// interval. When one fires, the next one is already waiting. Every time the app
/// opens, the chain is topped back up - so a chain the phone partially purged is
/// refilled instead of dying. The pace and the reminder text (which carries the
/// language) live in every link's payload as a fingerprint; the pending list is read
/// back from the phone itself, so a chain with a different pace or language is torn
/// down and rebuilt, and a healthy chain is left strictly alone.
///
/// v42: the plugin is initialized HERE, on the water path, not only inside
/// PushService.start. That start bails out early when Firebase is not configured -
/// and a build where the Firebase config files were missing used to leave the
/// local-notifications plugin uninitialized for the whole session, so no scheduled
/// reminder could ever ring even with the chain dutifully laid. Scheduling no longer
/// depends on push being set up at all.
const _waterPayloadPrefix = 'water:';

/// The chain's fixed id range - 48 slots, far from the emergency and health-note ids.
const _waterChainFirst = 7300;
const _waterChainLast = 7347;
const _waterChainKeep = 24; // how many links are considered "enough" while topping up

bool _tzReady = false;

void _initTz() {
  if (_tzReady) return;
  tzdata.initializeTimeZones();
  _tzReady = true;
}

bool _localReady = false;

/// Initializes the local-notifications plugin once, no matter which path got here.
/// Idempotent in effect: initialize() is safe to call again (PushService.start calls
/// it too), it just re-registers the same callbacks.
Future<void> _ensureLocal() async {
  if (_localReady) return;
  _localReady = true;
  try {
    await _local.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_sentri'),
        iOS: DarwinInitializationSettings(),
      ),
      onDidReceiveNotificationResponse: (r) => onNotificationTap?.call(r.payload),
    );
  } catch (_) {
    // Nothing about this may break scheduling; the plugin can still be usable.
  }
}

/// Cancels every link of the plugin-based water chain (and the v36 repeating
/// schedule), so the native alarm chain can run alone without double reminders.
Future<void> _retireLegacyWaterChain() async {
  await _ensureLocal();
  try {
    for (var id = _waterChainFirst; id <= _waterChainLast; id++) {
      await _local.cancel(id);
    }
    await _local.cancel(_waterId);
  } catch (_) {}
}

Future<void> scheduleWaterReminder(int minutes, String title, String body) async {
  // v43, native-first: the self-perpetuating native alarm chain is the primary
  // scheduler - one alarm the system wakes a receiver for, which shows the
  // notification and re-arms the NEXT alarm itself. Battery managers that used to
  // prune the pre-laid plugin chain to its first link cannot touch this. The plugin
  // chain below remains as the fallback for builds without the native receiver.
  try {
    if (minutes <= 0) {
      await _waterNative.invokeMethod('cancel');
      await _retireLegacyWaterChain();
      return;
    }
    await _waterNative.invokeMethod('schedule', {'minutes': minutes, 'title': title, 'body': body});
    // Native scheduling took over: retire the old plugin links so two systems do
    // not ring at the same pace twice.
    await _retireLegacyWaterChain();
    return;
  } on MissingPluginException {
    // No native receiver in this build (older Android side, or a non-Android
    // platform): the plugin chain below is the scheduler.
  } catch (_) {
    // The native channel threw - fall through to the plugin chain so the habit
    // still has a working scheduler somewhere.
  }
  await _ensureLocal();
  const details = NotificationDetails(
    android: AndroidNotificationDetails(
      'sentri_health',
      'Health',
      channelDescription: 'Drink-water reminders and gentle heart-rate notes from your own Health tab.',
      importance: Importance.high,
      priority: Priority.high,
      channelShowBadge: true,
    ),
    iOS: DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
  );
  try {
    final fingerprint = minutes <= 0 ? null : '$_waterPayloadPrefix$minutes|$title|$body';
    // What is ACTUALLY pending on this phone right now - the durable truth, not
    // this session's memory of it.
    var pendingCount = 0;
    final pendingIds = <int>{};
    String? pendingPayload;
    try {
      final pending = await _local.pendingNotificationRequests();
      for (final p in pending) {
        final id = p.id;
        if (id >= _waterChainFirst && id <= _waterChainLast) {
          pendingCount++;
          pendingIds.add(id);
          pendingPayload ??= p.payload;
        }
      }
      if (pendingIds.isEmpty) {
        // A v36 install may still carry the old repeating schedule: find its payload too.
        for (final p in pending) {
          if (p.id == _waterId) {
            pendingPayload ??= p.payload;
            break;
          }
        }
      }
    } catch (_) {}
    if (minutes <= 0) {
      if (pendingCount > 0 || pendingPayload != null) {
        for (var id = _waterChainFirst; id <= _waterChainLast; id++) {
          await _local.cancel(id);
        }
        await _local.cancel(_waterId);
      }
      return;
    }
    final healthy = pendingPayload == fingerprint && pendingCount >= _waterChainKeep;
    if (healthy) {
      return; // the chain is stocked: leave its own clock running
    }
    final sameChain = pendingPayload == fingerprint && pendingCount > 0;
    if (!sameChain) {
      // Different pace or language (or a dead chain): tear the whole chain down first.
      for (var id = _waterChainFirst; id <= _waterChainLast; id++) {
        await _local.cancel(id);
      }
      await _local.cancel(_waterId);
    }
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(_healthChannel);
    if (!sameChain) {
      await android?.requestNotificationsPermission();
      // Exact alarms are finer-grained than the alarm-clock schedule, but some phones
      // deny them by default; asking keeps the reminder exact where the phone allows
      // it. A refusal must never block the reminder, so this is best effort.
      try {
        await android?.requestExactAlarmsPermission();
      } catch (_) {}
      // Battery savers on common phone brands silently drop scheduled reminders - the
      // classic "it never rings at all" case. Ask to be always allowed to run in the
      // background.
      try {
        if (!await Permission.ignoreBatteryOptimizations.isGranted) {
          await Permission.ignoreBatteryOptimizations.request();
        }
      } catch (_) {
        // Only ask when the platform supports the question; a refusal must never block the reminder.
      }
    }
    _initTz();
    // How many links to lay down: a fresh chain lays the FULL batch (48 x the pace -
    // a full day at the 30-minute pace); a top-up refills back up to [keep].
    final want = sameChain ? _waterChainKeep : 48;
    var slots = [for (var id = _waterChainFirst; id <= _waterChainLast; id++) if (!pendingIds.contains(id)) id];
    final now = DateTime.now();
    var placed = 0;
    // Links walk forward in whole paces from now. A top-up starts at two paces out:
    // a link for the immediate next slot is almost certainly still pending, and two
    // reminders ten minutes apart is noise.
    var offset = sameChain ? 2 : 1;
    for (final id in slots) {
      if (placed >= want) break;
      final at = now.add(Duration(minutes: minutes * offset));
      offset++;
      placed++;
      try {
        await _local.zonedSchedule(
          id,
          title,
          body,
          tz.TZDateTime.from(at, tz.UTC),
          details,
          payload: fingerprint,
          androidScheduleMode: AndroidScheduleMode.alarmClock,
          uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
        );
      } on PlatformException {
        // Some phones lock alarm-clock scheduling too: a gently inexact alarm still
        // keeps the habit - far better than a chain the phone refuses outright.
        try {
          await _local.zonedSchedule(
            id,
            title,
            body,
            tz.TZDateTime.from(at, tz.UTC),
            details,
            payload: fingerprint,
            androidScheduleMode: AndroidScheduleMode.inexact,
            uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
          );
        } catch (_) {}
      } catch (_) {}
    }
  } catch (_) {
    // A reminder that cannot be scheduled must never break the Health tab.
  }
}

/// Posts one of the designed Sentri notification cards (Duolingo-style) via
/// native RemoteViews. Falls back to a normal local notification on platforms
/// or test doubles without the native channel.
Future<void> showDesignedNote(
  String title,
  String body, {
  String tag = 'engagement',
  int progress = 0,
  bool urgent = false,
  String badge = '🔥',
  String level = 'YOUR PROGRESS',
}) async {
  try {
    await const MethodChannel('ng.sentri/native').invokeMethod<void>('showDesignedNotification', {
      'title': title,
      'body': body,
      'tag': tag,
      'progress': progress,
      'urgent': urgent,
      'badge': badge,
      'level': level,
    });
    return;
  } catch (_) {
    // Native channel unavailable: fall through to the plugin notification.
  }
  await _ensureLocal();
  try {
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(
      const AndroidNotificationChannel(
        'sentri_engagement',
        'Motivation',
        description: 'Playful nudges to top your friends\' leaderboard, using your real progress.',
        importance: Importance.defaultImportance,
      ),
    );
    if (await android?.areNotificationsEnabled() == false) return;
    await _local.show(
      _engagementNoteId,
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'sentri_engagement',
          'Motivation',
          channelDescription: 'Playful nudges to top your friends\' leaderboard, using your real progress.',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        ),
        iOS: DarwinNotificationDetails(interruptionLevel: InterruptionLevel.active),
      ),
    );
  } catch (_) {
    // Engagement notes are optional; never break the app.
  }
}

/// Duolingo-style leaderboard nudge with a real progress bar on the card.
Future<void> showEngagementNote(String title, String body, {int progress = 0, String badge = '🔥', String level = 'YOUR PROGRESS'}) =>
    showDesignedNote(title, body, tag: 'leaderboard', progress: progress, badge: badge, level: level);

/// Stores the latest real-data nudge for the native keep-alive alarm so
/// reminders arrive even when Sentri has not been opened for hours.
Future<void> cacheEngagementNudge(String title, String body, {int progress = 0, String badge = '🔥'}) async {
  try {
    await const MethodChannel('ng.sentri/native').invokeMethod<void>('cacheNudge', {
      'title': title,
      'body': body,
      'progress': progress,
      'badge': badge,
    });
  } catch (_) {}
}

/// Any inbox item (battery, alert, location share, health note) gets a designed
/// phone notification the moment it arrives, not only when the app is opened.
Future<void> showInboxPhoneNotification(String title, String body, {bool urgent = false, String tag = 'inbox'}) =>
    showDesignedNote(title, body, tag: tag, urgent: urgent);

const int _engagementNoteId = 424245;

/// A one-off health note (for example a heart-rate warning): same channel as the water
/// reminder, noticeable but calm, and it replaces the previous note instead of piling up.
Future<void> showHealthNote(String title, String body) async {
  await showDesignedNote(title, body, tag: 'health');
  await _ensureLocal();
  try {
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(_healthChannel);
    final android2 = await android?.areNotificationsEnabled() ?? true;
    if (android2 == false) return;
    await _local.show(
      _healthNoteId,
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'sentri_health',
          'Health',
          channelDescription: 'Drink-water reminders and gentle heart-rate notes from your own Health tab.',
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
      ),
    );
  } catch (_) {
    // Nothing about health notes may break the app.
  }
}

/// Removes the ringing notification of an alert that has been answered or has ended.
Future<void> cancelAlertNotification(String inboxId) {
  _stopAlertRepeat();
  return _local.cancel(inboxId.hashCode & 0x7fffffff);
}

// ---- watches (v41) ----
// A paired Wear OS watch mirrors the phone's notifications automatically - that
// is Android, not an app feature. So the Watches screen has no pairing code of
// its own to get wrong: it explains this, and rings one harmless test ping so
// the person can watch it arrive on their wrist and know the pipe works.

/// A harmless test notification, sent from the Watches screen. Seeing it
/// mirror onto the paired watch proves the alert path reaches the wrist.
const _watchNoteId = 424242;

Future<void> showWatchTestNote(String title, String body) async {
  try {
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(
      AndroidNotificationChannel(
        'sentri_watch',
        'Watches',
        description: 'The test ping from the Watches screen, so you can see it arrive on your paired watch.',
        importance: Importance.defaultImportance,
      ),
    );
    final enabled = await android?.areNotificationsEnabled() ?? true;
    if (enabled == false) return;
    await _local.show(
      _watchNoteId,
      title,
      body,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'sentri_watch',
          'Watches',
          channelDescription: 'The test ping from the Watches screen, so you can see it arrive on your paired watch.',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        ),
        iOS: DarwinNotificationDetails(interruptionLevel: InterruptionLevel.active),
      ),
    );
  } catch (_) {
    // A test ping must never break anything.
  }
}

// ---- an alert does not ring once and die: it nags until someone deals with it ----
// Some phone makers strip the system "insistent" flag, so the sound and vibration stop
// after one round. This app does not trust that: while an emergency alert is live and
// unanswered, the notification is re-issued on a timer, and every re-issue plays the
// alarm sound and the vibration again. Nothing here is dismissible in between.
//
// The nagging never gives up while the alert is live: the first hour it re-rings every
// 30 seconds; after that it keeps re-ringing every 3 minutes, indefinitely, until the
// alert is attended to (answered, or a "clear"/end arrives). The notification itself
// stays on the phone the whole time.

Timer? _alertRepeat;
int? _alertRepeatId;
int _alertRepeatCount = 0;
const _alertRepeatEvery = Duration(seconds: 30);
const _alertRepeatFast = 120; // the first hour: a ring every 30 seconds
const _alertRepeatSlow = Duration(minutes: 3); // after that: a ring every 3 minutes, forever

void _stopAlertRepeat() {
  _alertRepeat?.cancel();
  _alertRepeat = null;
  _alertRepeatId = null;
  _alertRepeatCount = 0;
}

void _beginAlertRepeat(int id, Map<String, dynamic> data, NotificationDetails details, {bool persistent = true}) {
  _stopAlertRepeat();
  _alertRepeatId = id;
  _alertRepeatCount = 0;
  _alertRepeat = Timer.periodic(_alertRepeatEvery, (_) async {
    if (_alertRepeatId != id) return; // a newer alert or an end took over
    _alertRepeatCount++;
    // Emergencies never give up: past the fast hour, one ring every 3 minutes,
    // forever, until somebody deals with the alert. A share start keeps the
    // old bound - it insisted for the first hour, then let the person be.
    if (_alertRepeatCount > _alertRepeatFast) {
      if (!persistent) return _stopAlertRepeat();
      if (_alertRepeatCount % 6 != 0) return; // 3-minute cadence on the same timer
    }
    try {
      await _local.show(id, 'Sentri', data['text'] as String?, details);
    } catch (_) {
      // A failed ring again must never crash the app; the next tick tries once more.
    }
  });
}

NotificationDetails _urgentDetails() {
  return NotificationDetails(
    android: AndroidNotificationDetails(
      _channel.id,
      _channel.name,
      channelDescription: _channel.description,
      importance: Importance.max,
      priority: Priority.high,
      category: AndroidNotificationCategory.alarm,
      fullScreenIntent: true,
      enableVibration: true,
      vibrationPattern: _alarmPattern,
      visibility: NotificationVisibility.public,
      audioAttributesUsage: AudioAttributesUsage.alarm,
      ongoing: true,
      autoCancel: false,
      // FLAG_INSISTENT (4): the system itself repeats sound and vibration between re-issues.
      additionalFlags: Int32List.fromList([4]),
    ),
    iOS: const DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
  );
}

/// Shows the alert. The server sends data-only pushes, so the app builds the notification.
///
/// Every contact notice vibrates in the alarm rhythm, whether the app is open or closed:
/// SOS, duress, "phone went quiet" - and also a location share starting. Live alerts keep
/// re-issueing themselves until someone deals with them (emergencies cannot be swiped
/// away; a starting share stays dismissible but keeps re-ringing); a share stopping or a
/// "clear" removes the ringing quietly.
Future<void> showAlertNotification(Map<String, dynamic> data) async {
  // Offline alarms (incoming SOS SMS and mesh SOS) reach here without
  // PushService.start ever running — e.g. when Firebase is not configured or
  // there is no data connection. Make sure the plugin and the alarm channel
  // exist before showing the notification.
  await _ensureLocal();
  try {
    final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(_channel);
    await android?.createNotificationChannel(_shareChannel);
    await android?.createNotificationChannel(_quietChannel);
  } catch (_) {}
  final kind = data['kind'];
  final text = data['text'];
  if (kind == 'clear' || kind == 'share_stop') {
    _stopAlertRepeat();
    await _local.cancel(_idFor(data));
    return;
  }
  if (text is! String || text.isEmpty) return;
  // v85: a chat message is a chat, not an alarm - the sender's name on the
  // offline-chat channel, exactly like a normal messaging notification.
  if (kind == 'chat') {
    await showOfflineChatNote(_chatSenderName(data), text);
    return;
  }
  // A live emergency is urgent from the VERY FIRST ring: alarm category, full-screen
  // intent, alarm-volume sound and the insistent flag. (An earlier version showed the
  // first ring with the milder share details and only escalated 30 seconds later -
  // the most important seconds of the alert were also the quietest.)
  final urgent = kind == 'sos' || kind == 'duress' || kind == 'offline';
  final details = urgent ? _urgentDetails() : _shareStartDetails();
  final id = _idFor(data);
  try {
    await _local.show(id, 'Sentri', text, details);
  } catch (_) {
    // A failed notification must never crash the app.
    return;
  }
  if (urgent) {
    _beginAlertRepeat(id, data, _urgentDetails());
  } else if (kind == 'share_start') {
    // keep insisting until the person opens it or the share ends - one hour of
    // fast ringing, then the person is left in peace (it is not an emergency).
    _beginAlertRepeat(id, data, details, persistent: false);
  }
}

/// A share starting is the moment a push must interrupt: the person may need to open the
/// map, not just glance at a badge. It vibrates in the alarm rhythm and re-rings like a
/// live alert, but it stays on the location-sharing channel.
NotificationDetails _shareStartDetails() {
  return NotificationDetails(
    android: AndroidNotificationDetails(
      _shareChannel.id,
      _shareChannel.name,
      channelDescription: _shareChannel.description,
      importance: Importance.high,
      priority: Priority.high,
      enableVibration: true,
      vibrationPattern: _alarmPattern,
    ),
    iOS: const DarwinNotificationDetails(interruptionLevel: InterruptionLevel.timeSensitive),
  );
}

/// v82: an offline chat message that arrived over Bluetooth / Wi-Fi Direct posts a normal
/// message notification, the way WhatsApp and Telegram announce a text - who sent it, what
/// it says - without ringing like an emergency. An emergency keeps the full alarm.
Future<void> showOfflineChatNote(String from, String body, {bool emergency = false, DateTime? at}) async {
  final text = body.trim();
  if (text.isEmpty) return;
  // Recent messages only: an old queued or historical text must never pop up
  // as a new notification later.
  if (at != null && DateTime.now().difference(at) > const Duration(minutes: 2)) return;
  final sender = from.isEmpty ? 'Sentri' : from;
  // WhatsApp-style: ONE conversation notification per sender, updated on each
  // new message instead of creating a separate notification for every text.
  final id = ('sentri.chat.$sender').hashCode & 0x7fffffff;
  final style = MessagingStyleInformation(
    Person(name: 'You'),
    messages: [Message(text, DateTime.now(), Person(name: sender))],
    conversationTitle: sender,
    groupConversation: false,
  );
  try {
    await _ensureLocal();
    await _local.show(
      id,
      sender,
      text,
      NotificationDetails(
        android: AndroidNotificationDetails(
          emergency ? 'sentri_offline_chat' : _offlineChatChannel.id,
          emergency ? 'Offline messages' : _offlineChatChannel.name,
          channelDescription: _offlineChatChannel.description,
          importance: emergency ? Importance.max : Importance.high,
          priority: emergency ? Priority.max : Priority.high,
          enableVibration: true,
          vibrationPattern: emergency ? _alarmPattern : null,
          category: AndroidNotificationCategory.message,
          styleInformation: style,
          groupKey: 'sentri_chats',
          setAsGroupSummary: false,
          channelShowBadge: true,
          autoCancel: true,
          visibility: NotificationVisibility.public,
        ),
        iOS: DarwinNotificationDetails(
          interruptionLevel: emergency ? InterruptionLevel.critical : InterruptionLevel.active,
          categoryIdentifier: 'sentri_chat',
        ),
      ),
      payload: sender,
    );
  } catch (_) {
    // A notification must never break the chat.
  }
}

/// Runs when a push arrives while the app is closed. Must be a top-level function.
@pragma('vm:entry-point')
Future<void> sentriBackgroundPush(RemoteMessage m) async {
  await Firebase.initializeApp(options: Platform.isIOS ? kFirebaseIosOptions : kFirebaseAndroidOptions);
  // v47: _ensureLocal, not an Android-only initialize - on iOS the handler now
  // runs too (the server sends the same messages to iPhones), and the darwin
  // settings must be registered for a local clear/notification to show there.
  // The Android channel creation below stays null-safe on iOS via ?.
  await _ensureLocal();
  final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  await android?.createNotificationChannel(_channel);
  await android?.createNotificationChannel(_shareChannel);
  await android?.createNotificationChannel(_quietChannel);
  await android?.createNotificationChannel(_offlineChatChannel);
  // v46: emergency pushes now carry a notification copy that ANDROID itself shows -
  // instantly, with no app code involved, which is how an alert reaches a phone whose
  // app is closed in about a second. When the tray already showed this message
  // (`tray: '1'` on an emergency kind), showing it again here would post a SECOND
  // ring, so the handler steps aside. Non-tray kinds, and every "clear"/"share_stop",
  // are still handled here: a clear must keep working (it stops the local nag and
  // cancels the notification on this phone) even when this handler runs.
  final kind = m.data['kind'];
  final urgent = kind == 'sos' || kind == 'duress' || kind == 'offline';
  if (m.data['tray'] == '1' && urgent) return;
  await showAlertNotification(m.data);
}

/// Registers for push and keeps the server's copy of this phone's token current.
///
/// Push is optional. If the Firebase config files are missing, or the user says no, this logs and
/// does nothing. Contacts then see alerts only when they open the app.
class PushService {
  PushService(this._api, {this.onAlert, this.onChat});

  /// v85: called when a chat message arrives, so the chat screen refreshes at once.
  final void Function()? onChat;
  final SentriApi _api;

  /// Called when a push arrives while the app is open, so the message bar updates at once.
  final void Function()? onAlert;
  StreamSubscription<String>? _refresh;
  StreamSubscription<RemoteMessage>? _foreground;

  Future<void> start() async {
    try {
      await Firebase.initializeApp(options: Platform.isIOS ? kFirebaseIosOptions : kFirebaseAndroidOptions);
    } catch (e) {
      debugPrint('Push disabled: Firebase is not configured ($e)');
      return;
    }
    try {
      final fm = FirebaseMessaging.instance;
      await _local.initialize(const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_stat_sentri'),
        iOS: DarwinInitializationSettings(),
      ));
      await _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(_channel);
      await _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(_shareChannel);
      await _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(_quietChannel);
      await _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.createNotificationChannel(_offlineChatChannel);
      final perm = await fm.requestPermission(alert: true, badge: false, sound: true, criticalAlert: false);
      if (perm.authorizationStatus == AuthorizationStatus.denied) return;

      FirebaseMessaging.onBackgroundMessage(sentriBackgroundPush);
      _foreground = FirebaseMessaging.onMessage.listen((m) {
        unawaited(showAlertNotification(m.data));
        if (m.data['kind'] == 'chat') onChat?.call();
        onAlert?.call();
      });
      FirebaseMessaging.onMessageOpenedApp.listen((_) => onAlert?.call());

      final token = await fm.getToken();
      if (token != null) await _send(token);
      _refresh = fm.onTokenRefresh.listen((t) => unawaited(_send(t)));
    } catch (e) {
      debugPrint('Push setup failed: $e');
    }
  }

  Future<void> _send(String token) async {
    try {
      await _api.savePushToken(token);
    } catch (_) {
      // Offline or signed out: the next start or token refresh tries again.
    }
  }

  void dispose() {
    _refresh?.cancel();
    _foreground?.cancel();
  }
}
