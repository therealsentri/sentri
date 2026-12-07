import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// Wi-Fi broadcast travel: messages go out as UDP broadcasts on the local
/// network, so two phones that share ONE connection - even the phone's OWN
/// hotspot - exchange them instantly with no data plan and no server. Briar
/// and BitChat both run a LAN channel beside Bluetooth for exactly this reason:
/// Wi-Fi moves more bytes per second, so a chain of phones can carry more.
///
/// A phone cannot create an Android hotspot from Flutter principe, so the
/// in-app hint tells the person the one manual step (Settings → Hotspot on on
/// one of the phones); after that every text and alert flows Automatically.
///
/// Honesty rules unchanged: success is only true when a broadcast actually
/// left the phone, and a closed port or a denied network still leaves the
/// message queued (offered to Nearby, Bluetooth mesh, SMS, satellite).
class UdpLanTransport implements OfflineTransport {
  UdpLanTransport({
    this.port = 8434,
    this.broadcastInterval = const Duration(milliseconds: 80),
    this.repeats = 3,
  });

  final int port;
  final Duration broadcastInterval;

  /// UDP is lossy, so each message is broadcast more than once; receivers
  /// deduplicate by id, so repeats never double-deliver.
  final int repeats;

  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  bool _started = false;
  List<InternetAddress> _broadcasts = const [];

  void Function(OfflineMessage)? _onMessage;
  void Function(String)? _onFound;
  void Function(String)? _onLost;

  @override
  String get name => 'Wi-Fi broadcast (LAN/hotspot)';

  @override
  bool get isAvailable => _started;

  /// v85: the real reason when it is not up.
  String _note = 'Not started yet';
  @override
  String get statusNote =>
      isAvailable ? 'Ready only over a shared Wi-Fi or hotspot — turn the hotspot on to reach the other phone' : _note;

  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    _onMessage = onMessage;
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      _sub = socket.listen((event) {
        final packet = socket.receive();
        if (packet == null) return;
        try {
          final decoded = jsonDecode(utf8.decode(packet.data));
          if (decoded is! Map<String, dynamic>) return;
          if (decoded['t'] != 'sentri.offline' || decoded['v'] != 1) return;
          _onMessage?.call(OfflineMessage.fromWire(decoded));
        } catch (_) {
          // A malformed packet is dropped, never allowed to crash.
        }
      }, onError: (e) => debugPrint('udp lan receive error: $e'));
      _socket = socket;

      // Collect the Broadcast address of every interface, so messages follow
      // the actual Wi-Fi/hotspot the phone is on (not just one route).
      final broadcasts = <InternetAddress>{};
      for (final iface in await NetworkInterface.list()) {
        for (final addr in iface.addresses) {
          if (addr.type != InternetAddressType.IPv4) continue;
          if (addr.isLoopback) continue;
          final parts = addr.address.split('.');
          if (parts.length != 4) continue;
          broadcasts.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
        }
      }
      _broadcasts = broadcasts.toList();
      _started = true;
    } catch (e) {
      debugPrint('udp lan start skipped: $e');
      _started = false;
      _note = 'No local network to broadcast on right now';
    }
  }

  @override
  Future<void> stop() async {
    _started = false;
    try {
      await _sub?.cancel();
      _socket?.close();
    } catch (_) {}
    _sub = null;
    _socket = null;
  }

  @override
  Future<bool> send(OfflineMessage message) async {
    if (!_started) return false;
    final socket = _socket;
    if (socket == null) return false;
    final data = Uint8List.fromList(utf8.encode(jsonEncode(message.toWire())));
    bool left = false;
    for (var r = 0; r < repeats; r++) {
      for (final addr in _broadcasts) {
        try {
          final sent = socket.send(data, addr, port);
          if (sent >= 0) left = true;
        } catch (e) {
          debugPrint('udp lan send failed: $e');
        }
      }
      // Also announce to the subnet-local multicast group, so phones whose
      // broadcast address differs still hear us on 224.0.2.83.
      try {
        final sent = socket.send(data, InternetAddress('224.0.2.83'), port);
        if (sent >= 0) left = true;
      } catch (e) {
        debugPrint('udp lan multicast send failed: $e');
      }
      if (r < repeats - 1) await Future<void>.delayed(broadcastInterval);
    }
    return left;
  }
}
