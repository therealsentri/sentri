import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:nearby_connections/nearby_connections.dart';
import 'package:permission_handler/permission_handler.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// Real offline transport: Android Nearby Connections uses Bluetooth and
/// Wi-Fi Direct underneath and switches between them on its own. There is no
/// internet connection involved and no server in the path.
///
/// Nothing here reports success unless the plugin actually accepted the bytes.
class NearbyTransport implements OfflineTransport {
  NearbyTransport({Nearby? nearby, this.serviceId = 'ng.sentri.offline.v1'})
      : _nearby = nearby ?? Nearby();

  final Nearby _nearby;
  final String serviceId;
  final Map<String, String> _names = <String, String>{};
  bool _started = false;

  @override
  String get name => 'Nearby (Bluetooth / Wi-Fi Direct)';

  @override
  bool get isAvailable => _started;

  /// v85: the real reason this rail is not up, for the screen.
  String _note = 'Not started yet';
  @override
  String get statusNote => isAvailable ? 'Ready — nearby phones appear within ~30 m' : _note;

  void Function(OfflineMessage)? _onMessage;
  void Function(String)? _onFound;
  void Function(String)? _onLost;

  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    _onMessage = onMessage;
    _onFound = onDeviceFound;
    _onLost = onDeviceLost;
    try {
      await _nearby.stopAllEndpoints();
      await _nearby.stopDiscovery();
      await _nearby.stopAdvertising();
    } catch (_) {
      // A previous session may never have been closed. Starting must still work.
    }
    // v85 FIX: Nearby Connections on Android 12+ fails SILENTLY when the
    // Bluetooth runtime permissions are never asked — discovery never ran and
    // the screen showed 'Nearby devices: 0' with nothing actually started.
    // The app asks for the exact permissions it runs on here, every start.
    _note = 'Asking for permissions…';
    try {
      final scan = await Permission.bluetoothScan.request();
      final adv = await Permission.bluetoothAdvertise.request();
      final conn = await Permission.bluetoothConnect.request();
      if (scan.isDenied || adv.isDenied || conn.isDenied) {
        _note = 'Nearby Devices permission denied — allow it in Settings → Apps → Sentri → Permissions';
        return;
      }
    } catch (_) {
      // Older plugin/OS support: never block the start on this one request.
    }
    try {
      final loc = await Permission.locationWhenInUse.request();
      if (loc.isPermanentlyDenied) {
        _note = 'Location permission needed for discovery on this Android version';
        return;
      }
    } catch (_) {}
    try {
      final advertised = await _nearby.startAdvertising(
        deviceName,
        Strategy.P2P_CLUSTER,
        serviceId: serviceId,
        onConnectionInitiated: (id, info) {
          _names[id] = info.endpointName;
          unawaited(_accept(id));
        },
        onConnectionResult: (id, status) {
          if (status == Status.CONNECTED) _onFound?.call(_names[id] ?? id);
        },
        onDisconnected: (id) {
          final n = _names.remove(id) ?? id;
          _onLost?.call(n);
        },
      );
      final discovering = await _nearby.startDiscovery(
        deviceName,
        Strategy.P2P_CLUSTER,
        serviceId: serviceId,
        onEndpointFound: (id, endpointName, foundService) {
          if (foundService != serviceId) return;
          _names[id] = endpointName;
          unawaited(_nearby.requestConnection(
            deviceName,
            id,
            onConnectionInitiated: (peerId, info) {
              _names[peerId] = info.endpointName;
              unawaited(_accept(peerId));
            },
            onConnectionResult: (peerId, status) {
              if (status == Status.CONNECTED) _onFound?.call(_names[peerId] ?? peerId);
            },
            onDisconnected: (peerId) {
              final n = _names.remove(peerId) ?? peerId;
              _onLost?.call(n);
            },
          ).catchError((_) => false));
        },
        onEndpointLost: (id) {
          if (id == null) return;
          final n = _names.remove(id);
          if (n != null) _onLost?.call(n);
        },
      );
      _started = advertised && discovering;
      if (!_started) {
        _note = 'Bluetooth or location is off — turn both on, then tap Start again';
        if (!advertised) debugPrint('nearby: advertising declined');
        if (!discovering) debugPrint('nearby: discovery declined');
      }
    } catch (e) {
      // Missing plugin, denied permission, no Bluetooth, an unsupported API
      // level: report the real reason, stay usable elsewhere.
      _started = false;
      _note = 'Nearby could not start ($e)';
      debugPrint('nearby start skipped: $e');
    }
  }

  Future<void> _accept(String id) async {
    try {
      await _nearby.acceptConnection(
        id,
        onPayLoadRecieved: (endpointId, payload) {
          final bytes = payload.bytes;
          if (bytes == null) return;
          try {
            final decoded = jsonDecode(utf8.decode(bytes));
            if (decoded is! Map<String, dynamic>) return;
            if (decoded['t'] != 'sentri.offline' || decoded['v'] != 1) return;
            _onMessage?.call(OfflineMessage.fromWire(decoded));
          } catch (_) {
            // A malformed or foreign payload is dropped, never allowed to crash.
          }
        },
      );
    } catch (e) {
      debugPrint('nearby accept skipped: $e');
    }
  }

  @override
  Future<void> stop() async {
    _started = false;
    try {
      await _nearby.stopAllEndpoints();
      await _nearby.stopDiscovery();
      await _nearby.stopAdvertising();
    } catch (_) {}
    _names.clear();
  }

  @override
  Future<bool> send(OfflineMessage message) async {
    if (!_started || _names.isEmpty) return false;
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(message.toWire())));
    var sent = false;
    for (final id in _names.keys.toList()) {
      try {
        await _nearby.sendBytesPayload(id, bytes);
        sent = true;
      } catch (_) {
        // One dead endpoint must not stop the others; the mesh keeps the message.
      }
    }
    return sent;
  }
}
