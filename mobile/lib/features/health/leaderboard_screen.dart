import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/contact_names.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/widgets/avatar_icons.dart';
import '../../core/widgets/flat.dart';
import 'awards.dart';
import 'exercise_controller.dart';

/// v93+: the playful friends' leaderboard from the reference â€” an animated
/// podium of the people who accepted each other as emergency contacts, real
/// exercise medals, Week/Month/Year, and a rank card that shows the TRUE rank.
/// Nothing is invented: every row comes from the server's own records.
class LeaderboardScreen extends StatefulWidget {
  const LeaderboardScreen({super.key, required this.api, required this.i18n, required this.exercise, required this.awards, this.contactNames});
  final SentriApi api;
  final I18n i18n;
  final ExerciseController exercise;
  final AwardStore awards;
  final ContactNames? contactNames;

  @override
  State<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends State<LeaderboardScreen> with SingleTickerProviderStateMixin {
  String _period = 'week';
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;
  double _scroll = 0;
  late final AnimationController _rise = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));

  @override
  void initState() {
    super.initState();
    unawaited(_load());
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
    final raw = await widget.api.leaderboard(_period);
    final rows = widget.contactNames == null ? raw : await widget.contactNames!.label(raw);
    if (!mounted) return;
    setState(() { _rows = rows; _loading = false; });
    unawaited(_rise.forward(from: 0));
  }

  int _avatarIndex(String id) => id.hashCode.abs() % SentriAvatarPainter.count;
  String get _nameKey => switch (_period) { 'month' => 'monthKm', 'year' => 'yearKm', _ => 'weekKm' };
  int _rankOf(Map<String, dynamic> r, int index) => (r['rank'] as num?)?.toInt() ?? index + 1;
  double _kmOf(Map<String, dynamic> r) => ((r[_nameKey] as num?) ?? 0).toDouble();

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final meIndex = _rows.indexWhere((r) => r['me'] == true);
    // The server owns competition ranking (ties share a place); fall back to the
    // array position only with an older backend answer.
    final rank = meIndex < 0 ? 0 : _rankOf(_rows[meIndex], meIndex);
    final mine = meIndex < 0 ? null : _rows[meIndex];
    final top3 = _rows.take(3).toList();
    // Podium order: 2nd, 1st, 3rd (1st in the middle, tallest).
    final podium = top3.length >= 2 ? <Map<String, dynamic>>[top3[1], top3[0], if (top3.length > 2) top3[2]] : top3;
    final earned = widget.awards.awards.map((a) => a.kind).toSet();
    final maxKm = _rows.fold<double>(1, (a, x) => math.max(a, _kmOf(x)));
    final periodLabel = switch (_period) { 'month' => 'Month', 'year' => 'Year', _ => 'Week' };

    return FlatPage(
      title: t('leaderboard.title'),
      subtitle: t('leaderboard.top'),
      onRefresh: _load,
      onScroll: (p) {
        if ((p - _scroll).abs() > 2 && mounted) setState(() => _scroll = p);
      },
      children: [
          // Hero rank card.
          Transform.translate(
            offset: Offset(0, -(_scroll.clamp(0.0, 60.0).toDouble()) * 0.12),
            child: Container(
              padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(28),
                gradient: const LinearGradient(
                  begin: Alignment.topLeft, end: Alignment.bottomRight,
                  colors: [Color(0xFF1A1464), Color(0xFF0E08A3), Color(0xFF7A5CFF)],
                ),
                boxShadow: [BoxShadow(color: const Color(0xFF0E08A3).withValues(alpha: 0.32), blurRadius: 26, offset: const Offset(0, 12))],
              ),
              child: Column(children: [
                Row(children: [
                  Hero(
                    tag: 'leaderboard-me',
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white.withValues(alpha: 0.5), width: 2)),
                      child: SentriAvatar(index: _avatarIndex(mine?['id']?.toString() ?? 'me'), size: 62),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(t('leaderboard.rank').toUpperCase(), style: const TextStyle(color: Colors.white70, fontSize: 11, fontWeight: FontWeight.w700, letterSpacing: 1.1)),
                    const SizedBox(height: 2),
                    Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      Text(rank == 0 ? 'â€”' : '#$rank',
                          style: const TextStyle(color: Colors.white, fontSize: 36, fontWeight: FontWeight.w900, height: 1.0)),
                      if (rank > 0) ...[
                        const SizedBox(width: 8),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(periodLabel, style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ]),
                    if (rank > 0)
                      Text(t('leaderboard.standing', {'n': '$rank'}),
                          style: const TextStyle(color: Colors.white70, fontSize: 12)),
                  ])),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(18)),
                    child: Column(children: [
                      Text('${(mine?[_nameKey] as num?)?.toStringAsFixed(1) ?? '0.0'}',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 20)),
                      Text(t('leaderboard.km'), style: const TextStyle(color: Colors.white70, fontSize: 11, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 4),
                      Text('${mine?['steps'] ?? 0} ${t('leaderboard.steps')}',
                          style: const TextStyle(color: Colors.white70, fontSize: 11)),
                    ]),
                  ),
                ]),
                const SizedBox(height: 14),
                // Period selector inside the hero.
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(16)),
                  child: Row(children: [
                    for (final p in ['week', 'month', 'year'])
                      Expanded(
                        child: GestureDetector(
                          onTap: () { if (_period == p) return; setState(() { _period = p; _loading = true; }); unawaited(_load()); },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            decoration: BoxDecoration(
                              color: _period == p ? Colors.white : Colors.transparent,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              p[0].toUpperCase() + p.substring(1),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: _period == p ? const Color(0xFF0E08A3) : Colors.white70,
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ]),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 22),
          if (_loading)
            const Padding(padding: EdgeInsets.symmetric(vertical: 40), child: Center(child: CircularProgressIndicator()))
          else if (_rows.isEmpty)
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(color: Flat.card(context), borderRadius: BorderRadius.circular(20)),
              child: Column(children: [
                const Icon(Icons.emoji_events_outlined, size: 44, color: Color(0xFF0E08A3)),
                const SizedBox(height: 10),
                Text(t('leaderboard.empty'), textAlign: TextAlign.center, style: TextStyle(color: Flat.muted(context))),
              ]),
            )
          else ...[
            // Podium.
            AnimatedBuilder(
              animation: _rise,
              builder: (context, _) => Container(
                padding: const EdgeInsets.fromLTRB(12, 18, 12, 0),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(28),
                  gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                      colors: [const Color(0xFF0E08A3).withValues(alpha: 0.06), Flat.card(context)]),
                ),
                child: SizedBox(
                  height: 280,
                  child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    for (final r in podium) _pillar(context, r, _rankOf(r, _rows.indexOf(r)), maxKm),
                  ]),
                ),
              ),
            ),
            const SizedBox(height: 22),
            Row(children: [
              const Icon(Icons.groups_rounded, color: Color(0xFF0E08A3)),
              const SizedBox(width: 8),
              Expanded(child: Text('Friends ranking', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
              Text('${_rows.length}', style: TextStyle(color: Flat.muted(context), fontWeight: FontWeight.w700)),
            ]),
            const SizedBox(height: 10),
            for (var i = 0; i < _rows.length; i++) _rankRow(context, _rows[i], i, maxKm),
          ],
          const SizedBox(height: 22),
          Row(children: [
            Icon(Icons.military_tech_outlined, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 8),
            Text(t('leaderboard.badges'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 10),
          SizedBox(
            height: 102,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: AwardKind.values.length,
              separatorBuilder: (_, __) => const SizedBox(width: 10),
              itemBuilder: (context, i) {
                final k = AwardKind.values[i];
                final got = earned.contains(k);
                return GestureDetector(
                  onTap: () => _badgeSheet(k, got),
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity: got ? 1 : 0.45,
                    child: Column(children: [
                      Container(
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: got ? const Color(0xFFF2C14E) : Colors.transparent, width: 2),
                        ),
                        child: AwardBadge(kind: k, size: 66, dim: !got),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(width: 72, child: Text(k.name, textAlign: TextAlign.center, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10, fontWeight: got ? FontWeight.w700 : FontWeight.w500, color: Flat.muted(context)))),
                    ]),
                  ),
                );
              },
            ),
          ),
        ],
      );
  }

  Widget _pillar(BuildContext context, Map<String, dynamic> r, int place, double maxKm) {
    final km = _kmOf(r);
    final rise = Curves.easeOutBack.transform(_rise.value.clamp(0.0, 1.0));
    final isFirst = place == 1;
    final h = (isFirst ? 132.0 : place == 2 ? 96.0 : 76.0) + 50.0 * (km / maxKm).clamp(0.0, 1.0);
    final color = switch (place) { 1 => const Color(0xFFF4C542), 2 => const Color(0xFFB8C7D9), _ => const Color(0xFFD89A63) };
    final dark = switch (place) { 1 => const Color(0xFFC98A00), 2 => const Color(0xFF7E8EA3), _ => const Color(0xFFB06A3A) };
    final medal = switch (place) { 1 => 'ðŸ¥‡', 2 => 'ðŸ¥ˆ', _ => 'ðŸ¥‰' };
    final avatarSize = isFirst ? 62.0 : 50.0;
    return Expanded(
      child: Padding(
        padding: EdgeInsets.only(left: 6, right: 6, top: isFirst ? 0 : 28),
        child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
          if (isFirst)
            const Padding(
              padding: EdgeInsets.only(bottom: 2),
              child: Icon(Icons.workspace_premium_rounded, color: Color(0xFFF4C542), size: 28),
            ),
          Stack(alignment: Alignment.bottomRight, children: [
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: color, width: 3),
                  boxShadow: [BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 14)]),
              child: SentriAvatar(index: _avatarIndex('${r['id'] ?? r['name'] ?? ''}'), size: avatarSize),
            ),
            CircleAvatar(radius: 12, backgroundColor: color, child: Text(medal, style: const TextStyle(fontSize: 12))),
          ]),
          const SizedBox(height: 6),
          Text('${r['name'] ?? '?'}', maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: isFirst ? 13 : 12, fontWeight: FontWeight.w800, color: r['me'] == true ? const Color(0xFF0E08A3) : null)),
          Text('${km.toStringAsFixed(1)} ${widget.i18n.t('leaderboard.km')}',
              style: TextStyle(fontSize: 10, color: Flat.muted(context), fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          SizedBox(
            height: h * rise,
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
                gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                    colors: [color, dark, const Color(0xFF0E08A3)]),
                boxShadow: [BoxShadow(color: color.withValues(alpha: 0.25), blurRadius: 10, offset: const Offset(0, 4))],
              ),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Text('$place', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: isFirst ? 34 : 26, height: 1.0)),
                const SizedBox(height: 4),
                Text(isFirst ? 'WINNER' : place == 2 ? '2ND' : '3RD',
                    style: const TextStyle(color: Colors.white70, fontWeight: FontWeight.w800, fontSize: 10, letterSpacing: 1.2)),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _rankRow(BuildContext context, Map<String, dynamic> r, int index, double maxKm) {
    final place = _rankOf(r, index);
    final km = _kmOf(r);
    final isMe = r['me'] == true;
    final progress = (km / maxKm).clamp(0.0, 1.0);
    final medalColor = switch (place) { 1 => const Color(0xFFF4C542), 2 => const Color(0xFFB8C7D9), 3 => const Color(0xFFD89A63), _ => null };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: isMe ? const Color(0xFF0E08A3).withValues(alpha: 0.08) : Flat.card(context),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isMe ? const Color(0xFF0E08A3).withValues(alpha: 0.35) : Colors.transparent, width: 1.4),
      ),
      child: Row(children: [
        SizedBox(
          width: 28,
          child: medalColor != null
              ? Icon(Icons.workspace_premium_rounded, color: medalColor, size: 24)
              : Text('$place', textAlign: TextAlign.center, style: TextStyle(fontWeight: FontWeight.w800, color: Flat.muted(context))),
        ),
        const SizedBox(width: 8),
        SentriAvatar(index: _avatarIndex('${r['id']}'), size: 44),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('${r['name'] ?? '?'}', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w800, color: isMe ? const Color(0xFF0E08A3) : null))),
            if (isMe)
              Container(
                margin: const EdgeInsets.only(left: 6),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xFF0E08A3), borderRadius: BorderRadius.circular(10)),
                child: const Text('YOU', style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w800)),
              ),
          ]),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 6,
              backgroundColor: const Color(0xFF0E08A3).withValues(alpha: 0.08),
              valueColor: AlwaysStoppedAnimation<Color>(isMe ? const Color(0xFF0E08A3) : const Color(0xFF7A8CFF)),
            ),
          ),
          const SizedBox(height: 3),
          Text('${r['steps'] ?? 0} ${widget.i18n.t('leaderboard.steps')} Â· ${r['badges'] is List ? (r['badges'] as List).length : 0} badges',
              style: TextStyle(fontSize: 11, color: Flat.muted(context))),
        ])),
        const SizedBox(width: 10),
        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text('${km.toStringAsFixed(1)}', style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16)),
          Text(widget.i18n.t('leaderboard.km'), style: TextStyle(fontSize: 10, color: Flat.muted(context))),
        ]),
      ]),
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

