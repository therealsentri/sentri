import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/contact_names.dart';
import '../billing/premium_state.dart';
import '../billing/upgrade_screen.dart';
import '../../core/i18n/i18n.dart';
import '../../core/net/api.dart';
import '../../core/widgets/avatar_icons.dart';
import '../../core/widgets/flat.dart';
import '../../core/widgets/pill_nav.dart';
import 'awards.dart';
import 'exercise_controller.dart';
import 'progress_sync.dart';

/// The playful friends' leaderboard from the reference reel: a light, near-white
/// screen with a spring horizontal carousel of pastel rank bars, guardian
/// avatars popping over each bar, a pinned Badges card and a floating pill tab
/// bar. Every name, rank, step count and distance comes from the server (with
/// the phone's saved contact names taking priority); nothing is invented.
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
    this.onOpenTab,
  });
  final SentriApi api;
  final I18n i18n;
  final ExerciseController exercise;
  final AwardStore awards;
  final ContactNames? contactNames;
  final VoidCallback? onOpenMap;
  final VoidCallback? onOpenChats;
  final VoidCallback? onOpenShop;
  final ValueChanged<int>? onOpenTab;

  @override
  State<LeaderboardScreen> createState() => _LeaderboardScreenState();
}

class _LeaderboardScreenState extends State<LeaderboardScreen> with SingleTickerProviderStateMixin {
  String _period = 'week';
  List<Map<String, dynamic>> _rows = const [];
  bool _loading = true;
  double _scroll = 0;
  late final AnimationController _rise = AnimationController(vsync: this, duration: const Duration(milliseconds: 950));
  late final PageController _page = PageController(viewportFraction: 0.29);

  // Pastel bar colours and their darker ink tint, in rank order (#1, #2, ...).
  static const _pastels = <Color>[
    Color(0xFFC6F16E), // lime (#1 winner)
    Color(0xFFFDBA74), // peach
    Color(0xFF86EFAC), // mint
    Color(0xFFF9A8D4), // pink
    Color(0xFFC4B5FD), // lavender
    Color(0xFF7DD3FC), // sky
    Color(0xFFFCD34D), // amber
  ];
  static const _inks = <Color>[
    Color(0xFF6E8E1E), // olive on lime
    Color(0xFFD97A36), // orange on peach
    Color(0xFF2E9B62), // green on mint
    Color(0xFFC85A8B), // berry on pink
    Color(0xFF7C63C9), // violet on lavender
    Color(0xFF2D88B8), // blue on sky
    Color(0xFFB58A10), // gold on amber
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
    await publishExerciseProgress(api: widget.api, exercise: widget.exercise, awards: widget.awards);
    final raw = await widget.api.leaderboard(_period);
    final rows = widget.contactNames == null ? raw : await widget.contactNames!.label(raw);
    if (!mounted) return;
    setState(() { _rows = rows; _loading = false; });
    if (!Flat.still(context)) unawaited(_rise.forward(from: 0));
    // Reel behavior: carousel runs from the lowest place on the left to #1 on
    // the right, and lands centered on "You".
    final reel = rows.reversed.toList();
    final me = reel.indexWhere((r) => r['me'] == true);
    if (me >= 0 && _page.hasClients) {
      unawaited(_page.animateToPage(me, duration: const Duration(milliseconds: 650), curve: Curves.easeOutCubic));
    }
  }

  int _avatarIndex(String id) => id.hashCode.abs() % SentriAvatarPainter.count;
  String get _nameKey => switch (_period) { 'month' => 'monthKm', 'year' => 'yearKm', _ => 'weekKm' };
  // Strict 1..N placement so #1 always sits above #2, even when both have 0 km.
  int _rankOf(Map<String, dynamic> r, int index) => index + 1;
  double _kmOf(Map<String, dynamic> r) => ((r[_nameKey] as num?) ?? 0).toDouble();
  Color _pastel(int place) => _pastels[(math.max(1, place) - 1) % _pastels.length];
  Color _ink(int place) => _inks[(math.max(1, place) - 1) % _inks.length];

  @override
  Widget build(BuildContext context) {
    // The leaderboard is a Premium feature: never render it for a free account,
    // and lock again as soon as a 30-day monthly plan expires.
    if (!PremiumState.freeBuild && !PremiumState.instance.premium) {
      return UpgradeScreen(api: widget.api);
    }
    final t = widget.i18n.t;
    final still = Flat.still(context);
    // Follow the app's global dark mode (ThemeChoice) while keeping the
    // reference layout, pastel bars and spring animations.
    final reel = _rows.reversed.toList();
    final meIndex = _rows.indexWhere((r) => r['me'] == true);
    final rank = meIndex < 0 ? 0 : _rankOf(_rows[meIndex], meIndex);
    final earned = widget.awards.awards.map((a) => a.kind).toSet();
    final maxKm = _rows.fold<double>(1, (a, x) => math.max(a, _kmOf(x)));
    final ahead = meIndex > 0 ? _rows[meIndex - 1] : null;
    final gap = ahead == null || meIndex < 0 ? 0.0 : math.max(0.0, _kmOf(ahead) - _kmOf(_rows[meIndex]));
    final subtitle = rank == 0
        ? t('leaderboard.top')
        : ahead == null
            ? "You're #$rank on the board"
            : "You're #$rank · ${gap.toStringAsFixed(1)} ${t('leaderboard.km')} behind ${ahead['name'] ?? 'Contact'}";
    final headerFade = (1.0 - (_scroll / 140.0).clamp(0.0, 0.45).toDouble()).toDouble();

    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0xFF0E0F12) : const Color(0xFFFAFAFC);
    final card = dark ? const Color(0xFF17181D) : Colors.white;
    final ink = dark ? Colors.white : const Color(0xFF17181C);
    final muted = dark ? Colors.white.withValues(alpha: 0.78) : const Color(0xFF8A8A96);
    final track = dark ? const Color(0xFF24252E) : const Color(0xFFEFEFF4);
    final disc = dark ? const Color(0xFF24252E) : const Color(0xFFF1F1F5);

    return Scaffold(
        backgroundColor: bg,
        body: Stack(children: [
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
                padding: const EdgeInsets.fromLTRB(0, 32, 0, 96),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 18, 0),
                    child: Row(children: [
                      Expanded(child: Opacity(opacity: headerFade, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(t('leaderboard.title'), style: TextStyle(fontSize: 28, fontWeight: FontWeight.w800, letterSpacing: -0.6, height: 1.1, color: ink)),
                        const SizedBox(height: 6),
                        Text(subtitle, style: TextStyle(fontSize: 14, height: 1.35, color: muted)),
                      ]))),
                      const SizedBox(width: 10),
                      Material(
                        color: disc,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _pickPeriod,
                          child: const SizedBox(width: 40, height: 40, child: Icon(Icons.bar_chart_rounded, size: 20, color: Color(0xFF2B2B35))),
                        ),
                      ),
                    ]),
                  ),
                  const SizedBox(height: 18),
                  // Week / Month / Year segmented pill (white selected capsule).
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(26)),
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
                                  color: _period == p ? card : Colors.transparent,
                                  borderRadius: BorderRadius.circular(22),
                                  boxShadow: _period == p ? [BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 8)] : null,
                                ),
                                child: Text(
                                  p[0].toUpperCase() + p.substring(1),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    color: _period == p
                                        ? (dark ? Colors.white : ink)
                                        : (dark ? Colors.white.withValues(alpha: 0.72) : muted),
                                  ),
                                ),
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
                        Text(t('leaderboard.empty'), textAlign: TextAlign.center, style: TextStyle(color: muted)),
                      ]),
                    )
                  else ...[
                    SizedBox(
                      height: 352,
                      child: AnimatedBuilder(
                        animation: _rise,
                        builder: (context, _) => PageView.builder(
                          controller: _page,
                          physics: const BouncingScrollPhysics(parent: PageScrollPhysics()),
                          itemCount: reel.length,
                          itemBuilder: (context, i) {
                            final r = reel[i];
                            final place = _rankOf(r, _rows.length - 1 - i);
                            final t0 = (i * 0.045).clamp(0.0, 0.55).toDouble();
                            final staggered = still ? 1.0 : Curves.easeOutBack.transform(
                              Interval(t0, (t0 + 0.45).clamp(0.0, 1.0).toDouble()).transform(_rise.value.clamp(0.0, 1.0).toDouble()),
                            );
                            return _pillar(context, r, place, maxKm, staggered.clamp(0.0, 1.1), still, reel.length);
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(children: [
                        const Icon(Icons.emoji_events_outlined, color: Color(0xFF6A5FF0), size: 20),
                        const SizedBox(width: 8),
                        const Text('Friends ranking', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                        const Spacer(),
                        Text('${_rows.length}', style: TextStyle(color: muted, fontWeight: FontWeight.w700)),
                      ]),
                    ),
                    const SizedBox(height: 10),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(children: [
                        for (var i = 0; i < _rows.length; i++) _rankRow(context, _rows[i], i, maxKm),
                      ]),
                    ),
                    const SizedBox(height: 18),
                    _badgesCard(context, earned),
                  ],
                ],
              ),
            ),
          ),
          Positioned(
            left: 0, right: 0, bottom: 0,
            child: SentriPillNav(
              labels: const ['Home', 'Map', 'Health', 'Police'],
              icons: const [Icons.home_outlined, Icons.map_outlined, Icons.monitor_heart_outlined, Icons.local_police_outlined],
              selected: const [Icons.home, Icons.map, Icons.monitor_heart, Icons.local_police],
              index: 2,
              onTap: (i) async {
                // This screen is a pushed route: switching the tab underneath
                // does nothing unless we also close this route first.
                if (mounted) Navigator.of(context).maybePop();
                await Future<void>.delayed(const Duration(milliseconds: 180));
                if (mounted) widget.onOpenTab?.call(i);
              },
            ),
          ),
        ]),
    );
  }

  Widget _pillar(BuildContext context, Map<String, dynamic> r, int place, double maxKm, double rise, bool still, int total) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final bg = dark ? const Color(0xFF0E0F12) : const Color(0xFFFAFAFC);
    final muted = dark ? Colors.white.withValues(alpha: 0.78) : const Color(0xFF8A8A96);
    final card = dark ? const Color(0xFF24252E) : Colors.white;
    final km = _kmOf(r);
    final pastel = _pastel(place);
    final ink = dark ? Colors.white : _ink(place);
    final isMe = r['me'] == true;
    final name = isMe ? 'You' : '${r['name'] ?? 'Contact'}';
    // Rank always lifts #1 above #2 even when both have 0.0 km, so the board
    // never looks like a tie at the same level.
    final rankLift = (total - place).clamp(0, 20) * 30.0;
    final height = (110.0 + rankLift + 70.0 * (km / maxKm).clamp(0.0, 1.0)) * rise.clamp(0.0, 1.1);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
        Transform.scale(
          scale: (0.6 + 0.4 * rise).clamp(0.6, 1.05),
          child: Stack(alignment: Alignment.topCenter, children: [
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(shape: BoxShape.circle, color: card,
                  boxShadow: [BoxShadow(color: pastel.withValues(alpha: 0.35), blurRadius: 14)]),
              child: SentriAvatar(index: _avatarIndex('${r['id'] ?? r['name'] ?? ''}'), size: 64),
            ),
            if (!still && rise < 0.98) ...[
              Positioned(left: -4, top: 2, child: Icon(Icons.auto_awesome, size: 13, color: pastel)),
              Positioned(right: -2, top: -2, child: Icon(Icons.auto_awesome, size: 11, color: pastel)),
            ],
          ]),
        ),
        const SizedBox(height: 4),
        // Name pill: "You" is a black pill, everyone else white.
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 3),
          decoration: BoxDecoration(
            color: isMe ? (dark ? Colors.white : const Color(0xFF17181C)) : card,
            borderRadius: BorderRadius.circular(12),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 6)],
          ),
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: isMe ? (dark ? const Color(0xFF17181C) : Colors.white) : ink)),
        ),
        // Bar begins right behind the name pill, top rounded, fading to white.
        const SizedBox(height: 6),
        SizedBox(
          height: height,
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
                  colors: [pastel, pastel.withValues(alpha: 0.72), pastel.withValues(alpha: 0.12), bg.withValues(alpha: 0.0)]),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text('$place', style: TextStyle(fontSize: 36, fontWeight: FontWeight.w800, height: 1.0, color: ink)),
              const SizedBox(height: 6),
              Text('${km.toStringAsFixed(1)} ${widget.i18n.t('leaderboard.km')}',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: ink.withValues(alpha: 0.9))),
              const SizedBox(height: 2),
              Text('${r['steps'] ?? 0} ${widget.i18n.t('leaderboard.steps')}',
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: ink.withValues(alpha: 0.8))),
            ]),
          ),
        ),
      ]),
    );
  }

  Widget _rankRow(BuildContext context, Map<String, dynamic> r, int index, double maxKm) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? Colors.white.withValues(alpha: 0.78) : const Color(0xFF8A8A96);
    final card = dark ? const Color(0xFF17181D) : Colors.white;
    final track = dark ? const Color(0xFF24252E) : const Color(0xFFEFEFF4);
    final ink = dark ? Colors.white : const Color(0xFF17181C);
    final place = _rankOf(r, index);
    final km = _kmOf(r);
    final isMe = r['me'] == true;
    final pastel = _pastel(place);
    return Container(
      margin: const EdgeInsets.only(bottom: 9),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isMe ? pastel : track, width: 1.5),
      ),
      child: Row(children: [
        SizedBox(width: 26, child: Text('$place', textAlign: TextAlign.center,
            style: TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: dark ? Colors.white : _ink(place)))),
        const SizedBox(width: 8),
        SentriAvatar(index: _avatarIndex('${r['id']}'), size: 42),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text('${r['name'] ?? 'Contact'}', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w800, color: ink))),
            if (isMe) Container(margin: const EdgeInsets.only(left: 6), padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(color: dark ? Colors.white : const Color(0xFF17181C), borderRadius: BorderRadius.circular(9)),
                child: Text('YOU', style: TextStyle(color: dark ? const Color(0xFF17181C) : Colors.white, fontSize: 9, fontWeight: FontWeight.w800))),
          ]),
          const SizedBox(height: 5),
          ClipRRect(borderRadius: BorderRadius.circular(6), child: LinearProgressIndicator(
            value: (km / maxKm).clamp(0.0, 1.0), minHeight: 6,
            backgroundColor: pastel.withValues(alpha: 0.25),
            valueColor: AlwaysStoppedAnimation<Color>(pastel),
          )),
          const SizedBox(height: 4),
          Text('${r['steps'] ?? 0} ${widget.i18n.t('leaderboard.steps')}', style: TextStyle(fontSize: 11, color: muted)),
        ])),
        const SizedBox(width: 10),
        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text('${km.toStringAsFixed(1)} ${widget.i18n.t('leaderboard.km')}', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: ink)),
          Text('${r['steps'] ?? 0} ${widget.i18n.t('leaderboard.steps')}', style: TextStyle(fontSize: 10.5, color: muted)),
        ]),
      ]),
    );
  }

  Widget _badgesCard(BuildContext context, Set<AwardKind> earned) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? Colors.white.withValues(alpha: 0.78) : const Color(0xFF8A8A96);
    final card = dark ? const Color(0xFF17181D) : Colors.white;
    final ink = dark ? Colors.white : const Color(0xFF17181C);
    final track = dark ? const Color(0xFF2E2F3A) : const Color(0xFFE1E1E8);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14),
      padding: const EdgeInsets.fromLTRB(18, 8, 14, 12),
      decoration: BoxDecoration(
        color: card,
        borderRadius: BorderRadius.circular(26),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.09), blurRadius: 20, offset: const Offset(0, 6))],
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Center(child: Container(width: 36, height: 4, margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(2)))),
        Row(children: [
          Text('Badges', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: ink)),
          const Spacer(),
          Text('${earned.length} of ${AwardKind.values.length}',
              style: TextStyle(fontSize: 13, color: muted, fontWeight: FontWeight.w700)),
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
      builder: (ctx) {
        final muted = Theme.of(ctx).brightness == Brightness.dark ? Colors.white.withValues(alpha: 0.78) : const Color(0xFF8A8A96);
        return Container(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
        decoration: BoxDecoration(color: Theme.of(ctx).brightness == Brightness.dark ? const Color(0xFF17181D) : Colors.white, borderRadius: const BorderRadius.vertical(top: Radius.circular(28))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            const Text('Badges', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
            const Spacer(),
            Text('${earned ? 1 : 0} / ${AwardKind.values.length}', style: TextStyle(color: muted, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 14),
          AwardBadge(kind: kind, size: 112, dim: !earned),
          const SizedBox(height: 12),
          Text(kind.name, style: TextStyle(fontSize: 21, fontWeight: FontWeight.w800, color: Theme.of(ctx).brightness == Brightness.dark ? Colors.white : const Color(0xFF17181C))),
          const SizedBox(height: 8),
          Text(awardLook(kind).ringNote, textAlign: TextAlign.center, style: TextStyle(color: muted)),
          const SizedBox(height: 10),
          ClipRRect(borderRadius: BorderRadius.circular(6), child: LinearProgressIndicator(
            value: earned ? 1 : 0.15, minHeight: 4, backgroundColor: Theme.of(ctx).brightness == Brightness.dark ? const Color(0xFF2E2F3A) : const Color(0xFFEFEFF4),
            valueColor: AlwaysStoppedAnimation<Color>(earned ? const Color(0xFF1F7A4D) : const Color(0xFF6A5FF0)),
          )),
          const SizedBox(height: 6),
          Text(earned ? 'Earned' : 'Not yet', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700,
              color: earned ? const Color(0xFF1F7A4D) : muted)),
          const SizedBox(height: 18),
          SizedBox(width: double.infinity, child: FilledButton.icon(
            onPressed: () => unawaited(Share.share('I earned ${kind.name} on Sentri!')),
            icon: const Icon(Icons.ios_share),
            label: Text(widget.i18n.t('leaderboard.show_friend')),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).brightness == Brightness.dark ? Colors.white : const Color(0xFF17181C), foregroundColor: Theme.of(ctx).brightness == Brightness.dark ? const Color(0xFF17181C) : Colors.white),
          )),
        ]),
        );
      },
    );
  }
}
