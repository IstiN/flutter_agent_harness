// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FaChatDeltaPublisher', () {
    test('100 hinted streaming updates read one row and emit one update', () {
      final publisher = FaChatDeltaPublisher();
      addTearDown(publisher.close);
      final rows = [
        for (var i = 0; i < 100; i++)
          FaChatMessage(role: 'assistant', content: 'row $i'),
      ];
      publisher.initialize(rows);
      final events = <FaChatDelta>[];
      final subscription = publisher.deltas.listen(events.add);
      addTearDown(subscription.cancel);

      for (var n = 1; n <= 100; n++) {
        rows.last.content = 'live $n';
        publisher.publish(rows, tailUpdate: true);
        expect(
          publisher.debugLastPublishRowReads,
          1,
          reason: 'a token delta must not scan the transcript',
        );
        expect(
          publisher.debugLastPublishRowCopies,
          0,
          reason: 'the tail snapshot updates in place, never a list copy',
        );
      }

      expect(events, hasLength(100));
      for (var n = 1; n <= 100; n++) {
        final event = events[n - 1];
        expect(event, isA<FaChatDeltaUpdate>());
        expect(event.revision, n);
        final message = (event as FaChatDeltaUpdate).message;
        expect(message.content, 'live $n');
        expect(message.id, isNotNull);
        expect(message.id, rows.last.id);
      }
      expect(publisher.revision, 100);
    });

    test('append, non-tail update and remove keep bounded delta shapes', () {
      final publisher = FaChatDeltaPublisher();
      addTearDown(publisher.close);
      final first = FaChatMessage(role: 'user', content: 'one');
      final second = FaChatMessage(role: 'assistant', content: 'two');
      final rows = <FaChatMessage>[first];
      publisher.initialize(rows);
      final events = <FaChatDelta>[];
      final subscription = publisher.deltas.listen(events.add);
      addTearDown(subscription.cancel);

      rows.add(second);
      publisher.publish(rows);
      expect(events.single, isA<FaChatDeltaAppend>());
      expect((events.single as FaChatDeltaAppend).message.id, second.id);

      events.clear();
      first.content = 'one edited';
      publisher.publish(rows);
      expect(events.single, isA<FaChatDeltaUpdate>());
      expect((events.single as FaChatDeltaUpdate).message.id, first.id);

      events.clear();
      rows.removeAt(0);
      publisher.publish(rows);
      expect(events.single, isA<FaChatDeltaRemove>());
      expect((events.single as FaChatDeltaRemove).id, first.id);
      expect(publisher.revision, 3);
    });

    test('multiple changes become one batch and generation swaps reset', () {
      final publisher = FaChatDeltaPublisher();
      addTearDown(publisher.close);
      final rows = [
        FaChatMessage(role: 'user', content: 'one'),
        FaChatMessage(role: 'assistant', content: 'two'),
      ];
      publisher.initialize(rows);
      final events = <FaChatDelta>[];
      final subscription = publisher.deltas.listen(events.add);
      addTearDown(subscription.cancel);

      rows[0].content = 'edited';
      rows[1].content = 'also edited';
      publisher.publish(rows);
      expect(events.single, isA<FaChatDeltaBatch>());
      expect(events.single.revision, 1);

      events.clear();
      final nextSession = [FaChatMessage(role: 'user', content: 'next')];
      publisher.publish(nextSession, reset: true);
      expect(events.single, isA<FaChatDeltaReset>());
      final reset = events.single as FaChatDeltaReset;
      expect(reset.messages, hasLength(1));
      expect(reset.messages.single.content, 'next');
      expect(reset.messages.single.id, isNotNull);
      expect(events.single.revision, 2);
    });

    test(
      'state-only publishes emit nothing and two listeners both receive',
      () {
        final publisher = FaChatDeltaPublisher();
        addTearDown(publisher.close);
        final rows = [FaChatMessage(role: 'user', content: 'same')];
        publisher.initialize(rows);
        final one = <FaChatDelta>[];
        final two = <FaChatDelta>[];
        final subOne = publisher.deltas.listen(one.add);
        final subTwo = publisher.deltas.listen(two.add);
        addTearDown(subOne.cancel);
        addTearDown(subTwo.cancel);

        final firstId = rows.first.id;
        publisher.publish(rows);
        expect(one, isEmpty);
        expect(two, isEmpty);
        expect(publisher.revision, 0);

        rows.add(FaChatMessage(role: 'assistant', content: 'new'));
        publisher.publish(rows);
        expect(one.single, isA<FaChatDeltaAppend>());
        expect(two.single, isA<FaChatDeltaAppend>());
        expect(rows.first.id, firstId);
      },
    );
  });
}
