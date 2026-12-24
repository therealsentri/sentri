import 'package:flutter/services.dart';

/// How an emergency was triggered. Matches the server's `trigger` values.
enum TriggerType { floating, volume, shake, power, widget, resume }

class TriggerSettings {
  const TriggerSettings({
    // v90p: the shake trigger is REMOVED at the owner's request — it fired
    // emergencies by itself. The remaining gestures are deliberate: volume
    // presses, power presses, the floating button and the in-app hold.
    this.volume = true,
    this.power = false,
    this.floating = true,
    this.presses = 4,
  });
  final bool volume;

  final bool power;
  final bool floating;

  /// v44: how many power-button presses the alert waits for. The person picks
  /// their own number (3..6) so they stay conscious of when the alert goes off;
  /// anything outside the range is clamped on the way through.
  final int presses;

  int get clampedPresses {
    final p = presses;
    if (p < 3) return 3;
    if (p > 6) return 6;
    return p;
  }

  TriggerSettings copyWith({bool? volume, bool? power, bool? floating, int? presses}) =>
      TriggerSettings(
        volume: volume ?? this.volume,
        power: power ?? this.power,
        floating: floating ?? this.floating,
        presses: presses ?? this.presses,
      );

  Map<String, Object> toMap() => {
        'volume': volume,
        'power': power,
        'floating': floating,
        'presses': clampedPresses,
      };
}

class NativePermissions {
  const NativePermissions({
    this.overlay = false,
    this.accessibility = false,
    this.batteryUnrestricted = false,
    this.backgroundLocation = false,
  });
  final bool overlay;
  final bool accessibility;
  final bool batteryUnrestricted;

  /// "Allow all the time": needed to send the position while the phone is locked.
  final bool backgroundLocation;
}

/// The seam between Dart and the platform code (Kotlin on Android, Swift on iOS).
/// Tests use a fake; the real one is [MethodChannelBridge].
abstract class NativeBridge {
  /// Called whenever the OS-level trigger fires while the app is running.
  void onTrigger(void Function(TriggerType type) handler);

  /// A trigger that launched or woke the app (cold start from a tile tap, etc.).
  Future<TriggerType?> takePendingTrigger();

  /// Starts (or reconfigures) the always-on protection service. No-op on iOS.
  Future<void> startProtection(TriggerSettings settings);
  Future<void> stopProtection();

  Future<NativePermissions> permissions();

  /// 'overlay' | 'accessibility' | 'battery' | 'app'
  Future<void> openSettings(String which);

  /// The newest uncaught Java/Kotlin stack, or null. Clear it only when the
  /// report is actually being shown, so nothing is read and lost.
  Future<String?> lastNativeCrash({bool clear = true});

  /// Why the process died last time (Android 11+ ApplicationExitInfo) — the
  /// only record that survives a SIGNAL crash in native code.
  Future<List<Map<String, dynamic>>> exitInfo();

  /// v88 voice notes: MediaRecorder on the phone, writing an m4a into the
  /// app's cache dir. Concrete (not abstract) so test doubles need no stub:
  /// the default honestly reports "unsupported" and the chat shows a note.
  /// Returns the recording path, or null when the mic is busy/unavailable.
  Future<String?> startVoiceNote() async => null;

  /// Stops the recording and returns the file's path (the bytes are read from
  /// it), or null when nothing was recorded.
  Future<String?> stopVoiceNote() async => null;

  /// Live microphone level (0..1) while recording, from MediaRecorder's
  /// maxAmplitude. Returns 0 when unsupported or silent.
  Future<double> voiceNoteLevel() async => 0;

  /// Sends one emergency SMS using the phone's carrier signal (no mobile data
  /// needed). Returns true only when the carrier accepted the text — it is NOT
  /// a delivery confirmation. Concrete so test doubles need no stub.
  Future<bool> sendEmergencySms(String phone, String body) async => false;

  /// Starts / stops the ongoing high-priority local siren after a real offline
  /// emergency (never during the cancel window or on a duress PIN).
  Future<void> startLocalSiren() async {}
  Future<void> stopLocalSiren() async {}
}

/// Concrete defaults for the incoming-SOS-SMS path. An extension (rather than
/// new interface members) keeps `FakeBridge implements NativeBridge` compiling
/// without stubs, while [MethodChannelBridge] supplies the real platform path.
extension IncomingSosBridge on NativeBridge {
  /// Registers a handler for an "SOS via Sentri" text that arrived over the
  /// carrier signal with no mobile data while the app was running.
  void onIncomingSos(void Function(String from, String body) handler) {}

  /// Returns an incoming SOS text that arrived before Dart started (or null),
  /// so the app can raise the alarm on cold start.
  Future<Map<String, dynamic>?> takePendingSos() async => null;
}

class MethodChannelBridge implements NativeBridge {
  MethodChannelBridge() {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'onTrigger') {
        final t = _parse(call.arguments as String?);
        if (t != null) _handler?.call(t);
      } else if (call.method == 'onIncomingSos') {
        final m = call.arguments as Map<dynamic, dynamic>?;
        if (m != null) {
          onIncomingSos?.call('${m['from'] ?? ''}', '${m['body'] ?? ''}');
        }
      }
      return null;
    });
  }

  static const _ch = MethodChannel('ng.sentri/native');
  void Function(TriggerType)? _handler;

  /// Set by the app shell: raised the moment an SOS text arrives while Dart runs.
  void Function(String from, String body)? onIncomingSos;

  static TriggerType? _parse(String? s) {
    for (final t in TriggerType.values) {
      if (t.name == s) return t;
    }
    return null;
  }

  @override
  void onTrigger(void Function(TriggerType type) handler) => _handler = handler;

  @override
  Future<TriggerType?> takePendingTrigger() async => _parse(await _ch.invokeMethod<String>('takePendingTrigger'));

  @override
  Future<void> startProtection(TriggerSettings s) => _ch.invokeMethod<void>('startProtection', s.toMap());

  @override
  Future<void> stopProtection() => _ch.invokeMethod<void>('stopProtection');

  @override
  Future<NativePermissions> permissions() async {
    final m = await _ch.invokeMapMethod<String, bool>('permissions') ?? const {};
    return NativePermissions(
      overlay: m['overlay'] ?? false,
      accessibility: m['accessibility'] ?? false,
      batteryUnrestricted: m['battery'] ?? false,
      backgroundLocation: m['backgroundLocation'] ?? false,
    );
  }

  @override
  Future<void> openSettings(String which) => _ch.invokeMethod<void>('openSettings', which);

  @override
  Future<String?> lastNativeCrash({bool clear = true}) async =>
      _ch.invokeMethod<String>('lastNativeCrash', {'clear': clear});

  @override
  Future<String?> startVoiceNote() async => _ch.invokeMethod<String>('startVoiceNote');

  @override
  Future<String?> stopVoiceNote() async => _ch.invokeMethod<String>('stopVoiceNote');

  @override
  Future<double> voiceNoteLevel() async => ((await _ch.invokeMethod<num>('voiceLevel')) ?? 0).toDouble();

  @override
  Future<bool> sendEmergencySms(String phone, String body) async =>
      (await _ch.invokeMethod<bool>('sendEmergencySms', {'phone': phone, 'body': body})) ?? false;

  @override
  Future<void> startLocalSiren() => _ch.invokeMethod<void>('startLocalSiren');

  @override
  Future<void> stopLocalSiren() => _ch.invokeMethod<void>('stopLocalSiren');

  @override
  Future<Map<String, dynamic>?> takePendingSos() async {
    final m = await _ch.invokeMapMethod<dynamic, dynamic>('takePendingSos');
    if (m == null) return null;
    return m.map((k, v) => MapEntry('$k', v));
  }

  @override
  Future<List<Map<String, dynamic>>> exitInfo() async {
    final list = await _ch.invokeListMethod<Map<dynamic, dynamic>>('exitInfo');
    return [for (final e in list ?? const []) {
      'timestamp': (e['timestamp'] as num?)?.toInt() ?? 0,
      'reason': (e['reason'] as num?)?.toInt() ?? 0,
      'subreason': (e['subreason'] as num?)?.toInt() ?? -1,
      'description': e['description'] as String? ?? '',
    }];
  }
}
