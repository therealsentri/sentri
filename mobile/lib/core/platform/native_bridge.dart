import 'package:flutter/services.dart';

/// How an emergency was triggered. Matches the server's `trigger` values.
enum TriggerType { floating, volume, shake, power, widget, resume }

class TriggerSettings {
  const TriggerSettings({
    this.shake = true,
    this.volume = true,
    this.power = false,
    this.floating = true,
    this.shakeSensitivity = 1.0,
    this.presses = 4,
  });
  final bool shake;
  final bool volume;

  /// Screen on/off heuristic. Best effort; off by default because it can misfire.
  final bool power;
  final bool floating;

  /// 0.5 (harder to trigger) .. 1.5 (easier).
  final double shakeSensitivity;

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

  TriggerSettings copyWith({bool? shake, bool? volume, bool? power, bool? floating, double? shakeSensitivity, int? presses}) =>
      TriggerSettings(
        shake: shake ?? this.shake,
        volume: volume ?? this.volume,
        power: power ?? this.power,
        floating: floating ?? this.floating,
        shakeSensitivity: shakeSensitivity ?? this.shakeSensitivity,
        presses: presses ?? this.presses,
      );

  Map<String, Object> toMap() => {
        'shake': shake,
        'volume': volume,
        'power': power,
        'floating': floating,
        'shakeSensitivity': shakeSensitivity,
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

  /// A trigger that launched or woke the app (cold start from a shake, tile tap, etc.).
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

  /// Texts every number through the mobile network (no internet). Returns how
  /// many messages actually left the phone — 0 when SEND_SMS was refused.
  Future<int> sendSms(List<String> numbers, String body);

  /// v88 voice notes: MediaRecorder on the phone, writing an m4a into the
  /// app's cache dir. Concrete (not abstract) so test doubles need no stub:
  /// the default honestly reports "unsupported" and the chat shows a note.
  /// Returns the recording path, or null when the mic is busy/unavailable.
  Future<String?> startVoiceNote() async => null;

  /// Stops the recording and returns the file's path (the bytes are read from
  /// it), or null when nothing was recorded.
  Future<String?> stopVoiceNote() async => null;
}

class MethodChannelBridge implements NativeBridge {
  MethodChannelBridge() {
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'onTrigger') {
        final t = _parse(call.arguments as String?);
        if (t != null) _handler?.call(t);
      }
      return null;
    });
  }

  static const _ch = MethodChannel('ng.sentri/native');
  void Function(TriggerType)? _handler;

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
  Future<int> sendSms(List<String> numbers, String body) async =>
      await _ch.invokeMethod<int>('sendSms', {'numbers': numbers, 'body': body}) ?? 0;

  @override
  Future<String?> startVoiceNote() async => _ch.invokeMethod<String>('startVoiceNote');

  @override
  Future<String?> stopVoiceNote() async => _ch.invokeMethod<String>('stopVoiceNote');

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
