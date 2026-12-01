import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../../core/config.dart';
import '../../core/i18n/i18n.dart';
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
    bool hasSaneRoute(Map<String, dynamic> b) =>
        (b['routes'] as List).any((r) => ((r['distance'] as num?)?.toDouble() ?? double.infinity) <= limit);

    final slug = switch (widget.mode) {
      ExerciseMode.walk => 'foot',
      ExerciseMode.run => 'foot',
      ExerciseMode.bike => 'bike',
    };
    final query = _way.map((p) => '${p.longitude},${p.latitude}').join(';');
    Map<String, dynamic>? body;

    // 1) The mode's OWN network, direct. One quiet retry: the FOSSGIS routers
    //    occasionally hiccup under load but answer fine a second later.
    for (var attempt = 1; attempt <= 2 && body == null; attempt++) {
      if (attempt > 1) await Future<void>.delayed(const Duration(milliseconds: 1200));
      try {
        final res = await http.get(Uri.parse('https://routing.openstreetmap.de/routed-$slug/route/v1/driving/$query?overview=full&geometries=geojson&steps=false&alternatives=3'), headers: _headers).timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) continue;
        final parsed = jsonDecode(res.body);
        if (parsed is Map<String, dynamic> && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
      } catch (_) {}
    }

    // 2) OUR OWN SERVER as the middleman. Some mobile carriers cannot reach the
    //    public router hosts at all — the phone was left with no route and a
    //    misleading "check your internet" message even on fast data. The phone
    //    always reaches sentri-api, and the server reaches the router.
    if (body == null && widget.api != null) {
      try {
        final parsed = await widget.api!.routePlan(
          profile: slug,
          points: [for (final w in _way) (w.latitude, w.longitude)],
        );
        if (parsed != null && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
      } catch (_) {}
    }

    // 3) Last resort only: the public demo server speaks DRIVING, so its route
    //    is still a car line — the sanity limit above decides whether it is
    //    close enough to be worth showing. A sane short detour beats nothing.
    if (body == null) {
      try {
        final res = await http.get(Uri.parse('https://router.project-osrm.org/route/v1/driving/$query?overview=full&geometries=geojson&steps=false&alternatives=3'), headers: _headers).timeout(const Duration(seconds: 20));
        if (res.statusCode == 200) {
          final parsed = jsonDecode(res.body);
          if (parsed is Map<String, dynamic> && parsed['routes'] is List && (parsed['routes'] as List).isNotEmpty && hasSaneRoute(parsed)) body = parsed;
        }
      } catch (_) {}
    }
    if (!mounted || seq != _seq) return;
    if (body == null) {
      setState(() {
        _busy = false;
        _error = t('route.failed');
      });
      return;
    }
    // Sanity floor: the straight-line total across the person's own taps is the
    // shortest any honest route can be. A real street route stays near it; a
    // detour several times longer (the car-loop shape) is garbage and gets
    // thrown out instead of shown as an "80 minute" walk.
    var minMeters = 0.0;
    for (var i = 1; i < _way.length; i++) {
      minMeters += const Distance()(_way[i - 1], _way[i]);
    }
    final limit = minMeters * 2.5 + 2000.0;
    final sane = (body['routes'] as List)
        .whereType<Map<String, dynamic>>()
        .where((r) => ((r['distance'] as num?)?.toDouble() ?? double.infinity) <= limit)
        .toList();
    // OSRM returns alternatives roughly fastest-first, but sort anyway so the
    // labels are honest: Easy is always the quickest, Hard the slowest.
    sane.sort((a, b) => ((a['duration'] as num?) ?? double.infinity).compareTo((b['duration'] as num?) ?? double.infinity));
    final rawRoutes = sane.take(3).toList();
    final labels = ['Easy', 'Medium', 'Hard'];
    final built = <_RouteOption>[];
    try {
      for (var i = 0; i < rawRoutes.length; i++) {
        final r = rawRoutes[i];
        final coords = ((r['geometry'] as Map<String, dynamic>)['coordinates'] ?? const <dynamic>[]) as List<dynamic>;
        final points = [for (final c in coords) LatLng((c[1] as num).toDouble(), (c[0] as num).toDouble())];
        final km = (r['distance'] as num).toDouble() / 1000.0;
        final mins = ((km * 1000.0 / _paceMps) / 60.0).ceil().clamp(1, 1440).toInt();
        built.add(_RouteOption(labels[i], points, km, mins));
      }
    } catch (_) {
      // A garbled router answer (missing geometry, odd types) must never escape: an
      // exception here left the spinner turning forever with no route to show.
    }
    if (!mounted || seq != _seq) return;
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
