import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// Meshtastic LoRa transport: the phone talks to a paired Meshtastic node
/// over Bluetooth, and the node carries the text over its long-range LoRa
/// mesh - kilometres per hop, through walls and hills, with no internet and
/// no SIM. This is the kilometre tier of the offline messenger; the open
/// source stack behind it is meshtastic/firmware + meshtastic/Meshtastic-Android.
///
/// Radio protocol (the documented Client API, meshtastic/protobufs):
///  - BLE service 6BA1B218-… with two characteristics: `toradio` (write) and
///    `fromradio` (read/notify).
///  - A message goes out as ToRadio{ packet: MeshPacket{ to: broadcast,
///    decoded: Data{ portnum: TEXT_MESSAGE_APP(1), payload: utf8 text } } }.
///  - Incoming mesh texts arrive as FromRadio{ packet: MeshPacket{ decoded } };
///    portnum 1 again. The minimal wire decode below is enough.
///
/// Honesty rules unchanged: a message is marked sent only when the node
/// actually accepted the write; with no node paired this rail reports
/// unavailable and the mesh keeps offering the message to the other rails.
class MeshtasticTransport implements OfflineTransport {
  MeshtasticTransport({this.wantedName});

  /// When set, only a node advertising this Bluetooth name is used.
  final String? wantedName;

  BluetoothDevice? _node;
  BluetoothCharacteristic? _toradio;
  StreamSubscription<BluetoothConnectionState>? _connState;
  StreamSubscription<List<ScanResult>>? _scan;
  StreamSubscription<List<int>>? _notify;
  bool _connected = false;

  static final Guid _serviceId = Guid('6ba1b218-15a8-461f-9fa8-5dcae273eafd');
  static final Guid _toradioId = Guid('f75c76d2-129e-4dad-a1dd-7866124401e7');
  static final Guid _fromradioId = Guid('2c55e69e-4993-11ed-b878-0242ac120002');

  void Function(OfflineMessage)? _onMessage;
  void Function(String)? _onFound;
  void Function(String)? _onLost;

  @override
  String get name => 'Meshtastic (LoRa, kilometres)';

  @override
  bool get isAvailable => _connected;

  /// v85: the real reason when it is not up — the single most-asked question.
  String _note = 'No LoRa node paired';
  @override
  String get statusNote =>
      isAvailable ? 'Ready — kilometres per hop through the LoRa mesh' : _note;

  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    _onMessage = onMessage;
    _onFound = onDeviceFound;
    try {
      final perm = await Permission.bluetoothConnect.request();
      if (perm.isDenied) return;
      await FlutterBluePlus.setLogLevel(LogLevel.none);
      // A node already bonded to this phone is used straight away.
      for (final d in await FlutterBluePlus.systemDevices([_serviceId])) {
        if (wantedName != null && d.platformName != wantedName) continue;
        if (await _use(d)) return;
      }
      // Otherwise scan, filtered to the Meshtastic service itself.
      _scan ??= FlutterBluePlus.scanResults.listen((results) async {
        for (final r in results) {
          if (!_connected) await _use(r.device);
        }
      }, onError: (e) => debugPrint('meshtastic scan error: $e'));
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 15), androidUsesFineLocation: false, withServices: [_serviceId]);
    } catch (e) {
      debugPrint('meshtastic start skipped: $e');
      _connected = false;
    }
  }

  /// Opens the node's radio characteristic and listens. True when the node
  /// is genuinely usable for sends.
  Future<bool> _use(BluetoothDevice d) async {
    try {
      await d.connect(timeout: const Duration(seconds: 12));
      final services = await d.discoverServices();
      BluetoothCharacteristic? radio;
      for (final s in services) {
        if (s.uuid != _serviceId) continue;
        for (final c in s.characteristics) {
          if (c.uuid == _toradioId) radio = c;
        }
      }
      if (radio == null) return false;
      _toradio = radio;
      _node = d;
      _connected = true;
      final label = d.platformName.isEmpty ? 'Meshtastic node' : d.platformName;
      _onFound?.call(label);
      // The radio drops the connection when it powers down or walks away: the
      // rail then reports unavailable and the mesh keeps retrying.
      unawaited(_watch(d, label));
      await _listen(d);
      return true;
    } catch (e) {
      debugPrint('meshtastic node refused: $e');
      _connected = false;
      return false;
    }
  }

  Future<void> _watch(BluetoothDevice d, String label) async {
    _connState?.cancel();
    _connState = d.connectionState.listen((s) {
      final now = s == BluetoothConnectionState.connected;
      if (_connected && !now) {
        _connected = false;
        _toradio = null;
        _onLost?.call(label);
      }
    });
  }

  Future<void> _listen(BluetoothDevice d) async {
    try {
      final services = await d.discoverServices();
      for (final s in services) {
        if (s.uuid != _serviceId) continue;
        for (final c in s.characteristics) {
          if (c.uuid != _fromradioId) continue;
          await c.setNotifyValue(true);
          _notify?.cancel();
          _notify = c.onValueReceived.listen((raw) => _drain(raw), onError: (e) => debugPrint('meshtastic notify error: $e'));
        }
      }
    } catch (e) {
      debugPrint('meshtastic listen skipped: $e');
    }
  }

  /// Decodes the tiny subset of the wire format a mesh text needs: a
  /// FromRadio (field 2 = MeshPacket) whose Data (field 4) carries portnum
  /// (field 1) and payload (field 2). Anything else is ignored.
  void _drain(List<int> raw) {
    try {
      final text = decodeMeshtasticText(Uint8List.fromList(raw));
      if (text == null) return;
      // A mesh text becomes a broadcast message in the open thread, the
      // same way every other rail delivers.
      _onMessage?.call(OfflineMessage(
        id: 'mt-${DateTime.now().microsecondsSinceEpoch}-${math.Random().nextInt(1 << 30)}',
        body: text,
        createdAt: DateTime.now(),
        kind: 'text',
        sender: 'Meshtastic',
        thread: 'broadcast',
        status: OfflineDelivery.relayed,
        hops: 7,
      ));
    } catch (_) {
      // A malformed radio packet is dropped, never allowed to crash.
    }
  }

  @override
  Future<void> stop() async {
    _connected = false;
    try {
      await _notify?.cancel();
      await _connState?.cancel();
      await _scan?.cancel();
      await _node?.disconnect();
    } catch (_) {}
    _notify = null;
    _connState = null;
    _scan = null;
    _node = null;
    _toradio = null;
  }

  @override
  Future<bool> send(OfflineMessage message) async {
    final radio = _toradio;
    if (!_connected || radio == null) return false;
    // Over LoRa only the human text goes out (the phone-to-phone rails carry
    // the app's own acks; spending airtime echoing them is wasted battery on
    // every relay). Emergency texts announce themselves.
    final text = message.kind == 'sos' || message.kind == 'offline' ? 'SOS: ${message.body}' : message.body;
    if (text.trim().isEmpty) return false;
    try {
      await radio.write(_textPacket(text), withoutResponse: false);
      return true;
    } catch (e) {
      debugPrint('meshtastic send failed: $e');
      return false;
    }
  }

  /// ToRadio{ packet: MeshPacket{ to: 0xFFFFFFFF, hop_limit: 3,
  /// decoded: Data{ portnum: 1, payload: utf8 } } } - field numbers per
  /// meshtastic/protobufs mesh.proto.
  Uint8List _textPacket(String text) => buildMeshtasticTextPacket(text);
}

// ------------------------------------------------------------- proto3 wire

/// Builds the ToRadio bytes for a broadcast text message on the mesh -
/// visible for tests (test/meshtastic_transport_test.dart decodes it back).
Uint8List buildMeshtasticTextPacket(String text) {
  final data = _PbWriter()
    ..varint(1, 1) // Data.portnum = TEXT_MESSAGE_APP
    ..bytes(2, utf8.encode(text));
  final packet = _PbWriter()
    ..varint(2, 0xFFFFFFFF) // MeshPacket.to = NODENUM_BROADCAST
    ..bytes(4, data.take())
    ..varint(9, 3) // hop_limit: a few kilometres of relay
    ..varint(15, 3); // hop_start
  final envelope = _PbWriter()
    ..bytes(1, packet.take()); // ToRadio.packet
  return envelope.take();
}

class _PbField {
  const _PbField(this.field, this.wire, this.value, this.bytes);
  final int field;
  final int wire;
  final int value;
  final Uint8List bytes;
}

/// Splits a buffer into its protobuf fields (tiny subset of the proto3 spec:
/// varint and length-delimited). Anything unparseable ends the loop.
List<_PbField> _fields(Uint8List raw) {
  final out = <_PbField>[];
  var i = 0;
  while (i < raw.length) {
    var shift = 0;
    var key = 0;
    while (true) {
      if (i >= raw.length) return out;
      key |= (raw[i] & 0x7F) << shift;
      if (raw[i] & 0x80 == 0) break;
      shift += 7;
      i++;
    }
    i++;
    final field = key >> 3;
    final wire = key & 7;
    if (field == 0) return out;
    if (wire == 0) {
      var v = 0;
      var s = 0;
      while (true) {
        if (i >= raw.length) return out;
        v |= (raw[i] & 0x7F) << s;
        if (raw[i] & 0x80 == 0) break;
        s += 7;
        i++;
      }
      i++;
      out.add(_PbField(field, 0, v, Uint8List(0)));
    } else if (wire == 2) {
      var len = 0;
      var s = 0;
      while (true) {
        if (i >= raw.length) return out;
        len |= (raw[i] & 0x7F) << s;
        if (raw[i] & 0x80 == 0) break;
        s += 7;
        i++;
      }
      i++;
      if (i + len > raw.length) return out;
      out.add(_PbField(field, 2, 0, Uint8List.sublistView(raw, i, i + len)));
      i += len;
    } else {
      return out; // wire types 1/5 do not occur in this subset
    }
  }
  return out;
}

/// The tiniest proto3 writer: varints and length-delimited bytes only.
class _PbWriter {
  final _out = BytesBuilder();

  void _rawVarint(int v) {
    var x = v & 0xFFFFFFFF;
    while (x > 0x7F) {
      _out.addByte((x & 0x7F) | 0x80);
      x >>= 7;
    }
    _out.addByte(x);
  }

  void varint(int field, int value) {
    _out.addByte((field << 3) | 0);
    _rawVarint(value);
  }

  void bytes(int field, List<int> value) {
    _out.addByte((field << 3) | 2);
    _rawVarint(value.length);
    _out.add(value);
  }

  Uint8List take() => _out.toBytes();
}

/// Decodes the FromRadio wire bytes into the mesh text they carry, or null
/// when the packet is anything else (config, node info, telemetry...).
/// Both the FromRadio frame (field 2) and the ToRadio echo frame (field 1)
/// are accepted, so a sent packet round-trips through the same decoder.
/// Visible for tests.
String? decodeMeshtasticText(Uint8List raw) {
  for (final f in _fields(raw)) {
    if (f.field != 2 && f.field != 1) continue; // FromRadio.packet / ToRadio.packet
    for (final p in _fields(f.bytes)) {
      if (p.field != 4) continue; // MeshPacket.decoded
      int? portnum;
      String? text;
      for (final d in _fields(p.bytes)) {
        if (d.field == 1 && d.wire == 0) portnum = d.value;
        if (d.field == 2 && d.wire == 2) text = utf8.decode(d.bytes, allowMalformed: true);
      }
      if (portnum == 1 && text != null && text.trim().isNotEmpty) return text.trim();
    }
  }
  return null;
}
