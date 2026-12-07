// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2668 T2 — the typed delta envelope ([FaChatDelta]) and the optional
/// host capability ([FaChatDeltaSource]): monotonically increasing
/// revisions, one change shape per event, broadcast delivery so a second
/// chat surface never steals another surface's events.
library;

import 'dart:async';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// Minimal delta-source stand-in: a broadcast stream of deltas plus the
/// current snapshot revision, exactly what [FaChatDeltaSource] promises.
class FakeDeltaSource implements FaChatDeltaSource {
  FakeDeltaSource({int revision = 0}) : _revision = revision;

  int _revision;
  @override
  int get revision => _revision;

  final _controller = StreamController<FaChatDelta>.broadcast();
  @override
  Stream<FaChatDelta> get deltas => _controller.stream;

  void bump() => _revision++;

  void emit(FaChatDelta delta) => _controller.add(delta);

  Future<void> close() => _controller.close();
}

void main() {
  group('FaChatDelta envelope', () {
    test('append/update carry the target message and revision', () {
      final message = FaChatMessage(
        id: 'a-1',
        role: 'assistant',
        content: 'partial',
      );
      final append = FaChatDelta.append(message, revision: 4);
      final update = FaChatDelta.update(message, revision: 5);
      expect(append.revision, 4);
      expect(append.message, same(message));
      expect(update.revision, 5);
      expect(update.message, same(message));
    });

    test('remove carries only the stable id', () {
      final remove = FaChatDelta.remove('t-9', revision: 6);
      expect(remove.revision, 6);
      expect(remove.id, 't-9');
    });

    test('batch/reset carry the replacement rows', () {
      final rows = [
        FaChatMessage(id: 'u-1', role: 'user', content: 'a'),
        FaChatMessage(id: 'a-1', role: 'assistant', content: 'b'),
      ];
      final batch = FaChatDelta.batch(rows, revision: 7);
      final reset = FaChatDelta.reset(rows, revision: 1);
      expect(batch.messages, same(rows));
      expect(reset.messages, same(rows));
    });

    test('revisions are plain data — no monotonicity enforcement inside '
        'the envelope (the synchronizer owns sequencing)', () {
      // Hosts may emit out-of-order events into their stream; the
      // protocol records revisions verbatim.
      expect(FaChatDelta.remove('x', revision: 10).revision, 10);
      expect(FaChatDelta.remove('x', revision: 3).revision, 3);
    });
  });

  group('FaChatDeltaSource broadcast delivery', () {
    test('two independent listeners both receive every delta', () async {
      final source = FakeDeltaSource();
      final a = <FaChatDelta>[];
      final b = <FaChatDelta>[];
      source.deltas.listen(a.add);
      source.deltas.listen(b.add);
      await Future<void>.delayed(Duration.zero);
      source.bump();
      source.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'u-1', role: 'user', content: 'hi'),
          revision: source.revision,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(a, hasLength(1));
      expect(b, hasLength(1));
      expect((a.single as FaChatDeltaAppend).message.id, 'u-1');
      expect(b.single.revision, a.single.revision);
      await source.close();
    });

    test('a cancelled listener does not affect the other one', () async {
      final source = FakeDeltaSource();
      final a = <FaChatDelta>[];
      final b = <FaChatDelta>[];
      final subA = source.deltas.listen(a.add);
      source.deltas.listen(b.add);
      await Future<void>.delayed(Duration.zero);
      await subA.cancel();
      source.bump();
      source.emit(FaChatDelta.remove('u-1', revision: source.revision));
      await Future<void>.delayed(Duration.zero);
      expect(a, isEmpty);
      expect(b, hasLength(1));
      await source.close();
    });

    test(
      'late subscription still receives events (broadcast semantics)',
      () async {
        final source = FakeDeltaSource();
        final received = <FaChatDelta>[];
        // Nothing is consumed before the first listener attaches.
        source.deltas.listen(received.add);
        await Future<void>.delayed(Duration.zero);
        source.bump();
        source.emit(FaChatDelta.reset(const [], revision: source.revision));
        await Future<void>.delayed(Duration.zero);
        expect(received, hasLength(1));
        expect(received.single, isA<FaChatDeltaReset>());
        await source.close();
      },
    );
  });
}
