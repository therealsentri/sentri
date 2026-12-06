import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/crash_log.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/offline/ble_mesh_transport.dart';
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

Future<OfflineMesh> _device(String name, MeshHub hub) async {
  final mesh = OfflineMesh(
    store: OfflineMessageStore(MemoryKeyValueStore()),
    deviceName: name,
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

  test('the Bluetooth mesh and Wi-Fi broadcast rails stay honest when their radios are missing', () async {
    // In the test runner neither plugin is on the device, so both rails must
    // refuse to claim availability and every message stays queued.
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
    expect(udp.isAvailable, isFalse);
    expect(mesh.messages.firstWhere((x) => x.id == m.id).status, OfflineDelivery.queued);
    expect(mesh.hasTransport, isFalse);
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
}
