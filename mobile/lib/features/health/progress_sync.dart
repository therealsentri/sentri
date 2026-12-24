import 'awards.dart';
import 'exercise_controller.dart';
import '../../core/net/api.dart';

/// Publishes this phone's REAL exercise totals to the friends' leaderboard.
/// Called after every saved workout, on app start, on reconnect, and when the
/// leaderboard opens, so ranking always reflects actual progress without the
/// person having to open the leaderboard first.
Future<void> publishExerciseProgress({
  required SentriApi api,
  required ExerciseController exercise,
  required AwardStore awards,
}) async {
  final now = DateTime.now();
  final startWeek = now.subtract(Duration(days: now.weekday - 1));
  final startMonth = DateTime(now.year, now.month, 1);
  final startYear = DateTime(now.year, 1, 1);
  double sum(DateTime from) => exercise.history
      .where((r) => r.start.isAfter(from))
      .fold<double>(0.0, (a, r) => a + r.km);
  await api.sendProgress(
    {
      'weekKm': sum(startWeek),
      'monthKm': sum(startMonth),
      'yearKm': sum(startYear),
      'steps': exercise.history.fold<int>(0, (a, r) => a + r.steps),
    },
    [for (final a in awards.awards) a.kind.name],
    now,
  );
}
