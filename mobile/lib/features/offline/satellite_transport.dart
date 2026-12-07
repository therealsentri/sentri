import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'offline_message.dart';
import 'offline_transport.dart';

/// Satellite relay for offline messages.
///
/// A phone cannot talk to a satellite directly: the tiny radios that can
/// (Iridium SBD modems like the RockBLOCK 9603, LoRa nodes on a scheduled
/// pass) sit in a separate box that MANAGES the queue over the pass. So the
/// mode here works exactly the way the open-source satellite stacks do it:
/// [SatelliteProvider] is the slot the paired gateway plugs into, and until
/// one is attached NOTHING is claimed - the messages wait in the mesh queue
/// (offered to Nearby and [retryPending]) without any satellite pretending
/// they left the phone (mesh rules: never fake a delivery).
///
/// Open-source starting points this interface is shaped after:
///  - meshsat/meshsat-android (Android gateway: Iridium SBD up to 340 bytes
///    out / 270 bytes in, messages queued until the pass)
///  - Ashutosh0x/OpenOrbitLink (delay-tolerant messaging over LoRa and
///    amateur satellites; pass scheduling and Doppler pre-compensation)
///  - APRS via the ISS digipeater through a KISS TNC (radiochat-aprs)
abstract class SatelliteProvider {
  /// Shown in the UI when the provider is live, for example 'Iridium SBD (MeshSat node)'.
  String get name;

  /// True only when a real satellite path is attached and reachable.
  bool get isAvailable;

  /// True only when the satellite path actually accepted the payload.
  Future<bool> transmit(OfflineMessage message);

  /// Messages that arrive down the satellite path.
  Stream<OfflineMessage> get incoming;
}

/// A satellite provider that never came up - the honest default. The mate of
/// [UnavailableTransport] in [offline_transport.dart]: the UI says the method
/// is unavailable rather than hiding it or lying about success.
class UnavailableSatellite implements SatelliteProvider {
  const UnavailableSatellite({this.reason = 'No satellite gateway is paired'});
  final String reason;
  @override
  String get name => reason;
  @override
  bool get isAvailable => false;
  @override
  Future<bool> transmit(OfflineMessage message) async => false;
  @override
  Stream<OfflineMessage> get incoming => const Stream.empty();
}

/// Satellite mode through a paired Iridium SBD gateway (a MeshSat-style node).
///
/// The gateway exposes its queue over the local network. Payloads are the
/// same wire JSON the Nearby transport uses, and bytes are capped the way an
/// Iridium SBD session moves them (~340 bytes); a message too large for one
/// burst is refused here and stays queued in the mesh, never truncated, so
/// nothing arrives half-said on the far side.
///
/// [gatewayHost]/[gatewayPort] are set once a node is paired (from the phone
/// that runs the gateway app). While it is unset - the shipped default - the
/// transport reports unavailable, and no satellite message is claimed sent.
class IridiumSbdGateway implements SatelliteProvider {
  IridiumSbdGateway({this.gatewayHost, this.gatewayPort = 8433, this.maxBytes = 340, Socket? socket, this.timeout = const Duration(seconds: 10)})
      : _socket = socket;

  final String? gatewayHost;
  final int gatewayPort;
  final int maxBytes;
  final Duration timeout;
  Socket? _socket;

  @override
  String get name => 'Iridium SBD (paired gateway)';

  @override
  bool get isAvailable => gatewayHost != null && _socket != null;

  /// One connection per burst: a paired node may power down between passes,
  /// so a stale socket must never be mistaken for a working path.
  Future<Socket?> _connect() async {
    final host = gatewayHost;
    if (host == null) return null;
    try {
      final s = await Socket.connect(host, gatewayPort, timeout: timeout);
      return _socket = s;
    } catch (e) {
      debugPrint('satellite gateway not reachable: $e');
      _socket = null;
      return null;
    }
  }

  @override
  Future<bool> transmit(OfflineMessage message) async {
    final socket = await _connect();
    if (socket == null) return false;
    final bytes = utf8.encode(jsonEncode(message.toWire()));
    if (bytes.length > maxBytes) return false; // stays queued: never half-said
    try {
      socket.add(bytes);
      await socket.flush().timeout(timeout);
      final answer = await socket.first.timeout(timeout);
      return answer.isNotEmpty;
    } catch (e) {
      debugPrint('satellite send failed: $e');
      return false;
    } finally {
      try {
        await socket.close();
      } catch (_) {}
      _socket = null;
    }
  }

  @override
  Stream<OfflineMessage> get incoming => const Stream.empty();
}

/// The satellite rail inside the mesh. [provider] is replaceable while the
/// app runs (a gateway pairing lands at runtime), and the mesh keeps the
/// message queued until any transport - Nearby, SMS or this one - actually
/// carries it.
class SatelliteTransport implements OfflineTransport {
  SatelliteTransport({SatelliteProvider? provider}) : _provider = provider ?? const UnavailableSatellite();

  SatelliteProvider _provider;
  void Function(OfflineMessage)? _onMessage;
  StreamSubscription<OfflineMessage>? _sub;

  @override
  String get name => _provider is UnavailableSatellite ? (_provider as UnavailableSatellite).reason : _provider.name;

  @override
  bool get isAvailable => _provider.isAvailable;

  @override
  String get statusNote =>
      isAvailable ? 'Ready' : 'Not supported on this phone until a paired gateway is set up';

  void replaceProvider(SatelliteProvider provider) {
    final old = _sub;
    _provider = provider;
    _listen();
    unawaited(old?.cancel());
  }

  /// A provider cannot be started until a gateway is paired: with none
  /// installed the transport always reports unavailable, never a guess.
  @override
  Future<void> start({
    required String deviceName,
    required void Function(OfflineMessage message) onMessage,
    required void Function(String name) onDeviceFound,
    required void Function(String name) onDeviceLost,
  }) async {
    _onMessage = onMessage;
    if (_provider is! UnavailableSatellite) _listen();
  }

  void _listen() {
    if (_onMessage == null) return;
    unawaited(_sub?.cancel());
    _sub = _provider.incoming.listen(
      (m) => _onMessage?.call(m),
      onError: (e) => debugPrint('satellite incoming error: $e'),
      cancelOnError: false,
    );
  }

  @override
  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
  }

  @override
  Future<bool> send(OfflineMessage message) async {
    if (!_provider.isAvailable) return false;
    try {
      return await _provider.transmit(message);
    } catch (e) {
      debugPrint('satellite send failed: $e');
      return false;
    }
  }
}
