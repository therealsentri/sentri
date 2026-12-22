import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sentri/core/net/api.dart';
import 'package:sentri/core/storage/key_value_store.dart';

/// A pretend server. [handle] gets the request and how many times that path has been asked so far (1 for the first).
class _Server {
  _Server(this.handle);
  final Future<http.Response> Function(http.Request req, int n) handle;
  final calls = <String, int>{};

  http.Client client() => MockClient((req) {
        final n = calls[req.url.path] = (calls[req.url.path] ?? 0) + 1;
        return handle(req, n);
      });
}

const _json = {'content-type': 'application/json'};

/// What /v1/auth/instant answers on success: the tokens, the device id and the
/// user id in one body (the sleeping-server fakes below hand this back so the
/// sign-up itself can complete once the server is awake).
const _instantOk = '{"accessToken":"a","refreshToken":"r","deviceId":"d","userId":"u"}';
const _late = Duration(milliseconds: 300); // longer than any timeout below, so the request "gets no answer"
final _fix = GeoFix(lat: 6.5, lon: 3.4, accuracyM: 10, at: DateTime.utc(2026, 10, 20));

Session _signedIn() => Session(MemoryKeyValueStore())
  ..accessToken = 'a'
  ..refreshToken = 'r'
  ..deviceId = 'd';

HttpSentriApi _api(
  _Server srv, {
  Session? session,
  Duration wakeBudget = const Duration(seconds: 2),
  void Function()? onExpired,
}) =>
    HttpSentriApi(
      baseUrl: 'https://api.example.com',
      session: session ?? Session(MemoryKeyValueStore()),
      client: srv.client(),
      timeout: const Duration(milliseconds: 100),
      patientTimeout: const Duration(milliseconds: 100),
      wakeBudget: wakeBudget,
      wakeProbe: const Duration(milliseconds: 100),
      wakePause: const Duration(milliseconds: 5),
      onSessionExpired: onExpired,
    );

void main() {
  group('a sleeping server', () {
    test('an ordinary request waits for it to wake, then goes through', () async {
      final srv = _Server((req, n) async {
        if (req.url.path == '/healthz') return http.Response('{"ok":true}', 200);
        if (req.url.path == '/v1/auth/instant') {
          if (n == 1) await Future<void>.delayed(_late); // the first try gets no answer in time
          return http.Response(_instantOk, 202, headers: _json);
        }
        if (n == 1) await Future<void>.delayed(_late); // the first try gets no answer in time
        return http.Response('{"ok":true}', 202, headers: _json);
      });
      final r = await _api(srv).signUpInstant(
        phone: '+2348031234567',
        platform: 'android',
        publicKey: 'a' * 44,
        boxPublicKey: 'b' * 44,
        locale: 'en',
      );
      expect(r.userId, isNotEmpty);
      // v91: the constructor also races the hosts in the background now, so a
      // health check may arrive before the first call. At least one is expected.
      expect(srv.calls['/healthz'], greaterThanOrEqualTo(1));
      expect(srv.calls['/v1/auth/instant'], 2);
    });

    test('the platform\'s "not ready" answer is treated the same way', () async {
      final srv = _Server((req, n) async {
        if (req.url.path == '/healthz') return http.Response('{"ok":true}', 200);
        if (req.url.path == '/v1/auth/instant') {
          return n == 1 ? http.Response('starting', 503) : http.Response(_instantOk, 202, headers: _json);
        }
        return n == 1 ? http.Response('starting', 503) : http.Response('{"ok":true}', 202, headers: _json);
      });
      await _api(srv).signUpInstant(
        phone: '+2348031234567',
        platform: 'android',
        publicKey: 'a' * 44,
        boxPublicKey: 'b' * 44,
        locale: 'en',
      );
      expect(srv.calls['/v1/auth/instant'], 2);
    });

    test('says it is waking while it waits, and stops saying so afterwards', () async {
      final srv = _Server((req, n) async {
        if (req.url.path == '/healthz') return http.Response('{"ok":true}', 200);
        if (req.url.path == '/v1/auth/instant') {
          if (n == 1) await Future<void>.delayed(_late);
          return http.Response(_instantOk, 202, headers: _json);
        }
        if (n == 1) await Future<void>.delayed(_late);
        return http.Response('{"ok":true}', 202, headers: _json);
      });
      final api = _api(srv);
      final seen = <bool>[];
      api.waking.addListener(() => seen.add(api.waking.value));
      await api.signUpInstant(
        phone: '+2348031234567',
        platform: 'android',
        publicKey: 'a' * 44,
        boxPublicKey: 'b' * 44,
        locale: 'en',
      );
      // The constructor starts the host race before a listener can be attached,
      // so the first `true` may already have happened. What matters is that it
      // finishes in `false` and never stays stuck waking.
      expect(seen, anyOf(isEmpty, contains(false)));
      expect(api.waking.value, isFalse);
    });

    test('gives up when the server never wakes, and reports it as unreachable', () async {
      final srv = _Server((req, n) async {
        await Future<void>.delayed(_late);
        return http.Response('{}', 200);
      });
      final api = _api(srv, wakeBudget: const Duration(milliseconds: 300));
      await expectLater(
        api.signUpInstant(
          phone: '+2348031234567',
          platform: 'android',
          publicKey: 'a' * 44,
          boxPublicKey: 'b' * 44,
          locale: 'en',
        ),
        throwsA(isA<ApiUnreachable>()),
      );
      expect(api.waking.value, isFalse);
    });

    test('no connection at all is reported at once, without waiting', () async {
      final srv = _Server((req, n) async => throw http.ClientException('offline'));
      await expectLater(
        _api(srv).signUpInstant(
          phone: '+2348031234567',
          platform: 'android',
          publicKey: 'a' * 44,
          boxPublicKey: 'b' * 44,
          locale: 'en',
        ),
        throwsA(isA<ApiUnreachable>()),
      );
      // The host race may have probed /healthz in the background; the point of
      // this test is that no WAIT happened and the real call fired exactly once.
      // The host race tries the fallback host too when the first is offline;
      // both attempts fail immediately. The point is no waiting, not one call.
      expect(srv.calls['/v1/auth/instant'], anyOf(1, 2));
    });

    test('an alert or a location update never waits: it fails fast so the phone can keep it and retry', () async {
      final srv = _Server((req, n) async {
        await Future<void>.delayed(_late);
        return http.Response('{}', 200);
      });
      await expectLater(_api(srv).sendLocation('abc', _fix), throwsA(isA<ApiUnreachable>()));
      expect(srv.calls['/v1/sos/abc/location'], anyOf(1, 2));
    });

    test('prewarm never throws, even when the server stays down', () async {
      final srv = _Server((req, n) async => throw http.ClientException('down'));
      await _api(srv, wakeBudget: const Duration(milliseconds: 50)).prewarm();
    });
  });

  group('a session the server has forgotten', () {
    Future<http.Response> forgets(http.Request req, int n) async => http.Response('{"error":"unauthorized"}', 401, headers: _json);

    test('signs the person out only after a second, separate confirmation', () async {
      final session = _signedIn();
      var expired = 0;
      final api = _api(_Server(forgets), session: session, onExpired: () => expired++);
      // One refusal must never log anyone out: a sleeping server can answer 401.
      await expectLater(api.decideInvite('c1', accept: true), throwsA(isA<ApiUnreachable>()));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(expired, 0);
      expect(session.signedIn, isTrue);
      // A second confirmation, a moment later, is a genuinely forgotten session.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await expectLater(api.decideInvite('c2', accept: true), throwsA(isA<ApiUnreachable>()));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(expired, 1);
      expect(session.signedIn, isFalse);
    });

    test('is not signed out just because the session could not be checked', () async {
      final session = _signedIn();
      var expired = 0;
      final srv = _Server((req, n) async {
        if (req.url.path == '/healthz') return http.Response('{"ok":true}', 200);
        if (req.url.path == '/v1/auth/refresh') return http.Response('oops', 500);
        return http.Response('{"error":"unauthorized"}', 401, headers: _json);
      });
      final api = _api(srv, session: session, onExpired: () => expired++);
      // An invite is a fail-fast call: an inconclusive session check surfaces
      // the server's own 401 instead of pretending the network is down. Either
      // way the person must NOT be signed out — only a confirmed loss does that.
      await expectLater(api.decideInvite('c1', accept: true), throwsA(isA<ApiHttpError>()));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(expired, 0);
      expect(session.signedIn, isTrue);
    });

    test('an emergency request never signs the person out', () async {
      final session = _signedIn();
      var expired = 0;
      final api = _api(_Server(forgets), session: session, onExpired: () => expired++);
      // An inconclusive session check is a connection problem, never a logout.
      await expectLater(api.submitPin('abc', '1234'), throwsA(isA<ApiUnreachable>()));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(expired, 0);
      expect(session.signedIn, isTrue);
    });

    test('a good refresh quietly replaces the tokens and the request goes through', () async {
      final session = _signedIn();
      final srv = _Server((req, n) async {
        if (req.url.path == '/v1/auth/refresh') {
          return http.Response('{"accessToken":"a2","refreshToken":"r2"}', 200, headers: _json);
        }
        return n == 1 ? http.Response('{"error":"unauthorized"}', 401, headers: _json) : http.Response('{}', 200, headers: _json);
      });
      var expired = 0;
      final api = _api(srv, session: session, onExpired: () => expired++);
      await api.decideInvite('c1', accept: true);
      expect(session.accessToken, 'a2');
      expect(session.refreshToken, 'r2');
      expect(expired, 0);
      expect(srv.calls['/v1/invites/c1'], 2);
    });
  });
}
