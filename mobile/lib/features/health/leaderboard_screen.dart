import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/widgets/avatar_icons.dart';
import '../../core/widgets/flat.dart';
import 'awards.dart';
import 'exercise_controller.dart';

/// v93: the playful friends' leaderboard from the reference — a podium of the
/// people who accepted each other as emergency contacts, Week/Month/Year tabs,
/// and the exercise medals they have earned. Only real data from the server is
/// ranked; nobody is invented.
class LeaderboardScreen extends StatefulWidget {
  const LeaderboardScreen({super.key, required this.api, required this.i18n, required this.exercise, required this.awards});
  final SentriApi api;
  final I18n i18n;
  final ExerciseController exercise;
  final AwardStore awards;

  @override
  State<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends State<LeaderboardScreen> {
  String _period = 'week';
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    // Publish this phone's real totals first, then read the friends' board.
    final now = DateTime.now();
    final startWeek = now.subtract(Duration(days: now.weekday - 1));
    final startMonth = DateTime(now.year, now.month, 1);
    final startYear = DateTime(now.year, 1, 1);
    double sum(DateTime from) => widget.exercise.history
        .where((r) => r.start.isAfter(from))
        .fold<double>(0.0, (a, r) => a + r.km);
    await widget.api.sendProgress({
      'weekKm': sum(startWeek),
      'monthKm': sum(startMonth),
      'yearKm': sum(startYear),
      'steps': widget.exercise.history.fold<int>(0, (a, r) => a + r.steps),
    }, [for (final a in widget.awards.awards) a.kind.name], now);
    final rows = await widget.api.leaderboard(_period);
    if (mounted) setState(() { _rows = rows; _loading = false; });
  }

  Future<void> _pickPeriod() async {
    final p = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final x in ['week', 'month', 'year'])
          ListTile(title: Text(x[0].toUpperCase() + x.substring(1)), onTap: () => Navigator.of(ctx).pop(x)),
      ])),
    );
    if (p == null || p == _period) return;
    setState(() { _period = p; _loading = true; });
    await _load();
  }

  int _avatarIndex(String id) => id.hashCode.abs() % SentriAvatarPainter.count;

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final me = _rows.where((r) => r['me'] == true).toList();
    final rank = _rows.indexWhere((r) => r['me'] == true) + 1;
    final podium = _rows.take(3).toList();
    final ordered = podium.length >= 2 ? [podium[1], podium[0], if (podium.length > 2) podium[2]] : podium;
    final earned = widget.awards.awards.map((a) => a.kind).toSet();
    return Scaffold(
      appBar: AppBar(title: Text(t('leaderboard.title')), actions: [
        IconButton(onPressed: _pickPeriod, icon: const Icon(Icons.bar_chart), tooltip: _period),
      ]),
      body: FlatPage(
        title: t('leaderboard.title'),
        subtitle: me.isEmpty ? '' : t('leaderboard.standing', {'n': '$rank'}),
        onRefresh: _load,
        children: [
          Row(children: [
            for (final p in ['week', 'month', 'year'])
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(p[0].toUpperCase() + p.substring(1)),
                  selected: _period == p,
                  onSelected: (_) { setState(() => _period = p); unawaited(_load()); },
                ),
              ),
          ]),
          const SizedBox(height: 18),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else if (_rows.isEmpty)
            Text(t('leaderboard.empty'), style: TextStyle(color: Flat.muted(context)))
          else
            SizedBox(
              height: 230,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (final r in ordered) _pillar(context, r, _rows.indexOf(r) + 1),
                ],
              ),
            ),
          const SizedBox(height: 18),
          Text(t('leaderboard.badges'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final k in AwardKind.values)
                GestureDetector(
                  onTap: () => _badgeSheet(k, earned.contains(k)),
                  child: AwardBadge(kind: k, size: 58, dim: !earned.contains(k)),
                ),
            ],
          ),
          const SizedBox(height: 16),
          for (final r in _rows)
            Card(
              child: ListTile(
                leading: SentriAvatar(index: _avatarIndex('${r['id']}'), size: 44),
                title: Text('${r['name'] ?? '?'}', style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text('${r['steps'] ?? 0} steps · ${r['badges'] is List ? (r['badges'] as List).length : 0} badges'),
                trailing: Text('${(r['km'] as num?)?.toStringAsFixed(1) ?? '0.0'} km',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _pillar(BuildContext context, Map<String, dynamic> r, int place) {
    final km = (r['km'] as num?) ?? 0;
    final max = _rows.fold<double>(1, (a, x) => ((x['km'] as num?) ?? 0) > a ? ((x['km'] as num?) ?? 0).toDouble() : a);
    final h = 70 + 120 * (km / max).clamp(0.0, 1.0);
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
          SentriAvatar(index: _avatarIndex('${r['id']}'), size: 46),
          const SizedBox(height: 4),
          Text('${r['name'] ?? '?'}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Container(
            height: h,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topCenter, end: Alignment.bottomCenter,
                colors: [const Color(0xFF9C8FF5).withValues(alpha: 0.55), const Color(0xFF0E08A3)],
              ),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text('#$place', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 18)),
              Text('${km.toStringAsFixed(1)} km', style: const TextStyle(color: Colors.white70, fontSize: 11)),
            ]),
          ),
        ]),
      ),
    );
  }

  Future<void> _badgeSheet(AwardKind kind, bool earned) async {
    final look = awardLook(kind);
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            AwardBadge(kind: kind, size: 120, dim: !earned),
            const SizedBox(height: 16),
            Text(kind.name, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            Text(look.ringNote, textAlign: TextAlign.center, style: TextStyle(color: Flat.muted(ctx))),
          ]),
        ),
      ),
    );
  }
}
