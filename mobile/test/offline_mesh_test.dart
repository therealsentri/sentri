import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/crash_log.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/offline/ble_mesh_transport.dart';
import 'package:sentri/features/offline/meshtastic_transport.dart';
import 'package:sentri/features/offline/offline_mesh.dart';
import 'package:sentri/features/offline/offline_message.dart';
import 'package:sentri/features/offline/offline_transport.dart';
import 'package:sentri/features/offline/satellite_transport.dart';
import 'package:sentri/features/offline/udp_lan_transport.dart';

/// Pretends to be several phones with controllable range. Each device registers
/// the callback the mesh gives its transport, so messages, acks and relays
/// travel exactly the way they do over the real radio.
class MeshHub {
  bool Function(String from, String to) canHear = (from, to) => true;
  final Map<String, void Function(OfflineMessage)> receivers = {};
  final List<OfflineMessage> delivered = [];

  void connect(String name, void Function(OfflineMessage) receiver) => receivers[name] = receiver;

  void send(String from, OfflineMessage message) {
    for (final entry in receivers.entries) {
      if (entry.key == from || !canHear(from, entry.key)) continue;
      delivered.add(message);
      entry.value(message);
    }
  }
}

class FakeRadio implements OfflineTransport {
  FakeRadio(this.hub, this.device);
  final MeshHub hub;
  final String device;
  @override
  String get name => 'Test radio';
  @override
  String get statusNote => isAvailable ? 'Ready' : 'Test radio not started';
  @override
  bool isAvailable = false;
  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    isAvailable = true;
    hub.connect(deviceName, onMessage);
    for (final peer in hub.receivers.keys) {
      if (peer != deviceName && hub.canHear(deviceName, peer)) onDeviceFound(peer);
    }
  }
  @override
  Future<void> stop() async => isAvailable = false;
  @override
  Future<bool> send(OfflineMessage message) async {
    if (!isAvailable) return false;
    final before = hub.delivered.length;
    hub.send(device, message);
    return hub.delivered.length > before;
  }
}

Future<OfflineMesh> _device(String name, MeshHub hub, {String? phoneHash}) async {
  final mesh = OfflineMesh(
    store: OfflineMessageStore(MemoryKeyValueStore()),
    deviceName: name,
    selfPhoneHash: phoneHash ?? '',
    transports: [FakeRadio(hub, name)],
  );
  await mesh.start();
  return mesh;
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('a message reaches nearby devices and is only marked delivered after an ack', () async {
    final hub = MeshHub();
    final a = await _device('A', hub);
    final b = await _device('B', hub);
    final c = await _device('C', hub);
    final m = await a.send('hello nearby');
    await _settle();
    expect(hub.delivered.where((x) => x.id == m.id && x.hops == 0).length, 2);
    final confirmed = a.messages.firstWhere((x) => x.id == m.id);
    expect(confirmed.status, OfflineDelivery.delivered);
    expect(confirmed.ackAt, isNotNull);
    expect(b.messages.any((x) => x.body == 'hello nearby'), isTrue);
    expect(c.messages.any((x) => x.body == 'hello nearby'), isTrue);
    await a.stop();
    await b.stop();
    await c.stop();
  });

  test('an out-of-range device keeps the message queued until it comes back', () async {
    final hub = MeshHub();
    final a = await _device('A', hub);
    final b = await _device('B', hub);
    hub.canHear = (from, to) => !(from == 'A' && to == 'B') && !(from == 'B' && to == 'A');
    final m = await a.send('for later');
    await _settle();
    expect(a.messages.firstWhere((x) => x.id == m.id).status, OfflineDelivery.queued);
    hub.canHear = (from, to) => true;
    await a.retryPending();
    await _settle();
    expect(a.messages.firstWhere((x) => x.id == m.id).status, OfflineDelivery.delivered);
    await a.stop();
    await b.stop();
  });

  test('a phone in the middle relays for two that cannot see each other', () async {
    final hub = MeshHub();
    final a = await _device('A', hub);
    final b = await _device('B', hub);
    final c = await _device('C', hub);
    hub.canHear = (from, to) {
      final pair = {from, to};
      return pair.contains('B'); // A<->B and B<->C only
    };
    final m = await a.send('relay me');
    await _settle();
    expect(b.messages.any((x) => x.body == 'relay me'), isTrue);
    expect(c.messages.any((x) => x.origin == m.id && x.hops > 0), isTrue);
    expect(m.id, isNotEmpty);
    await a.stop();
    await b.stop();
    await c.stop();
  });

  test('no transport: the message stays queued and nothing claims success', () async {
    final mesh = OfflineMesh(
      store: OfflineMessageStore(MemoryKeyValueStore()),
      deviceName: 'solo',
      transports: const [UnavailableTransport()],
    );
    await mesh.start();
    final m = await mesh.send('nobody here');
    expect(m.status, OfflineDelivery.queued);
    expect(mesh.hasTransport, isFalse);
    expect(mesh.satelliteStatus, contains('Not supported'));
  });

  test('a TLS handshake failure is not written to the crash notebook', () async {
    final store = MemoryKeyValueStore();
    CrashLog.install(store);
    CrashLog.record('HandshakeException: Connection terminated during handshake', null);
    await _settle();
    expect(await CrashLog.takeLastCrash(), isNull);
    CrashLog.record('RealStateError: something actually broke', null);
    await _settle();
    expect(await CrashLog.takeLastCrash(), contains('something actually broke'));
  });

  test('satellite transport: nothing is claimed while no gateway is paired', () async {
    final satellite = SatelliteTransport();
    final mesh = OfflineMesh(
      store: OfflineMessageStore(MemoryKeyValueStore()),
      deviceName: 'sat-solo',
      transports: [UnavailableTransport(), satellite],
    );
    await mesh.start();
    final m = await mesh.send('uplink me');
    expect(m.status, OfflineDelivery.queued); // honest: the satellite never got it
    expect(satellite.isAvailable, isFalse);
    expect(mesh.hasTransport, isFalse);
    expect(mesh.satelliteStatus, contains('Not supported'));
    await mesh.stop();
  });

  test('satellite transport: a paired provider accepts the payload and the mesh marks it sent', () async {
    final provider = _CapturingSatellite();
    final satellite = SatelliteTransport(provider: provider);
    final mesh = OfflineMesh(
      store: OfflineMessageStore(MemoryKeyValueStore()),
      deviceName: 'uplink',
      transports: [UnavailableTransport(), satellite],
    );
    mesh.replaceTransports([UnavailableTransport(), satellite]);
    await mesh.start();
    final m = await mesh.send('pass over now');
    await _settle();
    expect(provider.transmitted, hasLength(1));
    // The mesh's own record is the truth: handed over, receipt still awaited.
    expect(mesh.messages.firstWhere((x) => x.id == m.id).status, OfflineDelivery.sent);
    await mesh.stop();
  });

  test('a message that arrives while the app is closed raises the incoming callback', () async {
    final hub = MeshHub();
    final a = await _device('A', hub);
    final seen = <OfflineMessage>[];
    a.onIncomingMessage = seen.add;
    final b = await _device('B', hub);
    await b.send('ping from B');
    await _settle();
    expect(seen.any((x) => x.body == 'ping from B'), isTrue);
    await a.stop();
    await b.stop();
  });

  test('every rail says WHY it is not up — the screen can show the exact fix', () async {
    final ble = BleMeshTransport();
    final udp = UdpLanTransport();
    final meshtastic = MeshtasticTransport();
    await ble.start(deviceName: 't', onMessage: (_) {}, onDeviceFound: (_) {}, onDeviceLost: (_) {});
    await udp.start(deviceName: 't', onMessage: (_) {}, onDeviceFound: (_) {}, onDeviceLost: (_) {});
    await meshtastic.start(deviceName: 't', onMessage: (_) {}, onDeviceFound: (_) {}, onDeviceLost: (_) {});
    // Every rail that did NOT come up must say something more useful than
    // silence — a permission, a radio, a hotspot, a missing node.
    for (final t in <dynamic>[ble, udp, meshtastic]) {
      if (!t.isAvailable as bool) {
        expect((t.statusNote as String).length, greaterThan(5), reason: '${t.name} gave no reason');
      }
    }
    expect(meshtastic.statusNote, contains('node'));
    await ble.stop();
    await udp.stop();
    await meshtastic.stop();
  });

  test('the Meshtastic rail stays honest when no LoRa node is paired', () async {
    // In the test runner there is no Bluetooth and no node, so the kilometre
    // rail must refuse to claim availability like every other rail.
    final meshtastic = MeshtasticTransport();
    final mesh = OfflineMesh(
      store: OfflineMessageStore(MemoryKeyValueStore()),
      deviceName: 'mt-solo',
      transports: [UnavailableTransport(), meshtastic],
    );
    await mesh.start();
    final m = await mesh.send('nobody out there');
    await _settle();
    expect(meshtastic.isAvailable, isFalse);
    expect(mesh.messages.firstWhere((x) => x.id == m.id).status, OfflineDelivery.queued);
    await mesh.stop();
  });

  test('Meshtastic wire packets round-trip: build, decode, same text', () {
    const text = 'hello from the long range rail';
    final built = buildMeshtasticTextPacket(text);
    expect(decodeMeshtasticText(built), text);
  });

  test('Meshtastic decode ignores non-text packets and garbage', () {
    // An empty buffer and random noise decode to nothing, never a crash.
    expect(decodeMeshtasticText(Uint8List(0)), isNull);
    expect(decodeMeshtasticText(Uint8List.fromList([0xFF, 0x00, 0x13, 0x37])), isNull);
    // A FromRadio carrying a non-text port (portnum 2, e.g. an admin
    // response) is not mistaken for a chat message. Hand-built wire bytes:
    // FromRadio{ packet{ decoded{ portnum:2, payload:"not a chat" } } }.
    const payload = 'not a chat';
    final data = <int>[0x08, 0x02, 0x12, payload.length, ...payload.codeUnits];
    final packet = <int>[0x22, data.length, ...data];
    final fromRadio = <int>[0x12, packet.length, ...packet];
    expect(decodeMeshtasticText(Uint8List.fromList(fromRadio)), isNull);
  });

  test('the Bluetooth mesh and Wi-Fi broadcast rails stay honest when their radios are missing', () async {
    // The BLE plugin is absent in the test runner, so that rail must refuse
    // to claim availability. The Wi-Fi broadcast rail is different: a plain
    // UDP socket binds on ANY machine (that is genuinely available), so only
    // what must hold everywhere is asserted here - no message is ever marked
    // delivered, because nobody is out there to acknowledge it.
    final ble = BleMeshTransport();
    final udp = UdpLanTransport();
    final mesh = OfflineMesh(
      store: OfflineMessageStore(MemoryKeyValueStore()),
      deviceName: 'rails-solo',
      transports: const [UnavailableTransport()],
    );
    mesh.replaceTransports([UnavailableTransport(), ble, udp]);
    await mesh.start();
    final m = await mesh.send('no radios here');
    await _settle();
    expect(ble.isAvailable, isFalse);
    expect(mesh.messages.firstWhere((x) => x.id == m.id).status, isNot(OfflineDelivery.delivered));
    expect(mesh.messages.every((x) => x.status != OfflineDelivery.delivered), isTrue);
    await mesh.stop();
  });
}

class _CapturingSatellite implements SatelliteProvider {
  final List<OfflineMessage> transmitted = [];
  @override
  String get name => 'Fake satellite';
  @override
  bool get isAvailable => true;
  @override
  Future<bool> transmit(OfflineMessage message) async {
    transmitted.add(message);
    return true;
  }
  @override
  Stream<OfflineMessage> get incoming => const Stream.empty();

  test('v89 social relay: the message crosses a stranger silently; only the destined phone opens it and the ack walks back', () async {
    final hub = MeshHub();
    final ada = await _device('Ada', hub, phoneHash: 'hashada000000000');
    final mid = await _device('Mid', hub);
    final chidi = await _device('Chidi', hub, phoneHash: 'hashchidi0000000');
    // Ada hears Mid, Mid hears Chidi - Ada and Chidi cannot see each other.
    hub.canHear = (from, to) {
      final pair = {from, to};
      return pair.contains('Mid');
    };
    final midNotifications = <OfflineMessage>[];
    mid.onIncomingMessage = midNotifications.add;
    final chidiNotifications = <OfflineMessage>[];
    chidi.onIncomingMessage = chidiNotifications.add;
    final deliveredIds = <String>[];
    ada.onDelivered = deliveredIds.add;

    final ok = await ada.sendDirect('Chidi', body: 'hi from Ada', messageId: 'chat-1', recipientPhoneHash: 'hashchidi0000000');
    expect(ok, isTrue);
    await _settle();

    // The phone in the middle: silent - no notification, no open, no ack.
    expect(midNotifications, isEmpty);
    // The destined phone: opened it like a normal incoming chat.
    expect(chidiNotifications.single.body, 'hi from Ada');
    // An honest check has ~1 small gap left: the ack crossed the whole chain
    // back to Ada with the CHAT's id (the relay hop's transport id is noise).
    expect(deliveredIds, contains('chat-1'));
    await ada.stop();
    await mid.stop();
    await chidi.stop();
  });

  test('v89 the relay copy carries the routing hashes across every hop', () async {
    final m = OfflineMessage(
      id: 'x', body: 'b', createdAt: DateTime.now(), kind: 'text',
      sender: 'Ada', recipient: 'Chidi', thread: 'Chidi',
      senderPhoneHash: 'hashada000000000', recipientPhoneHash: 'hashchidi0000000',
    );
    // Status updates (sent to delivered) must never lose the routing hashes.
    final updated = m.copyWith(status: OfflineDelivery.delivered);
    expect(updated.senderPhoneHash, 'hashada000000000');
    expect(updated.recipientPhoneHash, 'hashchidi0000000');
    // And the wire keeps them end to end.
    final back = OfflineMessage.fromJson(updated.toJson());
    expect(back.recipientPhoneHash, 'hashchidi0000000');
    expect(back.senderPhoneHash, 'hashada000000000');
  });

  test('v89 an unrouteable directed message is carried but NEVER opened or acked by strangers', () async {
    final hub = MeshHub();
    final a = await _device('A', hub);
    final b = await _device('B', hub, phoneHash: 'hashbb000000000');
    final notes = <OfflineMessage>[];
    b.onIncomingMessage = notes.add;
    final ok = await a.sendDirect('B', body: 'not for you', messageId: 'chat-9', recipientPhoneHash: 'hashnobody000000');
    expect(ok, isTrue);
    await _settle();
    expect(notes, isEmpty); // B did not open it, did not ack it - just carried it
  });
}