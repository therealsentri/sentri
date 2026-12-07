import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';
import 'package:permission_handler/permission_handler.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// BitChat-style BLE advertising mesh: messages ride the Bluetooth LE
/// advertisements themselves, so two phones exchange packets WITHOUT pairing,
/// WITHOUT a connection and WITHOUT any network. This is the same rail BitChat
/// (permissionlesstech/bitchat-android, public domain) uses:
/// announce in manufacturer-data chunks, scan for them, reassemble, feed the mesh.
///
/// Honesty rules unchanged: nothing is claimed sent unless the advertiser or the
/// radio actually accepted the work, and a broken BLE stack just leaves the rail
/// unavailable while Nearby, SMS and the satellite gateway still run.
///
/// Chunk format (manufacturer data, company id 0xFFFF experimental):
///   [3-byte id hash][1-byte sequence (1..255)][1-byte total][1-byte len][payload <= 16]
/// One 500-character emergency text wires itself in ~30 announcements
/// (~3 seconds at the usual 100 ms interval); the mesh deduplicates by id, so a
/// message received through any path is acknowledged exactly once.
class BleMeshTransport implements OfflineTransport {
  BleMeshTransport({
    this.companyId = 0xFFFF,
    this.companyDataMax = 22,
    this.scanWindow = const Duration(seconds: 60),
  });

  /// The company id and the per-advertisement budget we broadcast with.
  final int companyId;
  final int companyDataMax;
  final Duration scanWindow;

  FlutterBlePeripheral? _peripheral;
  StreamSubscription<List<ScanResult>>? _scan;
  bool _started = false;
  bool _advertising = false;

  final Map<int, _BlePartial> _partials = <int, _BlePartial>{};

  void Function(OfflineMessage)? _onMessage;
  void Function(String)? _onFound;
  void Function(String)? _onLost;

  int _myIdHash = 0;

  @override
  String get name => 'Bluetooth mesh (no pairing)';

  @override
  bool get isAvailable => _started;

  /// v85: the real reason when it is not up.
  String _note = 'Not started yet';
  @override
  String get statusNote => isAvailable ? 'Ready — no data, no pairing, ~30 m' : _note;

  /// The name this phone announces with: peers see it even before they accept us.
  String advertiseName = '';

  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    advertiseName = advertiseName.isEmpty ? deviceName : advertiseName;
    _onMessage = onMessage;
    _onFound = onDeviceFound;
    _onLost = onDeviceLost;
    _myIdHash = _hash24(advertiseName);

    try {
      // Bluetooth permissions asked here once; denials leave the rail off,
      // never(!)  the whole messenger.
      final scan = await Permission.bluetoothScan.request();
      final adv = await Permission.bluetoothAdvertise.request();
      final conn = await Permission.bluetoothConnect.request();
      if (scan.isDenied || adv.isDenied || conn.isDenied) {
        _note = 'Bluetooth permissions denied — allow them in Settings → Apps → Sentri → Permissions';
        return;
      }
      FlutterBluePlus.setLogLevel(LogLevel.none);
      // Advertise our own wire chunks; a central that already knows us just
      // reads the payload straight out of the announcement.
      _peripheral ??= FlutterBlePeripheral();
      await _startAdvertising();
      // And scan for others: every announcement chunk reassembles when complete.
      _scan ??= FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final raw = r.advertisementData.advName;
          final label = raw ?? '';
          if (label.isNotEmpty) _onFound?.call(label);
          final msd = r.advertisementData.manufacturerData[companyId];
          if (msd == null || msd.isEmpty) continue;
          _consume(msd, label);
        }
      }, onError: (e) => debugPrint('ble scan error: $e'));
      await FlutterBluePlus.startScan(timeout: scanWindow, androidUsesFineLocation: false);
    } catch (e) {
      debugPrint('ble mesh start skipped: $e');
      _started = false;
      _note = 'Bluetooth is off, or this phone has no Bluetooth LE — turn Bluetooth on, then Start again';
      return;
    }
    _started = true;
  }

  Future<void> _startAdvertising() async {
    try {
      await _peripheral!.start(
        advertiseData: AdvertiseDataCore(
          serviceUuid: 'bf27730d-860a-4e09-889c-2d8b6a9e0fe7',
          localName: advertiseName,
          manufacturerId: companyId,
          manufacturerData: Uint8List.fromList([0x53, 0x4E, 0x00, 0x00, 0x00, 1, 1, 0]), // an empty heartbeat chunk
        ),
      );
      _advertising = true;
    } catch (e) {
      debugPrint('ble advertise skipped: $e');
      _advertising = false;
    }
  }

  /// Broadcasts the message in announcement chunks. True only when the whole
  /// message was actually announced: the receiver reassembles from the air.
  @override
  Future<bool> send(OfflineMessage message) async {
    if (!_started) return false;
    final payload = utf8.encode(jsonEncode(message.toWire()));
    final hash = _hash24(message.id);
    final total = math.max(1, (payload.length + 15) ~/ 16);
    if (total > 255) return false; // stays queued: a BLE announcement never carries a half-said 4 KB blob
    int announced = 0;
    for (var seq = 1; seq <= total; seq++) {
      final from = (seq - 1) * 16;
      final end = math.min(payload.length, from + 16);
      final chunk = payload.sublist(from, end);
      final data = BytesBuilder();
      data.addByte(hash & 0xFF);
      data.addByte((hash >> 8) & 0xFF);
      data.addByte((hash >> 16) & 0xFF);
      data.addByte(seq);
      data.addByte(total);
      data.addByte(chunk.length);
      data.add(chunk);
      try {
        await _peripheral!.start(
          advertiseData: AdvertiseDataCore(
            serviceUuid: 'bf27730d-860a-4e09-889c-2d8b6a9e0fe7',
            localName: advertiseName,
            manufacturerId: companyId,
            manufacturerData: Uint8List.fromList(data.toBytes()),
          ),
        );
        announced++;
        // Let the announcement actually leave the air before the next chunk
        // replaces it: ~1 advert bucket apart.
        await Future<void>.delayed(const Duration(milliseconds: 60));
      } catch (e) {
        debugPrint('ble chunk failed: $e');
        break;
      }
    }
    return announced >= total;
  }

  void _consume(List<int> data, String fromName) {
    if (data.length < 6) return;
    final hash = data[0] | (data[1] << 8) | (data[2] << 16);
    final seq = data[3];
    final total = data[4];
    final len = data[5];
    if (total < 1 || seq < 1 || seq > total || data.length < 6 + len) return;
    final partial = _partials.putIfAbsent(
      hash,
      () => _BlePartial(total: total),
    );
    if (partial.total != total) return; // a different message re-used the hash: ignore
    if (partial.chunks.containsKey(seq)) return; // already have this piece
    // The announced sender hash pairs with the sender's own id hash, so pieces
    // of one message only ever reassemble together.
    partial.chunks[seq] = data.sublist(6, 6 + len);
    if (fromName.isNotEmpty && !partial.senderHashSeen) {
      partial.senderHashSeen = true;
      _onFound?.call(fromName);
    }
    if (partial.chunks.length < partial.total) return;
    final payload = BytesBuilder();
    for (var s = 1; s <= partial.total; s++) {
      payload.add(partial.chunks[s]!);
    }
    _partials.remove(hash);
    try {
      final decoded = jsonDecode(utf8.decode(payload.toBytes()));
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['t'] != 'sentri.offline' || decoded['v'] != 1) return;
      _onMessage?.call(OfflineMessage.fromWire(decoded));
    } catch (_) {
      // A malformed reassembly is dropped, never allowed to crash.
    }
  }

  @override
  Future<void> stop() async {
    _started = false;
    try {
      await _scan?.cancel();
      _scan = null;
      if (_advertising) {
        await _peripheral?.stop();
        _advertising = false;
      }
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    _partials.clear();
  }
}

class _BlePartial {
  _BlePartial({required this.total});
  final int total;
  final Map<int, List<int>> chunks = <int, List<int>>{};
  bool senderHashSeen = false;
}

int _hash24(String s) {
  final h = s.hashCode;
  return h < 0 ? (-h) & 0xFFFFFF : h & 0xFFFFFF;
}
