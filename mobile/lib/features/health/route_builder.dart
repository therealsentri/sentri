import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../../core/config.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../map/map_screen.dart' show sentriBaseLayers;
import 'exercise_controller.dart';

/// A route the person built for themselves before a walk, run or ride: the points
/// they tapped (every street they want to pass through), folded into one real
/// street route by the same free router the directions use, with an honest
/// distance and a time that matches the chosen movement's pace.
class PlannedRoute {
  const PlannedRoute({required this.points, required this.km, required this.mins});
  final List<LatLng> points;
  final double km;
  final int mins;
}

class _RouteOption {
  const _RouteOption(this.label, this.points, this.km, this.mins);
  final String label;
  final List<LatLng> points;
  final double km;
  final int mins;
}

/// The route builder, Strava's "build your own route" - on Sentri's map. Tap the
/// map once for every place the session should pass through; the route redraws
/// through all of them, with distance and minutes underneath. Undo takes the last
/// point back, Clear starts over, and "Use this route" carries the plan into the
/// session, where it is drawn as a dashed line the walked line grows along.
class RouteBuilderScreen extends StatefulWidget {
  const RouteBuilderScreen({super.key, required this.i18n, required this.mode, this.api, this.start, this.mapType = 'hybrid'});
  final I18n i18n;
  final ExerciseMode mode;

  /// The app's own API — the middleman that plans a route when the phone's
  /// carrier cannot reach the public router hosts. Optional so tests can run
  /// without one.
  final SentriApi? api;
  final String mapType;

  /// Where to open the map: the phone's last known position when there is one.
  final LatLng? start;

  @override
  State<RouteBuilderScreen> createState() => _RouteBuilderState();
}

class _RouteBuilderState extends State<RouteBuilderScreen> {
  final _map = MapController();
  final _way = <LatLng>[];
  int _seq = 0;
  bool _busy = false;
  String? _error;
  final List<_RouteOption> _options = [];
  int _selected = 0;
  List<LatLng>? get _route => _options.isEmpty ? null : _options[_selected].points;
  double get _km => _options.isEmpty ? 0 : _options[_selected].km;
  int get _mins => _options.isEmpty ? 0 : _options[_selected].mins;

  static const _maxWaypoints = 12;
  static const _headers = {'User-Agent': 'Sentri/0.1'};

  @override
  void initState() {
    super.initState();
    if (widget.start != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          _map.move(widget.start!, 16);
        } catch (_) {}
      });
    } else {
      // No last-known position: ask the phone for a fresh one, so the builder opens
      // on the person's street instead of a whole-country view that looks broken.
      // Silent on refusal - the map stays at the wide view and every tap still works.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(() async {
          try {
            final p = await Geolocator.getCurrentPosition(
              locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 8)),
            );
            if (!mounted) return;
            _map.move(LatLng(p.latitude, p.longitude), 16);
          } catch (_) {}
        }());
      });
    }
  }

  double get _paceMps => switch (widget.mode) {
        ExerciseMode.walk => 1.35, // ambling
        ExerciseMode.run => 2.6, // an easy jog
        ExerciseMode.bike => 4.17, // a normal ride
      };

  void _addWay(LatLng pt) {
    if (_way.length >= _maxWaypoints) return;
    setState(() {
      _way.add(pt);
      _options.clear();
      _selected = 0;
      _error = null;
    });
    unawaited(_plan());
  }

  void _undo() {
    if (_way.isEmpty) return;
    setState(() {
      _way.removeLast();
      _options.clear();
      _selected = 0;
      _error = null;
    });
    unawaited(_plan());
  }

  void _clear() {
    _seq++; // a stale router answer must never land after a clear
    setState(() {
      _way.clear();
      _options.clear();
      _selected = 0;
      _error = null;
      _busy = false;
    });
  }

  /// Re-plan from where the person actually is: replace the start point with a
  /// fresh GPS fix and ask the router again, keeping the destination.
  Future<void> _reroute() async {
    try {
      final pos = await Geolocator.getCurrentPosition(timeLimit: const Duration(seconds: 8));
      if (!mounted || _way.isEmpty) return;
      setState(() => _way[0] = LatLng(pos.latitude, pos.longitude));
      await _plan();
    } catch (_) {}
  }

  Future<void> _useRoute() async {
    final r = _route;
    if (r == null || r.length < 2) return;
    Navigator.of(context).pop(PlannedRoute(points: r, km: _km, mins: _mins));
  }

  /// Folds the router's answer into the plan: one polyline through every waypoint.
  /// The real street map (the car-founded one) is used on purpose, exactly like the
  /// directions do: the router's foot/bike path maps are thin in Nigeria and once
  /// turned a 2 km street trip into a 15 km "walk" through mapping stubs. The
  /// minutes come from the path's length at the chosen movement's own pace.
  Future<void> _plan() async {
    if (_way.length < 2) return;
    final t = widget.i18n.t;
    final seq = ++_seq;
    setState(() => _busy = true);

    // Sanity floor FIRST, because it decides which answers are even usable: the
    // straight-line total across the person's own taps is the shortest any
    // honest route can be. A real street route stays near it; a detour several
    // times longer (a car loop planned on the wrong network) is garbage.
    var minMeters = 0.0;
    for (var i = 1; i < _way.length; i++) {
      minMeters += const Distance()(_way[i - 1], _way[i]);
    }
    final limit = minMeters * 2.5 + 2000.0;

    final slug = switch (widget.mode) {
      ExerciseMode.walk => 'foot',
      ExerciseMode.run => 'foot',
      ExerciseMode.bike => 'bike',
    };
    Map<String, dynamic>? body = await _fetchRoutes(_way, slug, limit);
    if (!mounted || seq != _seq) return;
    if (body == null) {
      setState(() {
        _busy = false;
        _error = t('route.failed');
      });
      return;
    }
    // Anything several times longer than the straight-line total is a car-loop
    // shape; drop it. OSRM answers roughly fastest-first, but sort anyway so
    // the labels stay honest: Easy is always the quickest, Hard the slowest.
    final sane = (body['routes'] as List)
        .whereType<Map<String, dynamic>>()
        .where((r) => ((r['distance'] as num?)?.toDouble() ?? double.infinity) <= limit)
        .toList();
    sane.sort((a, b) => ((a['duration'] as num?) ?? double.infinity).compareTo((b['duration'] as num?) ?? double.infinity));
    final labels = ['Easy', 'Medium', 'Hard'];
    var options = _parseRoutes(sane.take(3).toList());

    // Three options are the point of this screen — but OSRM only answers with
    // alternatives when the street grid offers distinct ones, so most days the
    // person saw a single "Easy" chip and nowhere to compare. Synthesize the
    // missing ones the honest way: REAL street routes through a via-point
    // pushed sideways off the longest leg, so Medium and Hard are genuinely
    // different paths through the neighbourhood, not the same line relabelled.
    if (options.length < 3) {
      // Dedupe as candidates arrive: anything within 2% of what is already on
      // the chips is the same street line wearing another label, so it must not
      // eat one of the three slots.
      bool isNew(_RouteOption e) => options.every((o) => (o.km - e.km).abs() > o.km * 0.02);
      final extra = await _diverseOptions(slug, limit, 3 - options.length);
      if (!mounted || seq != _seq) return;
      for (final e in extra) {
        if (options.length >= 3) break;
        if (isNew(e)) options.add(e);
      }
      options.sort((a, b) => a.mins.compareTo(b.mins));
    }

    if (!mounted || seq != _seq) return;
    final built = <_RouteOption>[
      for (var i = 0; i < options.length; i++)
        _RouteOption(labels[i], options[i].points, options[i].km, options[i].mins),
    ];
    _options.clear();
    _options.addAll(built);
    setState(() {
      _selected = 0;
      _busy = false;
      _error = built.isEmpty ? t('route.failed') : null;
    });
    if (built.isEmpty) return;
    // Fit the whole route on screen once, the way directions do.
    final points = built.first.points;
    try {
      final latitudes = [for (final p in points) p.latitude];
      final longitudes = [for (final p in points) p.longitude];
      final north = latitudes.reduce((a, b) => a > b ? a : b);
      final south = latitudes.reduce((a, b) => a < b ? a : b);
      final east = longitudes.reduce((a, b) => a > b ? a : b);
      final west = longitudes.reduce((a, b) => a < b ? a : b);
      _map.move(LatLng((north + south) / 2, (east + west) / 2), _fitZoom(south, north));
    } catch (_) {}
  }

  /// The raw router answers for [pts], tried in three places, first sane one
  /// wins: 1) the mode's own public router direct (one quiet retry — the
  /// FOSSGIS routers occasionally hiccup under load), 2) OUR OWN SERVER as the
  /// middleman, because some mobile carriers cannot reach the public router
  /// hosts at all while the phone always reaches sentri-api, 3) the public demo
  /// server as a last resort — it speaks DRIVING, so its answers only survive
  /// when they pass the sanity limit.
  Future<Map<String, dynamic>?> _fetchRoutes(List<LatLng> pts, String slug, double limit) async {
    final query = pts.map((p) => '${p.longitude},${p.latitude}').join(';');
    bool hasSaneRoute(Map<String, dynamic> b) =>
        (b['routes'] as List).any((r) => ((r['distance'] as num?)?.toDouble() ?? double.infinity) <= limit);
    Map<String, dynamic>? body;
    for (var attempt = 1; attempt <= 2 && body == null; attempt++) {
      if (attempt > 1) await Future<void>.delayed(const Duration(milliseconds: 1200));
      try {
        final res = await http.get(Uri.parse('https://routing.openstreetmap.de/routed-$slug/route/v1/driving/$query?overview=full&geometries=geojson&steps=false&alternatives=3'), headers: _headers).timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) continue;
        final parsed = jsonDecode(res.body);
        if (parsed is Map<String, dynamic> && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
      } catch (_) {}
    }
    if (body == null && widget.api != null) {
      try {
        final parsed = await widget.api!.routePlan(
          profile: slug,
          points: [for (final w in pts) (w.latitude, w.longitude)],
        );
        if (parsed != null && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
      } catch (_) {}
    }
    if (body == null) {
      try {
        final res = await http.get(Uri.parse('https://router.project-osrm.org/route/v1/driving/$query?overview=full&geometries=geojson&steps=false&alternatives=3'), headers: _headers).timeout(const Duration(seconds: 20));
        if (res.statusCode == 200) {
          final parsed = jsonDecode(res.body);
          if (parsed is Map<String, dynamic> && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
        }
      } catch (_) {}
    }
    return body;
  }

  /// Turns raw OSRM route objects into options. Labels are applied by the
  /// caller after sorting; [garbled] answers (missing geometry, odd types) are
  /// skipped rather than thrown — an exception here once left the spinner
  /// turning forever with no route to show.
  List<_RouteOption> _parseRoutes(List<Map<String, dynamic>> rawRoutes) {
    final out = <_RouteOption>[];
    try {
      for (final r in rawRoutes) {
        final coords = ((r['geometry'] as Map<String, dynamic>)['coordinates'] ?? const <dynamic>[]) as List<dynamic>;
        final points = [for (final c in coords) LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())];
        final km = (r['distance'] as num).toDouble() / 1000.0;
        final mins = ((km * 1000.0 / _paceMps) / 60.0).ceil().clamp(1, 1440).toInt();
        out.add(_RouteOption('', points, km, mins));
      }
    } catch (_) {}
    return out;
  }

  /// Raw candidates for the missing chips: routes through via-points pushed
  /// sideways off the longest legs of the tapped plan, alternating sides and
  /// bend sizes. Each detour query also returns its own alternatives, so every
  /// answer is harvested for up to TWO lines — one of them is usually the
  /// street line the caller already shows (dropped there by distance), the
  /// other is the genuinely different path "Medium" and "Hard" should be.
  Future<List<_RouteOption>> _diverseOptions(String slug, double limit, int want) async {
    if (_way.length < 2 || want <= 0) return const [];

    // Legs sorted longest-first: the longest leg has the most room to bend into
    // a different neighbourhood street.
    final legs = [for (var i = 1; i < _way.length; i++) i];
    double legMetersOf(int i) => const Distance()(_way[i - 1], _way[i]);
    legs.sort((x, y) => legMetersOf(y).compareTo(legMetersOf(x)));
    if (legMetersOf(legs.first) < 150) return const []; // too short to bend

    final out = <_RouteOption>[];
    var attempts = 0;
    outer:
    for (final leg in legs.take(2)) {
      final a = _way[leg - 1];
      final b = _way[leg];
      final mid = LatLng((a.latitude + b.latitude) / 2, (a.longitude + b.longitude) / 2);
      final cosLat = cos(mid.latitude * pi / 180);
      final dLatM = (b.latitude - a.latitude) * 111320.0;
      final dLonM = (b.longitude - a.longitude) * 111320.0 * cosLat;
      final len = sqrt(dLatM * dLatM + dLonM * dLonM);
      if (len == 0) continue;
      final pLatM = -dLonM / len;
      final pLonM = dLatM / len;
      // A gentle bend first, then a wider one: different displacement sizes
      // push the router onto different street hierarchies.
      for (final scale in const [0.35, 0.55]) {
        for (final sign in const [1.0, -1.0]) {
          final off = (len * scale).clamp(120.0, 1500.0);
          final via = LatLng(
            mid.latitude + sign * off * pLatM / 111320.0,
            mid.longitude + sign * off * pLonM / (111320.0 * cosLat),
          );
          final pts = [..._way.sublist(0, leg), via, ..._way.sublist(leg)];
          attempts++;
          // The deliberate bend needs a little more room than the straight plan.
          final body = await _fetchRoutes(pts, slug, limit + off * 2);
          if (body == null) continue;
          final routes = (body['routes'] as List).whereType<Map<String, dynamic>>().toList();
          routes.sort((x, y) => ((x['duration'] as num?) ?? double.infinity).compareTo((y['duration'] as num?) ?? double.infinity));
          for (final r in routes.take(2)) {
            final parsed = _parseRoutes([r]);
            if (parsed.isNotEmpty) out.add(parsed.first);
          }
          // Enough raw material; the caller decides what is actually distinct.
          if (out.length >= want * 2 || attempts >= 5) break outer;
        }
      }
    }
    return out;
  }

  double _fitZoom(double south, double north) {
    final span = north - south;
    if (span <= 0.01) return 16;
    if (span > 0.5) return 11;
    if (span > 0.2) return 12.5;
    if (span > 0.08) return 14;
    return 15.5;
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        leading: const BackButton(),
        title: Row(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.route_outlined, size: 20, color: Color(0xFF6A5FF0)),
          const SizedBox(width: 8),
          Text(t('route.build')),
        ]),
      ),
      body: Stack(children: [
        Positioned.fill(
          child: FlutterMap(
            mapController: _map,
            options: MapOptions(
              initialCenter: widget.start ?? const LatLng(9.0820, 7.4730),
              initialZoom: widget.start == null ? 5.5 : 16,
              onTap: (_, pt) => _addWay(pt),
            ),
            children: [
              for (final url in sentriBaseLayers(widget.mapType).urls)
                TileLayer(urlTemplate: url, userAgentPackageName: 'ng.sentri.sentri'),
              // While the router is thinking (or there are only two points not yet
              // answered), a dashed straight line previews the order of the taps.
              if (_route == null && _way.length >= 2)
                PolylineLayer(polylines: [
                  Polyline(
                    points: List<LatLng>.of(_way),
                    strokeWidth: 3,
                    color: const Color(0xFF6A5FF0).withValues(alpha: 0.55),
                    pattern: StrokePattern.dashed(segments: [8.0, 8.0]),
                  ),
                ]),
              if (_route != null)
                PolylineLayer(polylines: [
                  Polyline(points: _route!, strokeWidth: 5, color: const Color(0xFF6A5FF0)),
                ]),
              MarkerLayer(markers: [
                for (final (i, w) in _way.indexed)
                  Marker(
                    point: w,
                    width: 30,
                    height: 30,
                    child: Container(
                      decoration: BoxDecoration(
                        color: i == 0 ? const Color(0xFF2BB673) : const Color(0xFF6A5FF0),
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 3),
                      ),
                    ),
                  ),
              ]),
              const RichAttributionWidget(attributions: [TextSourceAttribution('© OpenStreetMap contributors'), TextSourceAttribution('© CARTO')]),
            ],
          ),
        ),

        // The hint while the person is still tapping; the "drawing" note or the
        // honest error while the router answers.
        Positioned(
          left: 14,
          right: 14,
          top: 10,
          child: Column(children: [
            if (_busy)
              _pill(Row(mainAxisSize: MainAxisSize.min, children: [
                const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)),
                const SizedBox(width: 9),
                Text(t('route.busy'), style: const TextStyle(fontSize: 13, color: Colors.white, fontWeight: FontWeight.w600)),
              ]))
            else if (_error != null)
              _pill(Text(_error!, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13, color: Colors.white, fontWeight: FontWeight.w600)))
            else if (_way.isEmpty)
              _pill(Text(t('route.hint'), textAlign: TextAlign.center, style: const TextStyle(fontSize: 13, color: Colors.white, fontWeight: FontWeight.w600))),
          ]),
        ),

        // The plan's numbers and the three controls, in one panel at the bottom.
        Positioned(
          left: 14,
          right: 14,
          bottom: MediaQuery.paddingOf(context).bottom + 14,
          child: Material(
            color: dark ? const Color(0xFF17181D) : Colors.white,
            borderRadius: BorderRadius.circular(24),
            elevation: 6,
            shadowColor: Colors.black38,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
              child: Column(children: [
                Row(children: [
                  Expanded(child: _stat(t('route.planned'), _route == null ? '--' : '${_km < 1 ? _km.toStringAsFixed(2) : _km.toStringAsFixed(1)} km')),
                  Expanded(child: _stat(t('exercise.time'), _route == null ? '--' : '~$_mins min')),
                  Expanded(child: _stat(t('route.waypoints'), '${_way.length}/$_maxWaypoints')),
                ]),
                if (_options.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 38,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      itemCount: _options.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, i) => ChoiceChip(
                        label: Text('${_options[i].label} · ${_options[i].km.toStringAsFixed(1)} km · ${_options[i].mins} min'),
                        selected: _selected == i,
                        onSelected: (_) => setState(() => _selected = i),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(children: [
                  IconButton.outlined(
                    onPressed: _way.isEmpty ? null : _undo,
                    tooltip: t('route.undo'),
                    icon: const Icon(Icons.undo_rounded),
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    onPressed: _way.isEmpty ? null : _clear,
                    tooltip: t('route.clear'),
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    onPressed: _way.isEmpty || _busy ? null : _reroute,
                    tooltip: 'Reroute from here',
                    icon: const Icon(Icons.alt_route_rounded),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                      onPressed: _route == null ? null : () => unawaited(_useRoute()),
                      icon: const Icon(Icons.check_rounded, size: 22),
                      label: Text(t('route.done'), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    ),
                  ),
                ]),
              ]),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _pill(Widget child) => Material(
        color: Theme.of(context).colorScheme.primary,
        borderRadius: BorderRadius.circular(30),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: child,
        ),
      );

  Widget _stat(String label, String value) => Column(children: [
        Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: -0.4)),
        const SizedBox(height: 2),
        Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.55))),
      ]);
}
