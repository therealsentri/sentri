import 'package:flutter_test/flutter_test.dart';
import 'package:sentri/features/health/leaderboard_nudges.dart';

void main() {
  test('nudges use real gap and playful emojis without inventing data', () {
    final rows = <Map<String, dynamic>>[
      {'id': 'c1', 'name': 'Azalia', 'km': 12.6, 'rank': 1, 'me': false},
      {'id': 'me', 'name': 'You', 'km': 11.4, 'rank': 2, 'me': true},
    ];
    final msg = nudgeFor(rows: rows, period: 'week', activeDays: 1, seed: 0);
    expect(msg, contains('1.2 km'));
    expect(msg, contains('Azalia'));
    expect(msg, contains('🏆'));
  });

  test('leader nudges defend the crown, streaks motivate, empty board stays quiet', () {
    final first = <Map<String, dynamic>>[
      {'id': 'me', 'name': 'You', 'km': 5.0, 'rank': 1, 'me': true},
    ];
    expect(nudgeFor(rows: first, period: 'week', activeDays: 1), contains('👑'));
    expect(nudgeFor(rows: first, period: 'week', activeDays: 4), contains('🔥'));
    expect(nudgeFor(rows: const [], period: 'week', activeDays: 0), isNull);
  });
}
