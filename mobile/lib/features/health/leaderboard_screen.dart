import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/contact_names.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/widgets/avatar_icons.dart';
import '../../core/widgets/flat.dart';
import '../../core/widgets/glass.dart';
import 'awards.dart';
import 'exercise_controller.dart';

/// The playful friends' leaderboard from the reference reel: a spring horizontal
/// carousel of pastel rank bars with the chosen guardian characters popping over
/// the top, a pinned Badges card, a floating pill tab bar, and real server data.
/// Every name, rank, step count and distance comes from the server (with the
/// phone's saved contact names taking priority); nothing is invented.
class LeaderboardScreen extends StatefulWidget {
  const LeaderboardScreen({
    super.key,
    required this.api,
    required this.i18n,
    required this.exercise,
    required this.awards,
    this.contactNames,
    this.onOpenMap,
    this.onOpenChats,
    this.onOpenShop,
  });
  final SentriApi api;
  final I18n i18n;
  final ExerciseController exercise;
  final AwardStore awards;
  final ContactNames? contactNames;
  final VoidCallback? onOpenMap;
  final VoidCallback? onOpenChats;
  final VoidCallback? onOpenShop;

  @override
  State<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends State<LeaderboardScreen> with SingleTickerProviderStateMixin {
  String _period = 'week';
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;
  double _scroll = 0;
  late final AnimationController _rise = AnimationController(vsync: this, duration: const Duration(milliseconds: 950));
  late final PageController _page = PageController(viewportFraction: 0.30);

  static const _pastels = <Color>[
    Color(0xFFF9A8D4), // pink
    Color(0xFFC6F16E), // lime
    Color(0xFFFDBA74), // peach
    Color(0xFF86EFAC), // mint
    Color(0xFFC4B5FD), // lavender
    Color(0xFF7DD3FC), // sky
    Color(0xFFFCD34D), // amber
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_rise.forward());
    unawaited(_load());
  }

  @override
  void dispose() {
    _page.dispose();
    _rise.dispose();
    super.dispose();
  }

  Future<void> _load() async {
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
    if (!Flat.still(context)) unawaited(_rise.forward(from: 0));
    // Reel behaviour: land on the "You" bar after the spring entrance.
    final me = rows.indexWhere((r) => r['me'] == true);
    if (me >= 0 && _page.hasClients) {
      unawaited(_page.animateToPage(me, duration: const Duration(milliseconds: 650), curve: Curves.easeOutCubic));
    }
  }

  int _avatarIndex(String id) => id.hashCode.abs() % SentriAvatarPainter.count;
  String get _nameKey => switch (_period) { 'month' => 'monthKm', 'year' => 'yearKm', _ => 'weekKm' };
  int _rankOf(Map<String, dynamic> r, int index) => (r['rank'] as num?)?.toInt() ?? index + 1;
  double _kmOf(Map<String, dynamic> r) => ((r[_nameKey] as num?) ?? 0).toDouble();
  Color _pastel(int place) => _pastels[(math.max(1, place) - 1) % _pastels.length];

  @override
  Widget build(BuildContext context) {
    final t = widget.i18n.t;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final still = Flat.still(context);
    final meIndex = _rows.indexWhere((r) => r['me'] == true);
    // Server owns competition ranking (ties share a place); fall back to position only with an old backend.
    final rank = meIndex < 0 ? 0 : _rankOf(_rows[meIndex], meIndex);
    final earned = widget.awards.awards.map((a) => a.kind).toSet();
    final maxKm = _rows.fold<double>(1, (a, x) => math.max(a, _kmOf(x)));
    // Gap to the person directly ahead, exactly like the reel's subtitle.
    final ahead = meIndex > 0 ? _rows[meIndex - 1] : null;
    final gap = ahead == null || meIndex < 0 ? 0.0 : math.max(0.0, _kmOf(ahead) - _kmOf(_rows[meIndex]));
    final subtitle = rank == 0
        ? t('leaderboard.top')
        : ahead == null
            ? "You're #$rank on the board"
            : "You're #$rank · ${gap.toStringAsFixed(1)} ${t('leaderboard.km')} behind ${ahead['name'] ?? 'Contact'}";

    final headerFade = (1.0 - (_scroll / 140.0).clamp(0.0, 0.45).toDouble()).toDouble();

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: GlassBackdrop(
        child: SafeArea(
          child: Stack(children: [
            RefreshIndicator(
              onRefresh: _load,
              child: NotificationListener<ScrollNotification>(
                onNotification: (n) {
                  if (n.metrics.axis == Axis.vertical && (n.metrics.pixels - _scroll).abs() > 2 && mounted) {
                    setState(() => _scroll = n.metrics.pixels);
                  }
                  return false;
                },
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(parent: BouncingScrollPhysics(decelerationRate: ScrollDecelerationRate.fast)),
                  padding: const EdgeInsets.fromLTRB(0, 6, 0, 228),
                  children: [
                    // Header: one title, round bar-chart action, dynamic rank subtitle.
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 18, 0),
                      child: Row(children: [
                        Expanded(child: Opacity(opacity: headerFade, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(t('leaderboard.title'), style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, letterSpacing: -0.6, height: 1.1)),
                          const SizedBox(height: 6),
                          Text(subtitle, style: TextStyle(fontSize: 14, height: 1.35, color: Flat.muted(context))),
                        ]))),
                        const SizedBox(width: 10),
                        Material(
                          color: dark ? const Color(0xFF242530) : const Color(0xFFF0F0F5),
                          shape: CircleBorder(side: BorderSide(color: Flat.hairline(context))),
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: _pickPeriod,
                            child: const SizedBox(width: 40, height: 40, child: Icon(Icons.bar_chart_rounded, size: 20)),
                          ),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 18),
                    // Week / Month / Year segmented pill with checkmark on the selected one.
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: dark ? const Color(0xFF20212A) : const Color(0xFFECECF2),
                          borderRadius: BorderRadius.circular(26),
                        ),
                        child: Row(children: [
                          for (final p in ['week', 'month', 'year'])
                            Expanded(
                              child: GestureDetector(
                                onTap: () { if (_period == p) return; setState(() { _period = p; _loading = true; }); unawaited(_load()); },
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOutCubic,
                                  padding: const EdgeInsets.symmetric(vertical: 10),
                                  decoration: BoxDecoration(
                                    color: _period == p ? (dark ? Colors.white : Colors.white) : Colors.transparent,
                                    borderRadius: BorderRadius.circular(22),
                                  ),
                                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                                    if (_period == p) ...[
                                      Icon(Icons.check, size: 15, color: dark ? const Color(0xFF17181C) : const Color(0xFF0E08A3)),
                                      const SizedBox(width: 4),
                                    ],
                                    Text(p[0].toUpperCase() + p.substring(1),
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                          color: _period == p ? (dark ? const Color(0xFF17181C) : const Color(0xFF0E08A3)) : Flat.muted(context),
                                        )),
                                  ]),
                                ),
                              ),
                            ),
                        ]),
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (_loading)
                      const Padding(padding: EdgeInsets.symmetric(vertical: 120), child: Center(child: CircularProgressIndicator()))
                    else if (_rows.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(28),
                        child: Column(children: [
                          const Icon(Icons.emoji_events_outlined, size: 48, color: Color(0xFF6A5FF0)),
                          const SizedBox(height: 10),
                          Text(t('leaderboard.empty'), textAlign: TextAlign.center, style: TextStyle(color: Flat.muted(context))),
                        ]),
                      )
                    else ...[
                      // Spring horizontal carousel of ALL ranks, lowest rank to #1.
                      SizedBox(
                        height: 352,
                        child: AnimatedBuilder(
                          animation: _rise,
                          builder: (context, _) => PageView.builder(
                            controller: _page,
                            physics: const BouncingScrollPhysics(parent: PageScrollPhysics()),
                            itemCount: _rows.length,
                            itemBuilder: (context, i) {
                              final r = _rows[i];
                              final place = _rankOf(r, i);
                              final t0 = (i * 0.045).clamp(0.0, 0.55).toDouble();
                              final staggered = still ? 1.0 : Curves.easeOutBack.transform(
                                Interval(t0, (t0 + 0.45).clamp(0.0, 1.0).toDouble()).transform(_rise.value.clamp(0.0, 1.0).toDouble()),
                              );
                              return _pillar(context, r, place, maxKm, staggered.clamp(0.0, 1.1), dark);
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),
                      // Honest ranked friends list below the carousel.
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Row(children: [
                          const Icon(Icons.emoji_events_outlined, color: Color(0xFF6A5FF0), size: 20),
                          const SizedBox(width: 8),
                          Text('Friends ranking', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                          const Spacer(),
                          Text('${_rows.length}', style: TextStyle(color: Flat.muted(context), fontWeight: FontWeight.w700)),
                        ]),
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Column(children: [
                          for (var i = 0; i < _rows.length; i++) _rankRow(context, _rows[i], i, maxKm),
                        ]),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // Pinned bottom "Badges" card + floating pill tab bar (reference reel).
            Positioned(
              left: 0, right: 0, bottom: 0,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                _badgesCard(context, earned, dark),
                const SizedBox(height: 10),
                _bottomPill(context, dark),
                const SizedBox(height: 10),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _pillar(BuildContext context, Map<String, dynamic> r, int place, double maxKm, double rise, bool dark) {
    final km = _kmOf(r);
    final pastel = _pastel(place);
    final deep = Color.lerp(pastel, const Color(0xFF17181C), 0.45) ?? pastel;
    final isMe = r['me'] == true;
    final name = isMe ? 'You' : '${r['name'] ?? 'Contact'}';
    final height = (130.0 + 90.0 * (km / maxKm).clamp(0.0, 1.0)) * rise.clamp(0.0, 1.1);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
        // Avatar pops over the top of the bar, with a small name pill.
        Transform.scale(
          scale: (0.6 + 0.4 * rise).clamp(0.6, 1.05),
          child: Stack(alignment: Alignment.topCenter, children: [
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(shape: BoxShape.circle, color: dark ? const Color(0xFF242530) : Colors.white,
                  boxShadow: [BoxShadow(color: pastel.withValues(alpha: 0.35), blurRadius: 14)]),
              child: SentriAvatar(index: _avatarIndex('${r['id'] ?? r['name'] ?? ''}'), size: 64),
            ),
            if (place == 1)
              Positioned(right: 2, top: -2, child: Icon(Icons.auto_awesome, size: 18, color: pastel)),
          ]),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
          decoration: BoxDecoration(
            color: isMe ? (dark ? Colors.white : const Color(0xFF17181C)) : (dark ? const Color(0xFF242530) : Colors.white),
            borderRadius: BorderRadius.circular(12),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 6)],
          ),
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: isMe ? (dark ? const Color(0xFF17181C) : Colors.white) : null)),
        ),
        const SizedBox(height: 6),
        // Rounded-top pastel bar, fading to transparent at the bottom.
        SizedBox(
          height: height,
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                  colors: [pastel.withValues(alpha: dark ? 0.92 : 1.0), pastel.withValues(alpha: dark ? 0.28 : 0.45), pastel.withValues(alpha: 0.0)]),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text('$place', style: TextStyle(fontSize: 36, fontWeight: FontWeight.w900, height: 1.0, color: deep)),
              const SizedBox(height: 6),
              Text('${km.toStringAsFixed(1)} ${widget.i18n.t('leaderboard.km')}',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: deep.withValues(alpha: 0.85))),
            ]),
          ),
        ),
      ]),
    );
  }

  Widget _rankRow(BuildContext context, Map<String, dynamic> r, int index, double maxKm) {
    final place = _rankOf(r, index);
    final km = _kmOf(r);
    final isMe = r['me'] == true;
    final pastel = _pastel(place);
    return Container(
      margin: const EdgeInsets.only(bottom: 9),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Flat.card(context),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isMe ? pastel : Colors.transparent, width: 1.5),
      ),
      child: Row(children: [
        SizedBox(width: 26, child: Text('$place', textAlign: TextAlign.center,
            style: TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: Color.lerp(pastel, const Color(0xFF17181C), 0.35)))),
        const SizedBox(width: 8),
        SentriAvatar(index: _avatarIndex('${r['id']}'), size: 42),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('${r['name'] ?? 'Contact'}', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w800))),
            if (isMe) Container(margin: const EdgeInsets.only(left: 6), padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(color: const Color(0xFF17181C), borderRadius: BorderRadius.circular(9)),
                child: const Text('YOU', style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w800))),
          ]),
          const SizedBox(height: 5),
          ClipRRect(borderRadius: BorderRadius.circular(6), child: LinearProgressIndicator(
            value: (km / maxKm).clamp(0.0, 1.0), minHeight: 6,
            backgroundColor: pastel.withValues(alpha: 0.22),
            valueColor: AlwaysStoppedAnimation<Color>(pastel),
          )),
          const SizedBox(height: 4),
          Text('${r['steps'] ?? 0} ${widget.i18n.t('leaderboard.steps')}', style: TextStyle(fontSize: 11, color: Flat.muted(context))),
        ])),
        const SizedBox(width: 10),
        Text('${km.toStringAsFixed(1)}', style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16)),
      ]),
    );
  }

  Widget _badgesCard(BuildContext context, Set<AwardKind> earned, bool dark) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14),
      padding: const EdgeInsets.fromLTRB(18, 8, 14, 12),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF191A20) : Colors.white,
        borderRadius: BorderRadius.circular(26),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 20, offset: const Offset(0, 6))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Center(child: Container(width: 36, height: 4, margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(color: Flat.hairline(context), borderRadius: BorderRadius.circular(2)))),
        Row(children: [
          Text('Badges', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          const Spacer(),
          Text('${earned.length} of ${AwardKind.values.length}', style: TextStyle(fontSize: 13, color: Flat.muted(context), fontWeight: FontWeight.w700)),
        ]),
        const SizedBox(height: 10),
        SizedBox(height: 72, child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: AwardKind.values.length,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (context, i) {
            final k = AwardKind.values[i];
            final got = earned.contains(k);
            return GestureDetector(
              onTap: () => _badgeSheet(k, got),
              child: AnimatedOpacity(duration: const Duration(milliseconds: 250), opacity: got ? 1 : 0.42,
                child: AwardBadge(kind: k, size: 60, dim: !got)),
            );
          },
        )),
      ]),
    );
  }

  Widget _bottomPill(BuildContext context, bool dark) {
    final items = [
      ('Map', Icons.place_outlined, widget.onOpenMap),
      ('Leaderboard', Icons.bar_chart_rounded, null),
      ('Chats', Icons.chat_bubble_outline, widget.onOpenChats),
      ('Shop', Icons.storefront_outlined, widget.onOpenShop),
    ];
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF191A20) : Colors.white,
        borderRadius: BorderRadius.circular(30),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.1), blurRadius: 16)],
      ),
      child: Row(children: [
        for (final item in items)
          Expanded(child: GestureDetector(
            onTap: item.$3,
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 9),
              decoration: BoxDecoration(
                color: item.$2 == Icons.bar_chart_rounded ? (dark ? Colors.white : const Color(0xFF17181C)) : Colors.transparent,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(item.$2, size: 19, color: item.$2 == Icons.bar_chart_rounded ? (dark ? const Color(0xFF17181C) : Colors.white) : Flat.muted(context)),
                const SizedBox(height: 3),
                Text(item.$1, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700,
                    color: item.$2 == Icons.bar_chart_rounded ? (dark ? const Color(0xFF17181C) : Colors.white) : Flat.muted(context))),
              ]),
            ),
          )),
      ]),
    );
  }

  Future<void> _pickPeriod() async {
    final p = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final x in ['week', 'month', 'year'])
          ListTile(
            leading: Icon(x == _period ? Icons.check : Icons.date_range_outlined),
            title: Text(x[0].toUpperCase() + x.substring(1)),
            onTap: () => Navigator.of(ctx).pop(x),
          ),
      ])),
    );
    if (p == null || p == _period) return;
    setState(() { _period = p; _loading = true; });
    await _load();
  }

  Future<void> _badgeSheet(AwardKind kind, bool earned) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      showDragHandle: true,
      builder: (ctx) => Container(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
        decoration: BoxDecoration(
          color: Theme.of(ctx).brightness == Brightness.dark ? const Color(0xFF191A20) : Colors.white,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          AwardBadge(kind: kind, size: 112, dim: !earned),
          const SizedBox(height: 12),
          Text(kind.name, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          Text(awardLook(kind).ringNote, textAlign: TextAlign.center, style: TextStyle(color: Flat.muted(ctx))),
          const SizedBox(height: 6),
          Text(earned ? 'Earned' : 'Not yet', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: earned ? const Color(0xFF1F7A4D) : Flat.muted(ctx))),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: () => unawaited(Share.share('I earned ${kind.name} on Sentri!')),
            icon: const Icon(Icons.ios_share),
            label: Text(widget.i18n.t('leaderboard.show_friend')),
          ),
        ]),
      ),
    );
  }
}
