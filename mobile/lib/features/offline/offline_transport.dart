import 'offline_message.dart';

/// A device-to-device transport. Deliberately tiny: the mesh owns the queue,
/// the acks and the retry logic, so a transport can be swapped or fail without
/// taking the messaging system down with it.
abstract class OfflineTransport {
  /// Shown in the UI: 'Nearby (Bluetooth / Wi-Fi Direct)', 'Simulation', ...
  String get name;

  /// True once the transport has actually started, never a guess.
  bool get isAvailable;

  /// v85: WHY the rail is (not) up, in plain words. A transport that failed
  /// start must say here what the phone is missing — denied permission,
  /// Bluetooth off, no node paired — so the screen can offer the exact fix.
  String get statusNote => isAvailable ? 'Ready' : 'Unavailable';

  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  });

  Future<void> stop();

  /// Hands a message to every device within reach. False means nothing left
  /// the phone (out of range, permission denied, radio off, unsupported API).
  Future<bool> send(OfflineMessage message);
}

/// A transport that never came up — kept so the UI can say plainly that the
/// method is unavailable instead of hiding the row or lying about success.
class UnavailableTransport implements OfflineTransport {
  const UnavailableTransport({this.reason = 'Not available on this device'});
  final String reason;
  @override
  String get name => reason;
  @override
  String get statusNote => reason;
  @override
  bool get isAvailable => false;
  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<bool> send(OfflineMessage message) async => false;
}
