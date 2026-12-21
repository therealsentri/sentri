import 'dart:async';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/widgets/avatar_icons.dart';
import '../../core/widgets/flat.dart';
import 'awards.dart';
import 'exercise_controller.dart';

/// v93+: the playful friends' leaderboard from the reference — an animated
/// podium of the people who accepted each other as emergency contacts, real
/// exercise medals, Week/Month/Year, and a rank card that shows the TRUE rank.
/// Nothing is invented: every row comes from the server's own records.
class LeaderboardScreen extends StatefulWidget {
  const LeaderboardScreen({super.key, required this.api, required this.i18n, required this.exercise, required this.awards});
  final SentriApi api;
  final I18n i18n;
  final ExerciseController exercise;
  final AwardStore awards;

  @override
  State<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends State<LeaderboardScreen> with SingleTickerProviderStateMixin {
  String _period = 'week';
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;
  double _scroll = 0;
  late final AnimationController _rise = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    unawaited(_rise.forward());
  }

  @override
  void dispose() {
    _rise.dispose();
    super.dispose();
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
    if (!mounted) return;
    setState(() { _rows = rows; _loading = false; });
    if (rows.isNotEmpty) unawaited(_rise.forward(from: 0));
  }

  Future<void> _pickPeriod() async {
    final p = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final x in ['week', 'month', 'year'])
          ListTile(
            leading: const Icon(Icons.date_range_outlined),
            title: Text(x[0].toUpperCase() + x.substring(1)),
            onTap: () => Navigator.of(ctx).pop(x),
          ),
      ])),
    );
    if (p == null || p == _period) return;
    setState(() { _period = p; _loading = true; });
    await _load();
  }

  int _avatarIndex(String id) => id.hashCode.abs() % SentriAvatarPainter.count;
  String get _nameKey => switch (_period) { 'month' => 'monthKm', 'year' => 'yearKm', _ => 'weekKm' };

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final meIndex = _rows.indexWhere((r) => r['me'] == true);
    // The server owns competition ranking (ties share a place); fall back to the
    // array position only with an older backend answer.
    final rank = meIndex < 0 ? 0 : ((_rows[meIndex]['rank'] as num?)?.toInt() ?? meIndex + 1);
    final mine = meIndex < 0 ? null : _rows[meIndex];
    final podium = _rows.take(3).toList();
    final ordered = podium.length >= 2 ? [podium[1], podium[0], if (podium.length > 2) podium[2]] : podium;
    final earned = widget.awards.awards.map((a) => a.kind).toSet();

    return Scaffold(
      appBar: AppBar(
        title: Text(t('leaderboard.title')),
        actions: [
          IconButton(onPressed: _pickPeriod, icon: const Icon(Icons.filter_list_rounded), tooltip: _period),
        ],
      ),
      body: FlatPage(
        title: t('leaderboard.title'),
        subtitle: t('leaderboard.top'),
        onRefresh: _load,
        onScroll: (p) {
          if ((p - _scroll).abs() > 2 && mounted) setState(() => _scroll = p);
        },
        children: [
          // Rank card: the real number, the chosen character, real totals.
          Transform.translate(
            offset: Offset(0, -(_scroll.clamp(0.0, 60.0).toDouble()) * 0.12),
            child: Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(22),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft, end: Alignment.bottomRight,
                  colors: [Color(0xFF17205C), Color(0xFF0E08A3), Color(0xFF6C4BFF)],
                ),
                boxShadow: [BoxShadow(color: const Color(0xFF0E08A3).withValues(alpha: 0.28), blurRadius: 20, offset: const Offset(0, 10))],
              ),
              child: Row(children: [
                Hero(
                  tag: 'leaderboard-me',
                  child: SentriAvatar(index: _avatarIndex(mine?['id']?.toString() ?? 'me'), size: 62),
                ),
                const SizedBox(width: 14),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(t('leaderboard.rank'), style: const TextStyle(color: Colors.white70, fontSize: 12)),
                  Text(rank == 0 ? '—' : '#$rank',
                      style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w800, height: 1.1)),
                  if (rank > 0)
                    Text(t('leaderboard.standing', {'n': '$rank'}),
                        style: const TextStyle(color: Colors.white70, fontSize: 12)),
                ])),
                Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('${(mine?[_nameKey] as num?)?.toStringAsFixed(1) ?? '0.0'} ${t('leaderboard.km')}',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 16)),
                  const SizedBox(height: 4),
                  Text('${mine?['steps'] ?? 0} ${t('leaderboard.steps')}',
                      style: const TextStyle(color: Colors.white70, fontSize: 12)),
                ]),
              ]),
            ),
          ),
          const SizedBox(height: 18),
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
          const SizedBox(height: 16),
          if (_loading)
            const Center(child: CircularProgressIndicator())
          else if (_rows.isEmpty)
            Text(t('leaderboard.empty'), style: TextStyle(color: Flat.muted(context)))
          else
            AnimatedBuilder(
              animation: _rise,
              builder: (context, _) => SizedBox(
                height: 238,
                child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  for (final r in ordered) _pillar(context, r, (r['rank'] as num?)?.toInt() ?? _rows.indexOf(r) + 1),
                ]),
              ),
            ),
          const SizedBox(height: 20),
          Row(children: [
            Icon(Icons.military_tech_outlined, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 8),
            Text(t('leaderboard.badges'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 10),
          SizedBox(
            height: 96,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: AwardKind.values.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, i) {
                final k = AwardKind.values[i];
                return GestureDetector(
                  onTap: () => _badgeSheet(k, earned.contains(k)),
                  child: Column(children: [
                    AwardBadge(kind: k, size: 68, dim: !earned.contains(k)),
                    const SizedBox(height: 4),
                    Text(k.name, style: TextStyle(fontSize: 10, color: Flat.muted(context))),
                  ]),
                );
              },
            ),
          ),
          const SizedBox(height: 20),
          for (var i = 0; i < _rows.length; i++)
            Card(
              child: ListTile(
                leading: Stack(alignment: Alignment.center, children: [
                  SentriAvatar(index: _avatarIndex('${_rows[i]['id']}'), size: 44),
                  Positioned(
                    right: -4, bottom: -4,
                    child: CircleAvatar(radius: 11, backgroundColor: const Color(0xFF0E08A3),
                      child: Text('${i + 1}', style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w800))),
                  ),
                ]),
                title: Text('${_rows[i]['name'] ?? '?'}', style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text('${_rows[i]['steps'] ?? 0} ${t('leaderboard.steps')} · ${_rows[i]['badges'] is List ? (_rows[i]['badges'] as List).length : 0}'),
                trailing: Text('${(_rows[i][_nameKey] as num?)?.toStringAsFixed(1) ?? '0.0'} ${t('leaderboard.km')}',
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _pillar(BuildContext context, Map<String, dynamic> r, int place) {
    final km = (r[_nameKey] as num?) ?? 0;
    final max = _rows.fold<double>(1, (a, x) => ((x[_nameKey] as num?) ?? 0) > a ? ((x[_nameKey] as num?) ?? 0).toDouble() : a);
    final rise = 0.55 + 0.45 * _rise.value;
    final h = (78 + 116 * (km / max).clamp(0.0, 1.0)) * rise;
    final color = switch (place) {
      1 => const Color(0xFFF2C14E),
      2 => const Color(0xFFA7B6CC),
      _ => const Color(0xFFD98F63),
    };
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
          SentriAvatar(index: _avatarIndex('${r['id'] ?? r['name'] ?? ''}'), size: place == 1 ? 52 : 44),
          const SizedBox(height: 4),
          Text('${r['name'] ?? '?'}', maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: r['me'] == true ? color : null)),
          const SizedBox(height: 4),
          AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            height: h,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                  colors: [color.withValues(alpha: 0.55), const Color(0xFF0E08A3)]),
              border: Border.all(color: Colors.white.withValues(alpha: 0.25)),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Icon(place == 1 ? Icons.emoji_events : Icons.military_tech, color: Colors.white, size: place == 1 ? 22 : 18),
              Text('#$place', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 17)),
              Text('${km.toStringAsFixed(1)} ${widget.i18n.t('leaderboard.km')}', style: const TextStyle(color: Colors.white70, fontSize: 10)),
            ]),
          ),
        ]),
      ),
    );
  }

  Future<void> _badgeSheet(AwardKind kind, bool earned) async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            AwardBadge(kind: kind, size: 112, dim: !earned),
            const SizedBox(height: 14),
            Text(kind.name, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            Text(awardLook(kind).ringNote, textAlign: TextAlign.center, style: TextStyle(color: Flat.muted(ctx))),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: () => unawaited(Share.share('I earned ${kind.name} on Sentri!')),
              icon: const Icon(Icons.ios_share),
              label: Text(widget.i18n.t('leaderboard.show_friend')),
            ),
          ]),
        ),
      ),
    );
  }
}
