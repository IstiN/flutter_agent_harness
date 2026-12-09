import 'package:fa/ui/network/stable_session_order.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Row {
  const _Row(this.id, this.activity, {this.live = false});
  final String id;
  final DateTime? activity;
  final bool live;
}

DateTime _at(int minute) => DateTime.utc(2026, 11, 29, 13, minute);

int _byActivityDesc(_Row a, _Row b) {
  if (a.activity == null && b.activity != null) return 1;
  if (a.activity != null && b.activity == null) return -1;
  final byActivity = b.activity?.compareTo(a.activity!) ?? 0;
  return byActivity != 0 ? byActivity : a.id.compareTo(b.id);
}

List<String> _ids(List<_Row> rows) => [for (final row in rows) row.id];

void main() {
  group('StableSessionOrder', () {
    test('first frame sorts by activity desc, unknown activity last', () {
      final order = StableSessionOrder();
      final rows = [
        _Row('idle', null),
        _Row('old', _at(1)),
        _Row('fresh', _at(40)),
        _Row('mid', _at(20)),
      ];
      expect(_ids(order.apply(rows, (r) => r.id, _byActivityDesc)), [
        'fresh',
        'mid',
        'old',
        'idle',
      ]);
    });

    test('later frames keep the layout even when activity changes', () {
      final order = StableSessionOrder();
      order.apply(
        [_Row('a', _at(30)), _Row('b', _at(20)), _Row('c', _at(10))],
        (r) => r.id,
        _byActivityDesc,
      );
      // A reconnect republishes the roster: `c` is suddenly the freshest
      // and `a` has no activity at all. Nothing may move.
      final rows = [_Row('a', null), _Row('b', _at(21)), _Row('c', _at(55))];
      expect(_ids(order.apply(rows, (r) => r.id, _byActivityDesc)), [
        'a',
        'b',
        'c',
      ]);
    });

    test('a row that flickers out returns to its old slot', () {
      final order = StableSessionOrder();
      order.apply(
        [_Row('a', _at(30)), _Row('b', _at(20)), _Row('c', _at(10))],
        (r) => r.id,
        _byActivityDesc,
      );
      // One roster frame without `b` (catalog not caught up yet).
      expect(
        _ids(
          order.apply(
            [_Row('a', _at(31)), _Row('c', _at(32))],
            (r) => r.id,
            _byActivityDesc,
          ),
        ),
        ['a', 'c'],
      );
      // `b` is back — in its original position, not at the top.
      expect(
        _ids(
          order.apply(
            [_Row('a', _at(33)), _Row('b', _at(34)), _Row('c', _at(35))],
            (r) => r.id,
            _byActivityDesc,
          ),
        ),
        ['a', 'b', 'c'],
      );
    });

    test('live rows outrank the frozen layout, sorted by activity', () {
      final order = StableSessionOrder();
      order.apply(
        [_Row('idle', null), _Row('old', _at(10)), _Row('chat', _at(20))],
        (r) => r.id,
        _byActivityDesc,
      );
      // The user opened a conversation: `chat` went live, `idle` woke up.
      final rows = [
        _Row('idle', null),
        _Row('old', _at(11)),
        _Row('chat', _at(30), live: true),
        _Row('fresh-live', _at(40), live: true),
      ];
      expect(
        _ids(
          order.apply(
            rows,
            (r) => r.id,
            _byActivityDesc,
            isLive: (r) => r.live,
          ),
        ),
        ['fresh-live', 'chat', 'old', 'idle'],
      );
      // Both live rows later go offline: each returns to its remembered slot
      // (fresh-live was placed at the top when first seen live), and the
      // existing offline layout does not move.
      expect(
        _ids(
          order.apply(
            [
              _Row('idle', null),
              _Row('old', _at(12)),
              _Row('chat', _at(31)),
              _Row('fresh-live', _at(41)),
            ],
            (r) => r.id,
            _byActivityDesc,
            isLive: (r) => r.live,
          ),
        ),
        ['fresh-live', 'chat', 'old', 'idle'],
      );
    });

    test('genuinely new rows go on top, existing rows keep their order', () {
      final order = StableSessionOrder();
      order.apply(
        [_Row('a', _at(30)), _Row('b', _at(20))],
        (r) => r.id,
        _byActivityDesc,
      );
      final rows = [
        _Row('a', _at(30)),
        _Row('b', _at(20)),
        _Row('new-old', _at(1)),
        _Row('new-fresh', _at(59)),
      ];
      expect(_ids(order.apply(rows, (r) => r.id, _byActivityDesc)), [
        'new-fresh',
        'new-old',
        'a',
        'b',
      ]);
    });
  });
}
