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
    final variants = [
      '🔥 $activeDays-DAY STREAK! Your flame is undefeated — 10 minutes today keeps it roaring $cheer',
      '⚡ $activeDays days strong! Don\'t let the streak owl hoot at you. A quick walk seals it 🐥🔥',
      '🏅 $activeDays active days in a row — you\'re basically a legend. One more session? 🦸$cheer',
    ];
    return variants[seed.abs() % variants.length];
  }
  if (rank == 1 && myKm > 0) {
    final variants = [
      '👑 CROWN CHECK: You\'re #1 on the $period board! Defend it with one happy walk 🐾✨',
      '😎 Still the boss at #1! Your friends are chasing ${myKm.toStringAsFixed(1)} km — show them the crown 💪',
    ];
    return variants[seed.abs() % variants.length];
  }
  if (ahead != null && gap > 0.02 && gap <= 5) {
    final who = (name != null && name.isNotEmpty && name != 'Contact') ? name : 'the next spot';
    final variants = [
      '🏆 Just ${gap.toStringAsFixed(1)} km to $who! One sparkly walk and the crown is yours $cheer',
      '😤 ${gap.toStringAsFixed(1)} km and you pass $who. Your cape is already ready 🦸💨',
      '🎯 So close! ${gap.toStringAsFixed(1)} km between you and #$rank. Go get that sparkle ✨',
    ];
    return variants[seed.abs() % variants.length];
  }
  if (ahead != null && gap > 5) {
    return '🚀 ${gap.toStringAsFixed(1)} km to the next spot! Your friends are cheering you on — lace up 🥾$cheer';
  }
  if (myKm <= 0) {
    final variants = [
      '🌱 Fresh $period board! A 5-minute stroll puts you on the map 👟$cheer',
      '👋 Your friends are already moving! One tiny walk gets your name on the leaderboard 🎉',
    ];
    return variants[seed.abs() % variants.length];
  }
  return '🥈 You\'re #$rank this $period — one little push could flip the whole board $cheer';
}

/// Progress percentage for the designed notification's level bar, from real km.
int nudgeProgressFor(List<Map<String, dynamic>> rows) {
  final me = rows.indexWhere((r) => r['me'] == true);
  if (me < 0) return 0;
  double kmOf(Map<String, dynamic> r) => (r['km'] as num?)?.toDouble() ?? 0.0;
  if (me == 0) return 100;
  final ahead = kmOf(rows[me - 1]);
  if (ahead <= 0) return 50;
  return ((kmOf(rows[me]) / ahead) * 100).round().clamp(0, 99).toInt();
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
      // Always refresh the real-data nudge cache so the native keep-alive alarm
      // can post a Duolingo-style reminder even when the app has not been opened.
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
      final progress = nudgeProgressFor(labelled);
      final me = labelled.indexWhere((r) => r['me'] == true);
      final badge = activeDays >= 3 ? '🔥' : (me == 0 ? '👑' : '🏆');
      final level = me == 0 ? 'CROWN DEFENCE • #1' : 'YOUR PROGRESS • $progress%';
      await cacheEngagementNudge('Keep your streak alive!', message, progress: progress, badge: badge);

      final raw = await store.read(_lastKey);
      final last = raw == null ? null : int.tryParse(raw);
      if (last != null && now.difference(DateTime.fromMillisecondsSinceEpoch(last)) < _cooldown) return;
      await showEngagementNote('Keep your streak alive!', message, progress: progress, badge: badge, level: level);
      await store.write(_lastKey, '${now.millisecondsSinceEpoch}');
    } catch (_) {
      // A nudge is optional: a failed call never disturbs the app.
    } finally {
      _busy = false;
    }
  }
}
