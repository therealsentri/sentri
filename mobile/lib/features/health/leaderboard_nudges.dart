import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/contact_names.dart';
import '../../core/net/api.dart';
import '../../core/storage/key_value_store.dart';
import '../billing/premium_state.dart';
import '../push/push_service.dart';
import 'awards.dart';
import 'exercise_controller.dart';

/// Playful, Duolingo-style engagement nudges built ONLY from real leaderboard
/// data and real workout history. Never invents kilometres, ranks or friends.
String? nudgeFor({
  required List<Map<String, dynamic>> rows,
  required String period,
  required int activeDays,
  int seed = 0,
}) {
  if (rows.isEmpty) return null;
  final me = rows.indexWhere((r) => r['me'] == true);
  if (me < 0) return null;
  double kmOf(Map<String, dynamic> r) => (r['km'] as num?)?.toDouble() ?? 0.0;
  final rank = (rows[me]['rank'] as num?)?.toInt() ?? me + 1;
  final myKm = kmOf(rows[me]);
  final ahead = me > 0 ? rows[me - 1] : null;
  final gap = ahead == null ? 0.0 : math.max(0.0, kmOf(ahead) - myKm);
  final name = ahead?['name']?.toString().trim();
  const cheers = ['✨', '🎉', '💨', '🐥', '⚡', '🦄'];
  final cheer = cheers[seed.abs() % cheers.length];

  if (activeDays >= 3) {
    return '🔥 $activeDays active days in a row! Keep your streak blazing — 10 minutes today does it $cheer';
  }
  if (rank == 1 && myKm > 0) {
    return '👑 You\'re #1 on the $period board! Defend your crown with one more happy walk today 🐾✨';
  }
  if (ahead != null && gap > 0.02 && gap <= 5) {
    final who = (name != null && name.isNotEmpty && name != 'Contact') ? name : 'the next spot';
    return '🏆 You\'re just ${gap.toStringAsFixed(1)} km from $who! One sparkly walk and the crown is yours $cheer';
  }
  if (ahead != null && gap > 5) {
    return '🚀 ${gap.toStringAsFixed(1)} km to climb! Your friends are cheering you on — lace up and go 🥾$cheer';
  }
  if (myKm <= 0) {
    return '🌱 Fresh $period leaderboard! A 5-minute stroll puts you right on the map 👟$cheer';
  }
  return '🥈 You\'re #$rank this $period — so close! A little movement today could flip the whole board $cheer';
}

/// Sends at most one playful nudge every 8 hours, only for paying users,
/// only from real server data. Safe to call on app start, reconnect and after
/// a saved workout; never blocks the UI.
class LeaderboardNudges {
  LeaderboardNudges({required this.store, required this.api, this.contactNames});
  final KeyValueStore store;
  final SentriApi api;
  final ContactNames? contactNames;

  static const _lastKey = 'leaderboard.nudge.v1';
  static const _cooldown = Duration(hours: 8);
  Timer? _timer;
  bool _busy = false;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(hours: 2), (_) => unawaited(maybeSend()));
    unawaited(maybeSend());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> maybeSend({ExerciseController? exercise}) async {
    if (_busy || !PremiumState.instance.premium) return;
    _busy = true;
    try {
      final now = DateTime.now();
      final raw = await store.read(_lastKey);
      final last = raw == null ? null : int.tryParse(raw);
      if (last != null && now.difference(DateTime.fromMillisecondsSinceEpoch(last)) < _cooldown) return;

      final rows = await api.leaderboard('week');
      final labelled = contactNames == null ? rows : await contactNames!.label(rows);
      final activeDays = exercise == null
          ? 0
          : <String>{
              for (final r in exercise.history)
                if (now.difference(r.start).inDays < 7) '${r.start.year}-${r.start.month}-${r.start.day}',
            }.length;
      final message = nudgeFor(rows: labelled, period: 'week', activeDays: activeDays, seed: now.day);
      if (message == null) return;
      await showEngagementNote('Sentri leaderboard', message);
      await store.write(_lastKey, '${now.millisecondsSinceEpoch}');
    } catch (_) {
      // A nudge is optional: a failed call never disturbs the app.
    } finally {
      _busy = false;
    }
  }
}
