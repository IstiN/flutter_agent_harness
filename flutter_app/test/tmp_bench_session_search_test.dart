// THROWAWAY measurement harness — deleted before commit. Not part of the fix.
import 'package:fa/ui/widgets/session_search_field.dart';
import 'package:flutter_test/flutter_test.dart';

class _Row {
  _Row(this.id, {this.title = '', this.cwd, DateTime? updatedAt})
    : updatedAt = updatedAt ?? DateTime(2026, 1, 15, 11, 5);
  final String id;
  final String title;
  final String? cwd;
  final DateTime updatedAt;
  ({String title, String id, String? cwd, DateTime updatedAt}) fields() =>
      (title: title, id: id, cwd: cwd, updatedAt: updatedAt);
}

void main() {
  test('bench', () {
    List<_Row> rows(int n) => List<_Row>.generate(
      n,
      (i) => _Row(
        'session-$i',
        title: i % 3 == 0 ? 'goal_builder $i' : 'run $i',
        cwd: '/work/project-${i % 7}',
        updatedAt: DateTime(2026, 1, 15, 10 + i % 12, i % 60),
      ),
    );
    int search(List<_Row> r, String q) =>
        rankSessionEntries(r, q, (x) => x.fields()).length;

    // cold (first ever call, like CI shard)
    final cold = Stopwatch()..start();
    search(rows(500), 'goal_builder');
    cold.stop();
    // warm-up, not counted
    search(rows(500), 'goal_builder');
    search(rows(500), 'goal_builder');
    // steady state
    final times = <int>[];
    for (var i = 0; i < 30; i++) {
      final sw = Stopwatch()..start();
      search(rows(500), 'goal_builder');
      sw.stop();
      times.add(sw.elapsedMilliseconds);
    }
    times.sort();
    // ignore: avoid_print
    print('COLD=${cold.elapsedMilliseconds}ms '
        'min=${times.first}ms median=${times[times.length ~/ 2]}ms '
        'max=${times.last}ms');
  });
}
