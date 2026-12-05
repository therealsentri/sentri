import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/core/crash_log.dart';
import 'package:sentri/core/storage/key_value_store.dart';
import 'package:sentri/features/offline/offline_mesh.dart';
import 'package:sentri/features/offline/offline_message.dart';
import 'package:sentri/features/offline/offline_transport.dart';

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
}
