import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;

import '../storage/key_value_store.dart';
import 'models.dart';

export 'models.dart';

/// The server could not be reached (no data, timeout, DNS, TLS). The SOS logic treats this as
/// "data is down" and keeps the alert on the phone to retry; it is NOT the same as the server saying no.
class ApiUnreachable implements Exception {
  ApiUnreachable(this.cause);
  final Object cause;
  @override
  String toString() => 'ApiUnreachable($cause)';
}

/// The session could not be confirmed, but there is not enough evidence to sign out.
/// Never retried or surfaced as an auth failure: protection stays on.
class _SessionUncertain implements Exception {
  const _SessionUncertain();
}

/// The server answered with an error status.
class ApiHttpError implements Exception {
  ApiHttpError(this.status, this.code);
  final int status;
  final String code;
  @override
  String toString() => 'ApiHttpError($status, $code)';
}

/// v90m crash-audit: server JSON is never trusted to have the right shape.
/// A wrong-typed field used to throw a raw TypeError (a crash on the
/// sign-up and SOS paths). These degrade to null / a clean ApiHttpError.
String? _strOrNull(Object? v) => v is String ? v : null;

String _reqStr(Map<String, dynamic> j, String k) {
  final v = j[k];
  if (v is String && v.isNotEmpty) return v;
  throw ApiHttpError(502, 'bad_reply');
}

class GeoFix {
  const GeoFix({required this.lat, required this.lon, this.accuracyM, required this.at});
  final double lat;
  final double lon;
  final double? accuracyM;
  final DateTime at;

  Map<String, dynamic> toJson() => {
        'lat': lat,
        'lon': lon,
        if (accuracyM != null && accuracyM! > 0) 'accuracyM': accuracyM,
      };
}

class SosStartResult {
  const SosStartResult(this.sosId, this.state);
  final String sosId;
  final String state;
}

enum PinResult { cancelled, wrong, locked }

class SignInResult {
  const SignInResult({required this.userId, required this.isNew});
  final String userId;
  final bool isNew;
}

/// Everything the app needs from the backend. A fake implements this in tests.
/// A named place for a position. Every field may be missing.
class Place {
  const Place({this.street, this.area, this.lga, this.state, this.landmark, required this.label});
  final String? street;
  final String? area;
  final String? lga;
  final String? state;

  /// A named building or business close by, when the phone's place lookup knows one.
  final String? landmark;
  final String label;

  static Place? fromJson(Object? j) {
    if (j is! Map) return null;
    final label = j['label'];
    if (label is! String || label.isEmpty) return null;
    String? s(String k) => j[k] is String ? j[k] as String : null;
    return Place(street: s('street'), area: s('area'), lga: s('lga'), state: s('state'), label: label);
  }
}

/// One emergency contact as the owner sees it. [consent] is pending, accepted or declined.
class ContactStatus {
  const ContactStatus({this.id = '', required this.phone, required this.consent, this.reachable = false, this.locale = 'en'});
  final String id;
  final String phone;
  final String consent;

  /// This person has Sentri installed, so an alert can actually reach them.
  final bool reachable;

  /// The language this person's alert texts are written in. Kept as-is when the
  /// list is re-saved from the contacts tab, so nobody's language is disturbed.
  final String locale;

  static List<ContactStatus> listFromJson(Object? j) {
    if (j is! List) return const [];
    return [
      for (final c in j)
        if (c is Map && c['phone'] is String)
          ContactStatus(
            id: c['id'] is String ? c['id'] as String : '',
            reachable: c['reachable'] == true,
            phone: c['phone'] as String,
            consent: const {'pending', 'accepted', 'declined'}.contains(c['consent']) ? c['consent'] as String : 'pending',
            locale: c['locale'] is String ? c['locale'] as String : 'en',
          ),
    ];
  }

  /// The compact phone-side mirror used by the contacts cache (v45). Only
  /// fields the server itself sends are kept, so a cached list reads back
  /// exactly like an answer.
  Map<String, dynamic> toJson() => {
        if (id.isNotEmpty) 'id': id,
        'phone': phone,
        'consent': consent,
        'reachable': reachable,
        'locale': locale,
      };
}

abstract class SentriApi {
  /// Quietly rotates the saved refresh token. False means "try again when
  /// online", never "sign the person out".
  Future<bool> refreshSession() async => false;

  /// The server's copy of the person's display name (remembered across installs).
  Future<String?> fetchProfileName() async => null;

  Future<SignInResult> signUpInstant({
    required String phone,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async => throw UnimplementedError();

  /// Returning user with their emergency code: resumes their account and saves
  /// the session exactly like [signUpInstant], but always reports `isNew: false`.
  Future<SignInResult> loginReturning({
    required String phone,
    required String emergencyCode,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async => throw UnimplementedError();
  Future<void> saveContacts(List<({String phone, String locale})> contacts);
  Future<void> savePins({required String cancelPin, required String duressPin});
  Future<void> saveProfile({String? locale, bool? dataSaver, String? name});
  Future<void> savePushToken(String token);

  /// The user's contacts and whether each accepted the invitation.
  Future<List<ContactStatus>> listContacts();

  /// The contact list remembered from the LAST successful [listContacts]
  /// answer (v45), or null when there is none - a fresh install. The contacts
  /// screen opens with this at once and quietly reconciles with the server
  /// while the person is already reading, instead of blocking on a call that
  /// can wait for a cold server to wake.
  Future<List<ContactStatus>?> cachedContacts();

  Future<SosStartResult> startSos({required String trigger, GeoFix? geo});

  /// Returns the SOS state the server reports ('active', 'acknowledged', ...). Throws
  /// [ApiHttpError] with status 404 when the SOS is unknown or already ended.
  Future<String> sendLocation(String sosId, GeoFix geo);
  /// [sosId] null means "my current alert": used when the phone never received the id because the
  /// start request timed out (the server may still have received it).
  /// Throws [ApiHttpError] 404 when there is no live alert to apply it to.
  Future<PinResult> submitPin(String? sosId, String pin);
  Future<void> lowBattery(GeoFix? geo);

  /// Tells close contacts that this person's heart rate climbed abnormally, again and again.
  /// Rate-limited on the server; the phone spaces these out itself.
  Future<void> healthAlert(GeoFix? geo);

  /// Street, area, LGA and state for a position, or null when the server cannot say. Never required for an alert.
  Future<Place?> reverseGeocode(double lat, double lon);

  /// The street route through [points] (lat, lon each), planned on the OSM
  /// walking/cycling network — fetched through OUR server, because some mobile
  /// carriers cannot reach the public router hosts at all. The answer is the
  /// router's own JSON (routes[].geometry.coordinates, routes[].distance...);
  /// null means no usable answer and the caller falls back to another source.
  Future<Map<String, dynamic>?> routePlan({required String profile, required List<(double, double)> points, bool steps = false});

  // ---- in-app inbox (alerts from people who chose you) ----
  Future<InboxList> inbox();
  Future<InboxDetail?> inboxItem(String id);

  /// "I'm responding". Returns ok | already_responding | ended.
  Future<String> respondToAlert(String id);
  Future<void> decideInvite(String contactId, {required bool accept});

  /// Throws [ApiHttpError] 429 when asked again within ten minutes.
  Future<TestAlertResult> sendTestAlert();

  // ---- live location sharing ----
  Future<ShareStartResult> startShare(List<String> contactIds, {GeoFix? geo, double? hours});

  /// Throws [ApiHttpError] 404 when the share has ended or expired.
  /// `path` carries the recent breadcrumb trail (thinned, oldest first) and `mode`
  /// the travel mode read off that trail (v41); both are optional extras inside
  /// the same PUT body.
  Future<void> updateShare(String id, GeoFix geo, {List<List<double>> path = const [], String? mode});
  Future<void> stopShare(String id);
  Future<DateTime> extendShare(String id, double hours);
  Future<List<ShareInfo>> activeShares();

  /// Ended shares, newest first, for the share history list on the share screen.
  Future<List<ShareRecord>> shareHistory();

  // v85: chat with accepted emergency contacts. The server is the post office:
  // sendChat hands the message over ONCE (tiny data), and the recipient's
  // phone takes it when it next connects — they never need data at send time.
  /// Returns the message id, or null when the handover did not happen
  /// (offline, signed out, refused). Nothing is claimed delivered here.
  /// v88: an optional photo / voice note rides the same handover.
  Future<String?> sendChat(String contactId, String body, {String? mediaMime, List<int>? mediaBytes}) async => null;

  /// v88: the sender corrects what they said (WhatsApp-style). Returns the
  /// server's stored body, or null when the edit was refused.
  Future<String?> editChat(String id, String body) async => null;

  /// v90: the sender withdraws a message — a tombstone replaces it for BOTH
  /// sides. True when the server has it (or it was already gone).
  Future<bool> deleteChat(String id) async => false;

  /// v88: the bytes of a photo / voice note attached to a message.
  /// Null when the server could not (yet) serve it.
  Future<List<int>?> fetchChatMedia(String id) async => null;

  /// v88: where a chat photo / voice note lives, and the headers to fetch it
  /// with (the chat screen streams images/audio itself). Empty url = unsupported.
  String chatMediaUrl(String id) => '';
  Map<String, String> chatMediaHeaders() => const {};

  /// v92f: encrypted backup of phone-only data (exercise, awards, avatar,
  /// themes, settings) so a reinstall restores every detail.
  Future<Map<String, dynamic>?> fetchUserData() async => null;
  Future<bool> saveUserData(Map<String, String> data, DateTime at) async => false;

  /// v93: where accepted contacts last popped up, and their exercise progress.
  Future<bool> sendPresence(double lat, double lon, DateTime at, String message) async => false;
  Future<List<Map<String, dynamic>>> contactsPresence() async => const [];
  Future<bool> sendProgress(Map<String, num> values, List<String> badges, DateTime at) async => false;
  Future<List<Map<String, dynamic>>> leaderboard(String period) async => const [];

  /// Conversations: last message, who wrote it, unread counts, pending-out ids.
  Future<List<Map<String, dynamic>>> chatThreads() async => const [];

  /// The whole conversation with one contact, oldest first.
  Future<List<Map<String, dynamic>>> chatMessages(String contactId) async => const [];

  /// The recipient side: this phone confirms which messages it has taken.
  /// `read` = the user actually opened the thread (the sender's green tick).
  Future<int> ackChat(List<String> ids, {bool read = false}) async => 0;

  /// Which of MY messages the other side has taken since `since` (for ticks).
  Future<List<Map<String, dynamic>>> chatDeliveredSince(int since) async => const [];

  // v51: purchases. Defaults keep existing test doubles working.
  Future<Map<String, dynamic>> billingStatus() async => {'plan': 'free', 'expiresAt': null};
  /// Which payment rails the server has keys for. No secrets are returned.
  Future<Map<String, dynamic>> billingConfig() async => {'paystack': true, 'creem': true};
  Future<String> billingCheckout(String rail, String plan, {String? email}) async => throw UnimplementedError();
  Future<bool> ringMyPhone() async => false;
  // Family plan seats.
  Future<List<Map<String, dynamic>>> familyMembers() async => const [];
  Future<bool> familyAdd(String phone) async => false;
  Future<bool> familyRemove(String userId) async => false;
}

/// Tokens, persisted in secure storage.
class Session {
  Session(this._store);
  final KeyValueStore _store;

  /// passthrough access (v45): the contacts cache rides on the same secure
  /// storage the tokens live in - nothing has to be encrypted twice.
  KeyValueStore get store => _store;
  static const _k = 'session.v1';

  String? accessToken;
  String? refreshToken;
  String? deviceId;
  String? userId;

  bool get signedIn => refreshToken != null && deviceId != null;

  Future<void> load() async {
    final raw = await _store.read(_k);
    if (raw == null) return;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return;
    final j = decoded;
    accessToken = _strOrNull(j['a']);
    refreshToken = _strOrNull(j['r']);
    deviceId = _strOrNull(j['d']);
    userId = _strOrNull(j['u']);
  }

  Future<void> save() => _store.write(_k, jsonEncode({'a': accessToken, 'r': refreshToken, 'd': deviceId, 'u': userId}));

  Future<void> clear() async {
    accessToken = refreshToken = deviceId = userId = null;
    await _store.delete(_k);
  }
}

/// How a token refresh ended. "Rejected" means the server said it does not know this session; "unavailable" means
/// it could not be asked (offline, or the server was busy), which says nothing about the session itself.
enum _Refreshed { ok, rejected, unavailable }

class HttpSentriApi implements SentriApi {
  HttpSentriApi({
    required this.baseUrl,
    required this.session,
    List<String> fallbackBaseUrls = const [],
    http.Client? client,
    this.timeout = const Duration(seconds: 8),
    this.patientTimeout = const Duration(seconds: 20),
    this.wakeBudget = const Duration(seconds: 240),
    this.wakeProbe = const Duration(seconds: 15),
    this.wakePause = const Duration(seconds: 4),
    this.onSessionExpired,
  }) : _http = client ?? http.Client() {
    // v90x: every address that serves the same server. The first one that
    // ANSWERS is pinned for the following calls, so a blocked host does not
    // add its timeout to every request.
    _candidates
      ..add(baseUrl)
      ..addAll(fallbackBaseUrls.where((u) => u.isNotEmpty && u != baseUrl));
    // v91: start the host race right away. When the app opens, its first
    // screen fires an API call; without this the call would go to
    // candidates[0] even while a network (MTN vs the Cloudflare edge) was
    // busy blackholing it, and only recover after that attempt timed out.
    // The race is deduplicated (_waking), cheap (one /healthz per host) and
    // pins the answering host before most calls fire.
    unawaited(_wake());
  }

  final String baseUrl;
  final Session session;
  final List<String> _candidates = <String>[];
  int _active = 0;

  String get _base => _candidates[_active.clamp(0, _candidates.length - 1)];

  /// The next host to try, or null when every candidate has been tried.
  String? _nextBase() {
    if (_candidates.length < 2) return null;
    final next = (_active + 1) % _candidates.length;
    if (next == _active) return null;
    return _candidates[next];
  }

  void _pinBase(String base) {
    final i = _candidates.indexOf(base);
    if (i >= 0) _active = i;
  }

  /// v45: where the last good contacts answer is remembered on the phone.
  static const _contactsCacheKey = 'contacts.server.cache.v1';
  final http.Client _http;

  /// Time allowed for an emergency request (an alert, a location update). Short, so the phone keeps the alert and retries.
  final Duration timeout;

  /// Time allowed for an ordinary request. Longer, because a server that has been idle can be slow to answer.
  final Duration patientTimeout;

  /// How long an ordinary request waits for a sleeping server to wake up before it gives up.
  final Duration wakeBudget;

  /// How long each "are you awake?" check may take, and how long to pause between checks.
  final Duration wakeProbe;
  final Duration wakePause;

  /// Called once when the server has said it no longer knows this phone's session (for example after a server reset).
  void Function()? onSessionExpired;

  /// A single 401 from a sleeping/restarting server must never sign the person out.
  /// The refresh is deduplicated, so exactly one definitive refusal is counted per
  /// refresh cycle, and two confirmations must be at least 30 seconds apart.
  int _sessionStrikes = 0;
  DateTime? _firstSessionStrike;
  DateTime? _lastSessionStrike;
  bool _sessionLossConfirmed = false;

  bool _noteSessionStrike() {
    final now = DateTime.now();
    if (_firstSessionStrike == null || now.difference(_firstSessionStrike!) > const Duration(minutes: 10)) {
      _firstSessionStrike = now;
      _lastSessionStrike = now;
      _sessionStrikes = 1;
      _sessionLossConfirmed = false;
      return false;
    }
    // Several requests that all rode the same deduplicated refresh are one refusal,
    // and confirmations must be spaced out: a captive portal or flaky roaming
    // network must NEVER sign someone out.
    if (_lastSessionStrike != null && now.difference(_lastSessionStrike!) < const Duration(seconds: 30)) return false;
    _lastSessionStrike = now;
    _sessionStrikes++;
    _sessionLossConfirmed = _sessionStrikes >= 3;
    return _sessionLossConfirmed;
  }

  void _clearSessionStrikes() {
    _sessionStrikes = 0;
    _firstSessionStrike = null;
    _lastSessionStrike = null;
    _sessionLossConfirmed = false;
  }

  /// True while the app is waiting for a sleeping server to wake up, so the screen can say so.
  final ValueNotifier<bool> waking = ValueNotifier<bool>(false);

  Future<http.Response> _once(String method, String path, Object? body, bool auth, [Duration? limit, bool waitForWake = true]) async {
    final t = limit ?? timeout;
    Future<http.Response> attempt(String base) async {
      final req = http.Request(method, Uri.parse('$base$path'));
      if (auth && session.accessToken != null) req.headers['authorization'] = 'Bearer ${session.accessToken}';
      // v90s: only claim a JSON content-type when there IS a body. A bare
      // content-type with an empty body made Fastify answer 400 bad_request on
      // every body-less call ("send a test alert" was the visible victim).
      if (body != null) {
        req.headers['content-type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      final streamed = await _http.send(req).timeout(t);
      return http.Response.fromStream(streamed).timeout(t);
    }
    // v90x: some Nigerian networks cannot open a connection to one host while
    // another host for the SAME server works (onrender.com is blocked where
    // sentri.com.ng is not). v90y: ANY failure moves to the next host — the
    // blocked-network case shows up as different exceptions per network
    // (timeout, socket, TLS, client), and a dropped packet on MTN data
    // surfaced as a plain SocketException that used to skip the fallback.
    // HTTP answers never throw here, so nothing server-said-no falls back.
    // v91: if a host race is already running (the constructor starts one), ride
    // it instead of firing the first attempt at a host that may be blackholed -
    // that wait is bounded by the race, which pins the reachable host in about
    // a round trip.
    if (waitForWake && _waking != null) await _wake();
    final first = _base;
    try {
      return await attempt(first);
    } catch (_) {
      // fall through to the next host
    }
    final second = _nextBase();
    if (second == null) {
      return await attempt(first); // rethrow the original failure
    }
    final res = await attempt(second);
    _pinBase(second);
    return res;
  }

  /// [patient] false is for emergencies (an alert, a PIN, a location update) and
  /// for fast chat sends: fail fast, skip the wake race, and let the phone keep
  /// the message and retry. Patient calls wait longer, and if the server is
  /// asleep they wait for it to wake — at most [maxWakes] wake cycle(s).
  Future<http.Response> _call(
    String method,
    String path, {
    Object? body,
    bool auth = true,
    bool patient = true,
    Duration? limit,
    int maxWakes = 1,
  }) async {
    final waitForWake = patient;
    try {
      return await _attempt(method, path, body, auth, patient, limit, waitForWake);
    } on _SessionUncertain catch (_) {
      // Not a network failure and not a 401: callers treat it like "try later".
      throw ApiUnreachable(StateError('session check inconclusive'));
    } on ApiUnreachable catch (e) {
      // No connection at all (offline, no DNS) is reported at once. Only a slow answer, or the hosting
      // platform's own "not ready" reply, means a sleeping server worth waiting for.
      final slow = e.cause is TimeoutException || e.cause is String;
      if (!patient || !slow || maxWakes <= 0) rethrow;
      for (var wakes = 0; wakes < maxWakes; wakes++) {
        if (await _wake()) {
          return _attempt(method, path, body, auth, patient, limit, waitForWake);
        }
      }
      rethrow;
    }
  }

  Future<http.Response> _attempt(
    String method,
    String path,
    Object? body,
    bool auth,
    bool patient, [
    Duration? limit,
    bool waitForWake = true,
  ]) async {
    final t = limit ?? (patient ? patientTimeout : timeout);
    try {
      var res = await _once(method, path, body, auth, t, waitForWake);
      if (res.statusCode == 401 && auth) {
        final r = await _refresh(waitForWake: waitForWake);
        if (r == _Refreshed.ok) {
          res = await _once(method, path, body, auth, t, waitForWake);
        } else if (r == _Refreshed.rejected) {
          // The strike is recorded inside the deduplicated refresh, so all the
          // calls that rode this one refusal count as a single confirmation.
          if (_sessionLossConfirmed) {
            unawaited(_expire());
            // Do not report a 401 to the caller: the onboarding callback already
            // explains the sign-in, and inbox must not also cry "session ended".
            throw ApiUnreachable(StateError('session ended'));
          }
          throw const _SessionUncertain();
        } else if (r == _Refreshed.unavailable && patient) {
          // Ordinary calls treat an inconclusive session check as a connection problem.
          // Emergency calls must rely on the server's own answer instead: a refresh
          // failure after the SOS already reached the server must not make the phone
          // retry and create duplicate alerts.
          throw ApiUnreachable('could not check the session');
        }
      }
      if (patient && const {502, 503, 504}.contains(res.statusCode)) throw ApiUnreachable('server answered ${res.statusCode}');
      if (res.statusCode >= 400) throw ApiHttpError(res.statusCode, _errorCode(res));
      if (auth) _clearSessionStrikes();
      return res;
    } on TimeoutException catch (e) {
      throw ApiUnreachable(e);
    } on SocketException catch (e) {
      throw ApiUnreachable(e);
    } on http.ClientException catch (e) {
      throw ApiUnreachable(e);
    } on HandshakeException catch (e) {
      throw ApiUnreachable(e);
    }
  }

  /// The server said it does not know this session: forget it and let the app start sign-in again.
  Future<void> _expire() async {
    if (!session.signedIn) return;
    // Keep the tokens on the device: a loss of connection or a roaming proxy
    // must never wipe the session. The app shell quietly refreshes when the
    // network returns; only deleting the app removes the stored identity.
    _clearSessionStrikes();
    onSessionExpired?.call();
  }

  /// A server that has been idle spins down and can take minutes to start again. Checks on it until it answers
  /// or the whole [wakeBudget] runs out. One check at a time, however many requests are waiting.
  Future<bool>? _waking;
  Future<bool> _wake() => _waking ??= _doWake().whenComplete(() => _waking = null);

  Future<bool> _doWake() async {
    waking.value = true;
    try {
      final end = DateTime.now().add(wakeBudget);
      while (DateTime.now().isBefore(end)) {
        // v91: all candidate hosts are probed IN PARALLEL and the first one
        // that answers wins. The old loop probed them one by one, so when a
        // network silently drops packets to the first address (MTN blackholing
        // the Cloudflare edge for api.sentri.com.ng on 16 Dec), every cold
        // start paid the full [wakeProbe] timeout on the dead host before the
        // live one was even tried - screens sat frozen for ~15-20 s each time.
        // Racing means the reachable host is pinned within its own round-trip
        // (~a second on MTN) no matter how badly the other one behaves.
        final winner = Completer<String>();
        var outstanding = 0;
        for (final base in _candidates) {
          outstanding++;
          unawaited(() async {
            try {
              final streamed = await _http.send(http.Request('GET', Uri.parse('$base/healthz'))).timeout(wakeProbe);
              final res = await http.Response.fromStream(streamed).timeout(wakeProbe);
              if (res.statusCode == 200 && !winner.isCompleted) winner.complete(base);
            } catch (_) {
              // blocked, still starting up, or dropped: this host loses the round
            } finally {
              outstanding--;
              // Every host of this round failed: say so and try again after a
              // pause, within the overall budget.
              if (outstanding == 0 && !winner.isCompleted) winner.complete('');
            }
          }());
        }
        final win = await winner.future;
        if (win.isNotEmpty) {
          _pinBase(win);
          return true;
        }
        await Future<void>.delayed(wakePause);
      }
      return false;
    } finally {
      waking.value = false;
    }
  }

  /// Wakes the server in the background so the first real request does not have to wait. Never throws.
  Future<void> prewarm() async {
    try {
      await _wake();
    } catch (_) {
      // best effort
    }
  }

  String _errorCode(http.Response r) {
    try {
      return (jsonDecode(r.body) as Map<String, dynamic>)['error'] as String? ?? 'error';
    } catch (_) {
      return 'error';
    }
  }

  Map<String, dynamic> _json(http.Response r) {
    if (r.body.isEmpty) return {};
    try {
      final v = jsonDecode(r.body);
      return v is Map<String, dynamic> ? v : {};
    } catch (_) {
      return {};
    }
  }

  /// Swaps the refresh token for a new pair. One refresh at a time.
  Future<_Refreshed>? _refreshing;
  Future<_Refreshed> _refresh({bool waitForWake = true}) =>
      _refreshing ??= _doRefresh(waitForWake: waitForWake).whenComplete(() => _refreshing = null);

  Future<_Refreshed> _doRefresh({bool waitForWake = true}) async {
    if (!session.signedIn) return _Refreshed.rejected;
    try {
      final res = await _once('POST', '/v1/auth/refresh', {'deviceId': session.deviceId, 'refreshToken': session.refreshToken}, false, null, waitForWake);
      if (res.statusCode == 200) {
        final j = _json(res);
        // Both tokens must be present before anything is applied: assigning only
        // one of the pair leaves a mismatched session that refreshes into a
        // guaranteed 401 (and can quietly sign the person out).
        final at = _strOrNull(j['accessToken']);
        final rt = _strOrNull(j['refreshToken']);
        if (at == null || at.isEmpty || rt == null || rt.isEmpty) return _Refreshed.unavailable;
        session.accessToken = at;
        session.refreshToken = rt;
        await session.save();
        _clearSessionStrikes();
        return _Refreshed.ok;
      }
      // Only a real JSON 401 from our own server counts against the session.
      // A captive-portal HTML 401 or a 400/403/404 is a network problem, never
      // a reason to sign the person out.
      if (res.statusCode == 401 && _json(res)['error'] is String) {
        _noteSessionStrike();
        return _Refreshed.rejected;
      }
      return _Refreshed.unavailable;
    } on TimeoutException {
      return _Refreshed.unavailable;
    } on SocketException {
      return _Refreshed.unavailable;
    } on HandshakeException {
      return _Refreshed.unavailable;
    } on http.ClientException {
      return _Refreshed.unavailable;
    } catch (_) {
      return _Refreshed.unavailable; // an answer the app cannot read
    }
  }

  @override
  Future<Place?> reverseGeocode(double lat, double lon) async {
    try {
      final res = await _call('GET', '/v1/geo/reverse?lat=$lat&lon=$lon', patient: false);
      return Place.fromJson(_json(res)['place']);
    } on ApiHttpError {
      return null; // 404 when the server has no geocoder, 429 when asked too often
    }
  }

  @override
  Future<Map<String, dynamic>?> routePlan({required String profile, required List<(double, double)> points, bool steps = false}) async {
    final q = [for (final p in points) '${p.$2},${p.$1}'].join(';');
    try {
      final res = await _call('GET', '/v1/geo/route?profile=${profile == 'bike' ? 'bike' : 'foot'}&steps=$steps&points=$q', patient: false);
      if (res.statusCode != 200) return null;
      final parsed = jsonDecode(res.body);
      return parsed is Map<String, dynamic> ? parsed : null;
    } catch (_) {
      return null; // any failure here just means "try the next source"
    }
  }

  /// Phone-only sign-up. No Telegram, no code: the server creates the account
  /// (or resumes the account behind a returning number) and hands back a session.
  @override
  Future<SignInResult> signUpInstant({
    required String phone,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async {
    final j = _json(await _call('POST', '/v1/auth/instant', auth: false, body: {
      'phone': phone, 'platform': platform, 'publicKey': publicKey,
      'boxPublicKey': boxPublicKey, 'locale': locale,
    }));
    session
      ..accessToken = _reqStr(j, 'accessToken')
      ..refreshToken = _reqStr(j, 'refreshToken')
      ..deviceId = _reqStr(j, 'deviceId')
      ..userId = _reqStr(j, 'userId');
    await session.save();
    return SignInResult(userId: session.userId!, isNew: j['isNew'] as bool? ?? false);
  }

  @override
  Future<bool> refreshSession() async => await _refresh() == _Refreshed.ok;

  @override
  Future<String?> fetchProfileName() async {
    try {
      final j = _json(await _call('GET', '/v1/me/profile'));
      final n = j['name'];
      return n is String && n.trim().isNotEmpty ? n.trim() : null;
    } catch (_) {
      return null;
    }
  }

  /// Returning user: the emergency code proves ownership of an existing number.
  @override
  Future<SignInResult> loginReturning({
    required String phone,
    required String emergencyCode,
    required String platform,
    required String publicKey,
    required String boxPublicKey,
    required String locale,
  }) async {
    final j = _json(await _call(
      'POST',
      '/v1/auth/returning',
      auth: false,
      body: {
        'phone': phone,
        'emergencyCode': emergencyCode,
        'platform': platform,
        'publicKey': publicKey,
        'boxPublicKey': boxPublicKey,
        'locale': locale,
      },
      limit: const Duration(seconds: 12),
      maxWakes: 1,
    ));
    session
      ..accessToken = _reqStr(j, 'accessToken')
      ..refreshToken = _reqStr(j, 'refreshToken')
      ..deviceId = _reqStr(j, 'deviceId')
      ..userId = _reqStr(j, 'userId');
    await session.save();
    return SignInResult(userId: session.userId!, isNew: false);
  }

  @override
  Future<void> saveContacts(List<({String phone, String locale})> contacts) async {
    await _call('PUT', '/v1/me/contacts', body: {
      'contacts': [for (final c in contacts) {'phone': c.phone, 'locale': c.locale}],
    });
  }

  @override
  Future<void> savePins({required String cancelPin, required String duressPin}) async {
    await _call('PUT', '/v1/me/pins', body: {'cancelPin': cancelPin, 'duressPin': duressPin});
  }

  @override
  Future<void> saveProfile({String? locale, bool? dataSaver, String? name}) async {
    await _call('PUT', '/v1/me/profile', body: {
      if (locale != null) 'locale': locale,
      if (dataSaver != null) 'dataSaver': dataSaver,
      if (name != null) 'name': name,
    });
  }

  @override
  Future<List<ContactStatus>> listContacts() async {
    // v90: patient on purpose — a sleeping free-tier server must be WOKEN,
    // not failed fast. "Check your connection" with full bars was exactly this.
    final res = await _call('GET', '/v1/me/contacts');
    final list = ContactStatus.listFromJson(_json(res)['contacts']);
    // An empty answer while a saved list exists is never accepted: a flaky
    // response or a momentary empty cache must not make someone's emergency
    // contacts disappear and reappear on screen.
    if (list.isEmpty) {
      final cached = await cachedContacts();
      if (cached != null && cached.isNotEmpty) return cached;
      throw ApiUnreachable('empty contact answer');
    }
    // v45: remember this answer on the phone, so the next open of the contacts
    // screen starts from it instantly and reconciles quietly. A cache write
    // that fails for any reason never breaks the answer itself.
    try {
      await session.store.write(_contactsCacheKey, jsonEncode([for (final c in list) c.toJson()]));
    } catch (_) {}
    return list;
  }

  @override
  Future<List<ContactStatus>?> cachedContacts() async {
    try {
      final raw = await session.store.read(_contactsCacheKey);
      if (raw == null) return null;
      return ContactStatus.listFromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> savePushToken(String token) async {
    await _call('PUT', '/v1/me/push-token', body: {'token': token});
  }

  @override
  Future<SosStartResult> startSos({required String trigger, GeoFix? geo}) async {
    final j = _json(await _call('POST', '/v1/sos', body: {'trigger': trigger, ...?geo?.toJson()}, patient: false));
    return SosStartResult(_reqStr(j, 'sosId'), _strOrNull(j['state']) ?? 'active');
  }

  @override
  Future<String> sendLocation(String sosId, GeoFix geo) async {
    final j = _json(await _call('POST', '/v1/sos/$sosId/location', body: geo.toJson(), patient: false));
    return j['state'] as String? ?? 'active';
  }

  @override
  Future<PinResult> submitPin(String? sosId, String pin) async {
    final j = _json(await _call('POST', '/v1/sos/${sosId ?? 'current'}/pin', body: {'pin': pin}, patient: false));
    switch (j['result']) {
      case 'cancelled':
        return PinResult.cancelled;
      case 'locked':
        return PinResult.locked;
      default:
        return PinResult.wrong;
    }
  }

  @override
  Future<void> lowBattery(GeoFix? geo) async {
    await _call('POST', '/v1/alerts/low-battery', body: {...?geo?.toJson()}, patient: false);
  }

  @override
  Future<void> healthAlert(GeoFix? geo) async {
    await _call('POST', '/v1/alerts/health', body: {...?geo?.toJson()}, patient: false);
  }

  // ---- inbox ----

  @override
  Future<InboxList> inbox() async => InboxList.fromJson(_json(await _call('GET', '/v1/inbox')));

  @override
  Future<InboxDetail?> inboxItem(String id) async {
    try {
      return InboxDetail.fromJson(_json(await _call('GET', '/v1/inbox/${Uri.encodeComponent(id)}', patient: false)));
    } on ApiHttpError catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<String> respondToAlert(String id) async {
    final j = _json(await _call('POST', '/v1/inbox/${Uri.encodeComponent(id)}/respond', patient: false));
    return j['result'] as String? ?? 'ok';
  }

  @override
  Future<void> decideInvite(String contactId, {required bool accept}) async {
    await _call('POST', '/v1/invites/${Uri.encodeComponent(contactId)}', body: {'decision': accept ? 'accept' : 'decline'}, patient: false);
  }

  @override
  Future<TestAlertResult> sendTestAlert() async {
    final j = _json(await _call('POST', '/v1/test-alert', patient: false));
    int n(String k) => j[k] is num ? (j[k] as num).toInt() : 0;
    return TestAlertResult(sent: n('sent'), reachable: n('reachable'), total: n('total'));
  }

  // ---- location sharing ----

  @override
  Future<ShareStartResult> startShare(List<String> contactIds, {GeoFix? geo, double? hours}) async {
    final j = _json(await _call('POST', '/v1/shares', body: {
      'contactIds': contactIds,
      if (geo != null) 'geo': geo.toJson(),
      if (hours != null) 'hours': hours,
    }));
    final expMs = (j['expiresAt'] as num?)?.toInt();
    if (expMs == null) throw ApiHttpError(502, 'bad_reply');
    return ShareStartResult(
      id: _reqStr(j, 'id'),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expMs),
      reached: (j['reached'] as num?)?.toInt() ?? 0,
      unreachable: [for (final c in (j['unreachable'] as List? ?? const [])) if (c is String) c],
    );
  }

  @override
  Future<void> updateShare(String id, GeoFix geo, {List<List<double>> path = const [], String? mode}) async {
    final body = geo.toJson();
    if (path.isNotEmpty) body['path'] = [for (final p in path) [p[0], p[1]]];
    if (mode != null) body['mode'] = mode;
    await _call('PUT', '/v1/shares/${Uri.encodeComponent(id)}/location', body: body, patient: false);
  }

  @override
  Future<void> stopShare(String id) async {
    await _call('DELETE', '/v1/shares/${Uri.encodeComponent(id)}');
  }

  @override
  Future<DateTime> extendShare(String id, double hours) async {
    final j = _json(await _call('POST', '/v1/shares/${Uri.encodeComponent(id)}/extend', body: {'hours': hours}));
    return DateTime.fromMillisecondsSinceEpoch((j['expiresAt'] as num).toInt());
  }

  @override
  Future<List<ShareInfo>> activeShares() async {
    final j = _json(await _call('GET', '/v1/shares'));
    return [for (final s in (j['shares'] as List? ?? const [])) if (s is Map<String, dynamic>) ShareInfo.fromJson(s)];
  }

  @override
  Future<List<ShareRecord>> shareHistory() async {
    final j = _json(await _call('GET', '/v1/shares/history'));
    return [for (final s in (j['history'] as List? ?? const [])) if (s is Map<String, dynamic>) ShareRecord.fromJson(s)];
  }

  @override
  /// Entitlement check must never hold the UI hostage while a sleeping server wakes.
  Future<Map<String, dynamic>> billingStatus() async => _json(await _call('GET', '/v1/billing/status', patient: false));

  @override
  Future<Map<String, dynamic>> billingConfig() async => _json(await _call('GET', '/v1/billing/config', patient: false));

  @override
  Future<String> billingCheckout(String rail, String plan, {String? email}) async {
    // A tap opens a browser: fail fast rather than spinning while a server wakes.
    final j = _json(await _call('POST', '/v1/billing/checkout', body: {
      'rail': rail, 'plan': plan, 'email': email,
    }, patient: false));
    return j['url'] as String? ?? '';
  }

  @override
  Future<bool> ringMyPhone() async {
    final j = _json(await _call('POST', '/v1/me/ring', patient: false));
    return j['ok'] is bool ? j['ok'] as bool : false;
  }

  // ----- v85: chat -----

  @override
  Future<String?> sendChat(String contactId, String body, {String? mediaMime, List<int>? mediaBytes}) async {
    final m = mediaMime != null && mediaBytes != null
        ? {'mime': mediaMime, 'data': base64Encode(mediaBytes)}
        : null;
    // A tap must feel instant: never wait for the free-tier host to wake (up to
    // 240 s in the old patient path), fail fast into the honest outbox instead.
    // _once makes at most one fallback-host attempt, with no extra wake wait.
    final j = _json(await _call(
      'POST',
      '/v1/chat',
      body: {
        'contactId': contactId,
        'body': body,
        if (m != null) 'media': m,
      },
      patient: false,
      // Fast bound: with up to two candidate hosts this is at most ~6 s for a
      // text and ~30 s for a photo / voice note before the honest outbox takes
      // over and retries automatically - no minute-long "Waiting..." stalls.
      limit: m != null ? const Duration(seconds: 15) : const Duration(seconds: 3),
    ));
    return j['id'] is String ? j['id'] as String : null;
  }

  @override
  Future<String?> editChat(String id, String body) async {
    try {
      final j = _json(await _call('PATCH', '/v1/chat/$id', body: {'body': body}));
      return j['body'] is String ? j['body'] as String : null;
    } on ApiHttpError catch (e) {
      if (e.status == 404) return null; // not editable (too old / not mine)
      rethrow;
    }
  }

  @override
  Future<bool> deleteChat(String id) async {
    try {
      _json(await _call('DELETE', '/v1/chat/$id'));
      return true;
    } on ApiHttpError catch (e) {
      if (e.status == 404) return true; // already gone: treat as deleted
      rethrow;
    }
  }

  @override
  Future<List<int>?> fetchChatMedia(String id) async {
    // Photos and voice notes are several MB: 30 s per host. Try the pinned
    // host first, refresh the token once on 401, then retry once on the
    // fallback host. Only a real 200 with bytes is accepted.
    const limit = Duration(seconds: 30);
    final path = '/v1/chat/media/${Uri.encodeComponent(id)}';
    Future<http.Response> get(String base) => http
        .get(Uri.parse('$base$path'), headers: chatMediaHeaders())
        .timeout(limit);

    Future<List<int>?> fromBase(String base) async {
      try {
        var res = await get(base);
        if (res.statusCode == 401 && session.accessToken != null) {
          final r = await _refresh(waitForWake: false);
          if (r == _Refreshed.ok) {
            // chatMediaHeaders() reads the freshly saved accessToken.
            res = await get(base);
          } else if (r == _Refreshed.rejected) {
            return null; // the session is gone; retrying the same host cannot help
          }
        }
        if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
          _pinBase(base); // the host that actually served the media is reachable
          return res.bodyBytes;
        }
        return null;
      } catch (_) {
        // 404 for a local outbox id, offline, timeout: let the caller show a
        // clean retry placeholder instead of throwing.
        return null;
      }
    }

    final first = await fromBase(_base);
    if (first != null) return first;
    final fallback = _nextBase();
    if (fallback == null) return null;
    return fromBase(fallback);
  }

  @override
  // v92: the host race pins the REACHABLE host in _base. Using the original
  // baseUrl here sent media requests to a blackholed host on MTN, which is why
  // photos were blank and voice notes showed 0:00 while text chat worked.
  String chatMediaUrl(String id) => '$_base/v1/chat/media/$id';

  @override
  Map<String, String> chatMediaHeaders() =>
      session.accessToken == null ? const {} : {'authorization': 'Bearer ${session.accessToken}'};

  @override
  Future<Map<String, dynamic>?> fetchUserData() async {
    try {
      return _json(await _call('GET', '/v1/me/data')) as Map<String, dynamic>?;
    } catch (_) {
      return null; // offline or signed out: the phone copy stays authoritative
    }
  }

  @override
  Future<bool> saveUserData(Map<String, String> data, DateTime at) async {
    try {
      await _call('PUT', '/v1/me/data', body: {'data': data, 'at': at.millisecondsSinceEpoch});
      return true;
    } catch (_) {
      return false; // retry on the next app open
    }
  }

  @override
  Future<bool> sendPresence(double lat, double lon, DateTime at, String message) async {
    try {
      await _call('PUT', '/v1/me/presence', body: {
        'lat': lat, 'lon': lon, 'at': at.millisecondsSinceEpoch, 'message': message,
      }, patient: false);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> contactsPresence() async {
    try {
      final j = _json(await _call('GET', '/v1/contacts/presence'));
      return [for (final p in (j['people'] as List? ?? const [])) if (p is Map<String, dynamic>) p];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<bool> sendProgress(Map<String, num> values, List<String> badges, DateTime at) async {
    try {
      await _call('PUT', '/v1/me/progress', body: {
        ...values, 'badges': badges, 'at': at.millisecondsSinceEpoch,
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> leaderboard(String period) async {
    final key = 'leaderboard.cache.v1.$period';
    try {
      final j = _json(await _call('GET', '/v1/leaderboard?period=$period'));
      final rows = [for (final r in (j['rows'] as List? ?? const [])) if (r is Map<String, dynamic>) r];
      if (rows.isNotEmpty) {
        // Remember the last real board so a momentary empty/flaky answer can
        // never wipe the leaderboard on screen.
        try { await session.store.write(key, jsonEncode(rows)); } catch (_) {}
        return rows;
      }
    } catch (_) {}
    try {
      final raw = await session.store.read(key);
      if (raw != null) {
        final cached = jsonDecode(raw);
        if (cached is List) return [for (final r in cached) if (r is Map<String, dynamic>) r];
      }
    } catch (_) {}
    return const [];
  }

  @override
  Future<List<Map<String, dynamic>>> chatThreads() async => [
        for (final t in (_json(await _call('GET', '/v1/chat'))['threads'] as List? ?? const []))
          if (t is Map<String, dynamic>) t,
      ];

  @override
  Future<List<Map<String, dynamic>>> chatMessages(String contactId) async => [
        for (final m in (_json(await _call('GET', '/v1/chat/$contactId'))['messages'] as List? ?? const []))
          if (m is Map<String, dynamic>) m,
      ];

  @override
  Future<int> ackChat(List<String> ids, {bool read = false}) async {
    if (ids.isEmpty) return 0;
    final j = _json(await _call('POST', '/v1/chat/ack', body: {'ids': ids, 'read': read}));
    return j['acked'] is num ? (j['acked'] as num).toInt() : 0;
  }

  @override
  Future<List<Map<String, dynamic>>> chatDeliveredSince(int since) async => [
        for (final d in (_json(await _call('GET', '/v1/chat/delivered?since=$since'))['delivered'] as List? ?? const []))
          if (d is Map<String, dynamic>) d,
      ];

  @override
  Future<List<Map<String, dynamic>>> familyMembers() async {
    final j = _json(await _call('GET', '/v1/billing/family', patient: false));
    return [for (final m in (j['members'] as List? ?? const [])) if (m is Map<String, dynamic>) m];
  }

  @override
  Future<bool> familyAdd(String phone) async {
    await _call('POST', '/v1/billing/family', body: {'phone': phone}, patient: false);
    return true;
  }

  @override
  Future<bool> familyRemove(String userId) async {
    await _call('DELETE', '/v1/billing/family/${Uri.encodeComponent(userId)}', patient: false);
    return true;
  }
}

/// One row of the share history list: a past share and how many contacts saw it.
class ShareRecord {
  const ShareRecord({required this.id, required this.startedAt, required this.endedAt, required this.recipients});
  final String id;
  final DateTime startedAt;
  final DateTime endedAt;
  final int recipients;

  factory ShareRecord.fromJson(Map<String, dynamic> j) => ShareRecord(
        id: switch (j['id']) { String v => v, _ => '' },
        startedAt: DateTime.fromMillisecondsSinceEpoch((j['startedAt'] as num? ?? 0).toInt()),
        endedAt: DateTime.fromMillisecondsSinceEpoch((j['endedAt'] as num? ?? 0).toInt()),
        recipients: (j['recipients'] as num? ?? 0).toInt(),
      );
}
