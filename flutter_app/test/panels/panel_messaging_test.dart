// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:fa/panels/panel_messaging.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final delivered = <Map<String, Object?>>[];
  late PanelMessageHub hub;

  PanelMessageTarget target(
    String appId, {
    List<String> acceptsFrom = const ['sender'],
    bool panelsPermitted = true,
    Future<void> Function(Map<String, Object?>)? onDeliver,
  }) => PanelMessageTarget(
    appId: appId,
    acceptsFrom: acceptsFrom,
    panelsPermitted: panelsPermitted,
    deliver: (envelope) async {
      delivered.add(envelope);
      await onDeliver?.call(envelope);
    },
  );

  setUp(() {
    delivered.clear();
    hub = PanelMessageHub();
  });

  group('PanelMessageHub routing (UT-MSG-1 / IT-MSG-1)', () {
    test('a valid post delivers the host-stamped envelope', () async {
      hub.register(target('detail'));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: {'id': 7},
      );
      expect(outcome.accepted, isTrue);
      expect(delivered, hasLength(1));
      expect(delivered.single['from'], 'sender');
      expect(delivered.single['type'], 'selection');
      expect(delivered.single['payload'], {'id': 7});
    });

    test('an unknown/closed target rejects typed target-not-open', () async {
      final outcome = await hub.send(
        from: 'sender',
        to: 'ghost',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.accepted, isFalse);
      expect(outcome.rejection, PanelSendRejection.targetNotOpen);
      expect(delivered, isEmpty);
    });

    test('a target unregistered on close rejects target-not-open', () async {
      hub.register(target('detail'));
      hub.unregister('detail');
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.rejection, PanelSendRejection.targetNotOpen);
    });

    test('posting to self is a typed no-op, not a loop (E8)', () async {
      hub.register(target('same', acceptsFrom: ['same']));
      final outcome = await hub.send(
        from: 'same',
        to: 'same',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.accepted, isFalse);
      expect(outcome.rejection, PanelSendRejection.selfNoOp);
      expect(delivered, isEmpty);
    });

    test('an empty type is an invalid argument', () async {
      hub.register(target('detail'));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: '',
        payload: 1,
      );
      expect(outcome.rejection, PanelSendRejection.invalidArgument);
    });
  });

  group('PanelMessageHub fence (AC11 / I7)', () {
    test('an undeclared sender is dropped with a host log', () async {
      final logs = <String>[];
      hub = PanelMessageHub(onLog: logs.add);
      hub.register(target('detail', acceptsFrom: const ['friend']));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.accepted, isFalse);
      expect(outcome.rejection, PanelSendRejection.notAccepted);
      expect(delivered, isEmpty);
      expect(logs, hasLength(1));
      expect(logs.single, contains('sender'));
      expect(logs.single, contains('detail'));
    });

    test('an empty acceptsFrom accepts nobody (deny by default)', () async {
      final logs = <String>[];
      hub = PanelMessageHub(onLog: logs.add);
      hub.register(target('detail', acceptsFrom: const []));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.rejection, PanelSendRejection.notAccepted);
      expect(delivered, isEmpty);
    });

    test('a target without the panels permission accepts nothing', () async {
      final logs = <String>[];
      hub = PanelMessageHub(onLog: logs.add);
      hub.register(target('detail', panelsPermitted: false));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 1,
      );
      expect(outcome.rejection, PanelSendRejection.notAccepted);
      expect(delivered, isEmpty);
      expect(logs.single, contains('panels'));
    });

    test('a 100 KiB payload rejects typed payload-too-large', () async {
      hub.register(target('detail'));
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 'x' * (100 * 1024),
      );
      expect(outcome.accepted, isFalse);
      expect(outcome.rejection, PanelSendRejection.payloadTooLarge);
      expect(delivered, isEmpty);
    });

    test('a payload at the 64 KiB boundary is accepted', () async {
      hub.register(target('detail'));
      // The budget counts the payload's JSON wire size (the quoted string
      // encoding): 65534 chars encode to exactly 65536 bytes.
      final outcome = await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: 'x' * (64 * 1024 - 2),
      );
      expect(outcome.accepted, isTrue);
      expect(delivered.single['payload'], 'x' * (64 * 1024 - 2));
    });

    test(
      'a non-JSON-serializable payload rejects (I6: data, never code)',
      () async {
        hub.register(target('detail'));
        final outcome = await hub.send(
          from: 'sender',
          to: 'detail',
          type: 'selection',
          payload: Object(),
        );
        expect(outcome.rejection, PanelSendRejection.invalidArgument);
        expect(delivered, isEmpty);
      },
    );
  });

  group('PanelMessageHub backpressure (E9)', () {
    test('unregister-with-backlog keeps the per-pair counters honest — '
        'the next flood on the pair caps again at 32', () async {
      hub = PanelMessageHub();
      var hold = Completer<void>();
      final deliveries = <Map<String, Object?>>[];
      void registerHeld() {
        hub.register(
          PanelMessageTarget(
            appId: 'detail',
            acceptsFrom: const ['sender'],
            deliver: (envelope) async {
              deliveries.add(envelope);
              if (envelope['type'] == 'hold') await hold.future;
            },
          ),
        );
      }

      registerHeld();
      // Park one delivery in flight and queue 3 more: the pair's counter
      // sits at 3 while the target holds.
      final parked = hub.send(
        from: 'sender',
        to: 'detail',
        type: 'hold',
        payload: 0,
      );
      final queued = <Future<PanelSendOutcome>>[
        for (var i = 1; i <= 3; i++)
          hub.send(from: 'sender', to: 'detail', type: 'm', payload: i),
      ];
      // Close the panel WITH the backlog: the pending queue drops
      // (at-most-once for a live target) and the pair's counter must
      // unwind to 0 — not stick at −3.
      hub.unregister('detail');
      hold.complete();
      await parked;
      await Future.wait(queued);
      // Re-open the panel and flood the same pair: park one delivery in
      // flight (so posts actually queue), then the backpressure drop
      // must trip EXACTLY at the cap again (32 survivors), which a −3
      // counter would delay by one message of extra grace.
      hold = Completer<void>();
      deliveries.clear();
      registerHeld();
      final parkedHold = hub.send(
        from: 'sender',
        to: 'detail',
        type: 'hold',
        payload: 0,
      );
      final flood = <Future<PanelSendOutcome>>[
        for (var i = 1; i <= PanelMessageHub.pairQueueCap + 1; i++)
          hub.send(from: 'sender', to: 'detail', type: 'm', payload: i),
      ];
      hold.complete();
      await parkedHold;
      await Future.wait(flood);
      final queuedNow = [
        for (final envelope in deliveries)
          if (envelope['type'] == 'm') envelope['payload'] as int,
      ];
      expect(queuedNow, hasLength(PanelMessageHub.pairQueueCap));
    });

    test('the per-pair queue caps at 32 — the oldest drops, the target '
        'gets the backpressure notice, the sender gets a typed flag', () async {
      final gate = Completer<void>();
      hub = PanelMessageHub();
      // A target that holds the FIRST delivery in flight, so posts queue.
      hub.register(
        PanelMessageTarget(
          appId: 'detail',
          acceptsFrom: const ['sender'],
          deliver: (envelope) async {
            delivered.add(envelope);
            if (envelope['type'] == 'hold') await gate.future;
          },
        ),
      );
      final first = hub.send(
        from: 'sender',
        to: 'detail',
        type: 'hold',
        payload: 0,
      );
      // 33 more posts: 32 fill the per-pair queue to the cap, the 33rd
      // overflows it — the OLDEST queued message drops and the target
      // receives the typed notice.
      final queued = <Future<PanelSendOutcome>>[
        for (var i = 1; i <= PanelMessageHub.pairQueueCap + 1; i++)
          hub.send(from: 'sender', to: 'detail', type: 'm', payload: i),
      ];
      gate.complete();
      final outcomes = await Future.wait(queued);
      await first;
      expect(outcomes, everyElement(isA<PanelSendOutcome>()));
      // The notice rides the queue ahead of the flood tail: hold →
      // __backpressure → the 32 survivors (payloads 2..33; payload 1 —
      // the oldest — dropped).
      final types = [for (final envelope in delivered) envelope['type']];
      expect(types.first, 'hold');
      expect(types[1], PanelMessageHub.backpressureNoticeType);
      expect(delivered[1]['payload'], containsPair('dropped', 1));
      expect(delivered[1]['from'], 'sender');
      expect(types.where((t) => t == 'm'), hasLength(32));
      expect(
        delivered
            .where((e) => e['type'] == 'm')
            .map((e) => e['payload'])
            .toList(),
        [for (var i = 2; i <= PanelMessageHub.pairQueueCap + 1; i++) i],
      );
    });

    test('the queue cap counts per pair, not per target', () async {
      final gate = Completer<void>();
      hub = PanelMessageHub();
      hub.register(
        PanelMessageTarget(
          appId: 'detail',
          acceptsFrom: const ['a', 'b'],
          deliver: (envelope) async {
            delivered.add(envelope);
            if (envelope['type'] == 'hold') await gate.future;
          },
        ),
      );
      final first = hub.send(from: 'a', to: 'detail', type: 'hold', payload: 0);
      final aFlood = <Future<PanelSendOutcome>>[
        for (var i = 0; i < PanelMessageHub.pairQueueCap; i++)
          hub.send(from: 'a', to: 'detail', type: 'a', payload: i),
      ];
      final bFlood = <Future<PanelSendOutcome>>[
        for (var i = 0; i < PanelMessageHub.pairQueueCap; i++)
          hub.send(from: 'b', to: 'detail', type: 'b', payload: i),
      ];
      gate.complete();
      await Future.wait(aFlood);
      await Future.wait(bFlood);
      await first;
      // Both pairs fit their own cap: no cross-pair drop, one flood
      // envelope per pair arrived.
      expect(delivered.where((e) => e['type'] == 'a'), hasLength(32));
      expect(delivered.where((e) => e['type'] == 'b'), hasLength(32));
      expect(
        delivered.where(
          (e) => e['type'] == PanelMessageHub.backpressureNoticeType,
        ),
        isEmpty,
      );
    });
  });

  group('PanelMessaging (the embedded Dart twin)', () {
    test(
      'send routes through the hub and listen receives the envelope',
      () async {
        final hub = PanelMessageHub();
        final messaging = PanelMessaging(hub: hub, appId: 'clock');
        hub.register(
          PanelMessageTarget(
            appId: 'clock',
            acceptsFrom: const ['sender'],
            deliver: messaging.deliver,
          ),
        );
        final received = <Map<String, Object?>>[];
        final subscription = messaging.listen(received.add);
        // Another app posts to the clock: the envelope lands on the twin's
        // listener (host-stamped from, delivered in-order).
        await hub.send(
          from: 'sender',
          to: 'clock',
          type: 'tick',
          payload: {'n': 1},
        );
        expect(received, hasLength(1));
        expect(received.single['from'], 'sender');
        expect(received.single['type'], 'tick');
        expect(received.single['payload'], {'n': 1});
        subscription.cancel();
      },
    );

    test('send from the twin resolves the typed outcome', () async {
      final hub = PanelMessageHub();
      final messaging = PanelMessaging(hub: hub, appId: 'clock');
      final outcome = await messaging.send(to: 'ghost', type: 't', payload: 1);
      expect(outcome.rejection, PanelSendRejection.targetNotOpen);
    });
  });

  group('PanelMessageTarget JSON envelope (I6)', () {
    test('the envelope stays JSON-encodable', () async {
      Map<String, Object?>? envelope;
      final hub = PanelMessageHub();
      hub.register(
        PanelMessageTarget(
          appId: 'detail',
          acceptsFrom: const ['sender'],
          deliver: (value) async => envelope = value,
        ),
      );
      await hub.send(
        from: 'sender',
        to: 'detail',
        type: 'selection',
        payload: {
          'nested': [1, 'two', null, true],
        },
      );
      // Round-trips through jsonEncode losslessly — the whole envelope is
      // plain data.
      final encoded = jsonEncode(envelope);
      expect(jsonDecode(encoded), envelope);
    });
  });
}
