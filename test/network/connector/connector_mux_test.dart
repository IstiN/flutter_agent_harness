// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter_agent_harness/src/network/connector/connector_mux.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:test/test.dart';

void main() {
  NetworkEnvelope mail(
    String msgId, {
    String network = 'net-a',
    String channel = 'chan-1',
    String? to = 'goal_builder@macbook',
  }) => NetworkEnvelope(
    kind: NetworkEnvelopeKind.mail,
    msgId: msgId,
    network: network,
    channel: channel,
    from: 'user:u1',
    to: to,
    ts: '2026-11-12T10:00:00.000Z',
    ciphertext: 'c-$msgId',
  );

  test(
    'routes mail by (network, channel, to) to the registered sink',
    () async {
      final mux = ConnectorMux();
      final delivered = <String>[];
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1', to: 'g@mac'),
        (envelope) async => delivered.add(envelope.msgId),
      );
      expect(mux.demux(mail('m-1', to: 'g@mac')), DemuxOutcome.delivered);
      await mux.settle();
      expect(delivered, ['m-1']);
      mux.dispose();
    },
  );

  test(
    'isolation: mail for another network/channel/to stays unrouted (AC2)',
    () async {
      final mux = ConnectorMux();
      final netADelivered = <String>[];
      final netBDelivered = <String>[];
      Object? unrouted;
      mux
        ..registerSink(
          const MailRoute(
            network: 'net-a',
            channel: 'chan-1',
            to: 'goal_builder@macbook',
          ),
          (envelope) async => netADelivered.add(envelope.msgId),
        )
        ..registerSink(
          const MailRoute(
            network: 'net-b',
            channel: 'chan-1',
            to: 'goal_builder@macbook',
          ),
          (envelope) async => netBDelivered.add(envelope.msgId),
        )
        ..onUnrouted = (envelope) => unrouted = envelope.msgId;
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.demux(mail('m-2', network: 'net-b')), DemuxOutcome.delivered);
      expect(mux.demux(mail('m-3', network: 'net-c')), DemuxOutcome.unrouted);
      await mux.settle();
      expect(netADelivered, ['m-1']);
      expect(netBDelivered, ['m-2']);
      expect(unrouted, 'm-3');
      mux.dispose();
    },
  );

  test('dedup collapses redelivered msgIds within the window', () async {
    final mux = ConnectorMux(dedupWindow: 2);
    final delivered = <String>[];
    mux.registerSink(
      const MailRoute(network: 'net-a', channel: 'chan-1'),
      (envelope) async => delivered.add(envelope.msgId),
    );
    expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
    expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
    expect(mux.hasSeen('m-1'), isTrue);
    // Window of 2: m-2, m-3 push m-1 out; m-1 again is treated as fresh.
    expect(mux.demux(mail('m-2')), DemuxOutcome.delivered);
    expect(mux.demux(mail('m-3')), DemuxOutcome.delivered);
    expect(mux.hasSeen('m-1'), isFalse, reason: 'windowed out');
    expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
    await mux.settle();
    expect(delivered, ['m-1', 'm-2', 'm-3', 'm-1']);
    mux.dispose();
  });

  test(
    'release forgets an id so a redelivery is fresh again (gh-2570)',
    () async {
      final mux = ConnectorMux(dedupWindow: 2);
      final delivered = <String>[];
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async => delivered.add(envelope.msgId),
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
      mux.release('m-1');
      expect(mux.hasSeen('m-1'), isFalse);
      expect(mux.firstSeenAt('m-1'), isNull);
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      // Releasing twice is harmless; the window still dedups after a
      // successful reprocess, and eviction of the re-remembered id works.
      mux.release('m-1');
      mux.demux(mail('m-1'));
      expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
      mux.demux(mail('m-2'));
      mux.demux(mail('m-3'));
      expect(
        mux.hasSeen('m-1'),
        isFalse,
        reason: 'windowed out once, no ghosts',
      );
      await mux.settle();
      expect(delivered, ['m-1', 'm-1', 'm-1', 'm-2', 'm-3']);
      mux.dispose();
    },
  );

  test('firstSeenAt stamps the FIRST acceptance (the dedup_drop trace '
      'seam) and leaves the window together with its id', () async {
    var now = DateTime.utc(2026, 11, 24, 12);
    final mux = ConnectorMux(dedupWindow: 2, now: () => now);
    mux.registerSink(
      const MailRoute(network: 'net-a', channel: 'chan-1'),
      (_) async {},
    );
    expect(mux.firstSeenAt('m-1'), isNull);
    expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
    expect(mux.firstSeenAt('m-1'), DateTime.utc(2026, 11, 24, 12));

    now = now.add(const Duration(seconds: 3));
    expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
    expect(
      mux.firstSeenAt('m-1'),
      DateTime.utc(2026, 11, 24, 12),
      reason: 'the first sighting, not the redelivery',
    );

    // Window of 2: m-2, m-3 evict m-1 — its stamp goes with it; a fresh
    // sighting after eviction re-learns at the new time.
    mux.demux(mail('m-2'));
    mux.demux(mail('m-3'));
    expect(mux.firstSeenAt('m-1'), isNull, reason: 'evicted with the id');
    mux.demux(mail('m-1'));
    expect(mux.firstSeenAt('m-1'), now);
    await mux.settle();
    mux.dispose();
    expect(mux.firstSeenAt('m-1'), isNull, reason: 'dispose clears the stamps');
  });

  test('dedup window survives a simulated reconnect (AC2)', () async {
    final mux = ConnectorMux();
    final delivered = <String>[];
    mux.registerSink(
      const MailRoute(network: 'net-a', channel: 'chan-1'),
      (envelope) async => delivered.add(envelope.msgId),
    );
    mux.demux(mail('m-1'));
    // Reconnect = attach/detach cycles on outbound; mux keeps its state.
    mux.detachOutbound();
    mux.attachOutbound((envelope) async {});
    expect(
      mux.demux(mail('m-1')),
      DemuxOutcome.duplicate,
      reason: 'at-least-once redelivery after resume collapses',
    );
    await mux.settle();
    expect(delivered, ['m-1']);
    mux.dispose();
  });

  test(
    'per-sender FIFO: handlers chain in demux order across reconnect',
    () async {
      final mux = ConnectorMux();
      final order = <String>[];
      mux.registerSink(const MailRoute(network: 'net-a', channel: 'chan-1'), (
        envelope,
      ) async {
        await Future<void>.delayed(
          Duration(milliseconds: envelope.msgId == 'm-1' ? 20 : 1),
        );
        order.add(envelope.msgId);
      });
      // First handler is slow; demuxing 2 and 3 immediately must NOT reorder.
      mux.demux(mail('m-1'));
      mux.demux(mail('m-2'));
      mux.demux(mail('m-3'));
      await mux.settle();
      expect(order, ['m-1', 'm-2', 'm-3']);
      mux.dispose();
    },
  );

  test('invalid mail is reported and never consumes a dedup id', () async {
    final mux = ConnectorMux();
    final invalid = <String>[];
    mux.onInvalid = (envelope, problems) => invalid.add(envelope.msgId);
    final bad = NetworkEnvelope(
      kind: NetworkEnvelopeKind.mail,
      msgId: 'bad-1',
      ts: '2026-11-12T10:00:00.000Z',
      ciphertext: 'c',
    );
    expect(mux.demux(bad), DemuxOutcome.invalid);
    expect(
      mux.demux(bad),
      DemuxOutcome.invalid,
      reason: 'no dedup id consumed',
    );
    expect(mux.hasSeen('bad-1'), isFalse);
    expect(invalid, ['bad-1', 'bad-1']);
    // Non-mail frames are out of the mux's demux contract.
    expect(
      mux.demux(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.ping,
          msgId: 'p-1',
          ts: '2026-11-12T10:00:00.000Z',
        ),
      ),
      DemuxOutcome.invalid,
    );
    mux.dispose();
  });

  test(
    'channel catch-all receives mail when no exact sink claims it',
    () async {
      final mux = ConnectorMux();
      final catchAll = <String>[];
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async => catchAll.add(envelope.msgId),
      );
      expect(mux.demux(mail('m-1', to: 'g@mac')), DemuxOutcome.delivered);
      expect(mux.demux(mail('m-2', to: 'other@mac')), DemuxOutcome.delivered);
      await mux.settle();
      expect(catchAll, ['m-1', 'm-2']);
      mux.dispose();
    },
  );

  test(
    'dm: prefix route receives every virtual DM channel, not groups',
    () async {
      final mux = ConnectorMux();
      final delivered = <String>[];
      mux.registerSink(
        const MailRoute(
          network: 'net-a',
          channel: dmChannelPrefix,
          to: 'goal_builder@macbook',
        ),
        (envelope) async => delivered.add(envelope.msgId),
      );

      expect(
        mux.demux(mail('dm-1', channel: 'dm:user:u1:goal_builder@macbook')),
        DemuxOutcome.delivered,
      );
      expect(
        mux.demux(mail('dm-2', channel: 'dm:user:u2:goal_builder@macbook')),
        DemuxOutcome.delivered,
      );
      expect(mux.demux(mail('group-1')), DemuxOutcome.unrouted);
      await mux.settle();
      expect(delivered, ['dm-1', 'dm-2']);
      mux.dispose();
    },
  );

  test('multiple sinks per route fan out in registration order', () async {
    final mux = ConnectorMux();
    final order = <String>[];
    mux.registerSink(
      const MailRoute(network: 'net-a', channel: 'chan-1'),
      (envelope) async => order.add('a:${envelope.msgId}'),
    );
    final second = mux.registerSink(
      const MailRoute(network: 'net-a', channel: 'chan-1'),
      (envelope) async => order.add('b:${envelope.msgId}'),
    );
    mux.demux(mail('m-1'));
    await mux.settle();
    expect(order, ['a:m-1', 'b:m-1']);
    second.close();
    mux.demux(mail('m-2'));
    await mux.settle();
    expect(order, ['a:m-1', 'b:m-1', 'a:m-2']);
    mux.dispose();
  });

  group('outbound send queue', () {
    test('flushes in insertion order through the attached sender', () async {
      final mux = ConnectorMux();
      final sent = <String>[];
      mux.attachOutbound((envelope) async {
        await Future<void>.delayed(
          Duration(milliseconds: envelope.msgId == 'm-1' ? 10 : 1),
        );
        sent.add(envelope.msgId);
      });
      mux.send(mail('m-1'));
      mux.send(mail('m-2'));
      mux.send(mail('m-3'));
      await mux.settle();
      expect(sent, ['m-1', 'm-2', 'm-3']);
      expect(mux.pendingOutbound, 0);
      mux.dispose();
    });

    test('frames queue while detached and flush on attach', () async {
      final mux = ConnectorMux();
      final sent = <String>[];
      mux.send(mail('m-1'));
      mux.send(mail('m-2'));
      expect(mux.pendingOutbound, 2);
      expect(mux.isOutboundAttached, isFalse);
      mux.attachOutbound((envelope) async => sent.add(envelope.msgId));
      await mux.settle();
      expect(sent, ['m-1', 'm-2']);
      mux.dispose();
    });

    test(
      'sender failure keeps the head queued and detaches (order intact)',
      () async {
        final mux = ConnectorMux();
        final sent = <String>[];
        final failures = <String>[];
        mux.onOutboundError = (envelope, error) => failures.add(envelope.msgId);
        var attempts = 0;
        Future<void> sendFrame(NetworkEnvelope envelope) async {
          attempts++;
          if (envelope.msgId == 'm-1' && attempts == 1) {
            throw StateError('link dropped');
          }
          sent.add(envelope.msgId);
        }

        mux.attachOutbound(sendFrame);
        mux.send(mail('m-1'));
        mux.send(mail('m-2'));
        await mux.settle();
        expect(mux.isOutboundAttached, isFalse);
        expect(failures, ['m-1']);
        expect(mux.pendingOutbound, 2, reason: 'm-1 stays at the head');
        // Reconnect: attach again — m-1 retries before m-2.
        mux.attachOutbound(sendFrame);
        await mux.settle();
        expect(sent, ['m-1', 'm-2']);
        mux.dispose();
      },
    );

    test(
      'takePending drains in order (spill into the offline outbox)',
      () async {
        final mux = ConnectorMux();
        mux.send(mail('m-1'));
        mux.send(mail('m-2'));
        final pending = mux.takePending();
        expect(pending.map((envelope) => envelope.msgId), ['m-1', 'm-2']);
        expect(mux.pendingOutbound, 0);
        mux.dispose();
      },
    );

    test('dispose detaches and clears routing state', () {
      final mux = ConnectorMux()
        ..registerSink(
          const MailRoute(network: 'net-a', channel: 'chan-1'),
          (envelope) async {},
        )
        ..send(mail('m-1'));
      mux.dispose();
      expect(mux.isOutboundAttached, isFalse);
      expect(mux.pendingOutbound, 0);
      expect(mux.demux(mail('m-9')), DemuxOutcome.unrouted);
    });
  });

  group('terminal completion state (gh-2570)', () {
    test('unknown id fails safe as non-ackable', () {
      final mux = ConnectorMux();
      expect(mux.isAckable('never-seen'), isFalse);
      // Marking an unknown id is a no-op: it must not resurrect the id
      // into the dedup window.
      mux.markAckable('never-seen');
      expect(mux.hasSeen('never-seen'), isFalse);
      expect(mux.isAckable('never-seen'), isFalse);
      mux.dispose();
    });

    test('fresh mail is in flight: a duplicate is non-ackable until the '
        'terminal path marks it', () async {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.isAckable('m-1'), isFalse, reason: 'sink not finished');
      // The sink chain may not even have STARTED yet — the state is
      // already tracked, so a duplicate racing ahead of the handler sees
      // non-ackable and never acks early.
      expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
      expect(mux.isAckable('m-1'), isFalse);
      await mux.settle();
      expect(
        mux.isAckable('m-1'),
        isFalse,
        reason:
            'settling does not '
            'mark; only the ack-worthy terminal path does',
      );
      mux.dispose();
    });

    test('markAckable publishes the terminal state; idempotent re-mark', () {
      final mux = ConnectorMux()..markAckable('m-1');
      // markAckable without a demuxed id stays a no-op (no resurrection).
      expect(mux.hasSeen('m-1'), isFalse);
      final sinks = <String>[];
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async => sinks.add(envelope.msgId),
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue, reason: 'idempotent');
      mux.dispose();
    });

    test('release clears the completion state with the id', () async {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue);
      mux.release('m-1');
      expect(
        mux.isAckable('m-1'),
        isFalse,
        reason:
            'a released id re-'
            'processes from scratch; its old terminal state must not ack a '
            'retry before that retry is terminal itself',
      );
      // The re-remembered id starts in flight again.
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.isAckable('m-1'), isFalse);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue);
      mux.dispose();
    });

    test('window eviction forgets the terminal state with the id (E5)', () {
      final mux = ConnectorMux(dedupWindow: 2);
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue);
      mux.demux(mail('m-2'));
      mux.demux(mail('m-3'));
      expect(mux.hasSeen('m-1'), isFalse, reason: 'windowed out');
      expect(
        mux.isAckable('m-1'),
        isFalse,
        reason:
            'eviction forgets the '
            'terminal state too — the retry is a fresh in-flight id, never a '
            'fabricated ack',
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.isAckable('m-1'), isFalse);
      mux.dispose();
    });

    test('duplicate burst at dedup capacity: bounded state, no sink '
        'amplification (E8)', () async {
      final mux = ConnectorMux(dedupWindow: 8);
      var writes = 0;
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async => writes++,
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.markAckable('m-1');
      for (var i = 0; i < 100; i++) {
        expect(mux.demux(mail('m-1')), DemuxOutcome.duplicate);
        mux.markAckable('m-1');
      }
      await mux.settle();
      expect(
        writes,
        1,
        reason:
            'a burst of duplicates must never fan the '
            'frame out again',
      );
      // Bounded: only the window's newest ids stay remembered.
      for (var i = 2; i <= 9; i++) {
        expect(mux.demux(mail('m-$i')), DemuxOutcome.delivered);
      }
      expect(
        mux.hasSeen('m-1'),
        isFalse,
        reason:
            'the window pushed the '
            'burst id out like any other id',
      );
      expect(mux.isAckable('m-1'), isFalse);
      mux.dispose();
    });

    test('dispose clears the completion state', () {
      final mux = ConnectorMux()
        ..registerSink(
          const MailRoute(network: 'net-a', channel: 'chan-1'),
          (envelope) async {},
        );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.markAckable('m-1');
      expect(mux.isAckable('m-1'), isTrue);
      mux.dispose();
      expect(mux.isAckable('m-1'), isFalse);
      expect(mux.hasSeen('m-1'), isFalse);
    });
  });

  group('same-id content conflict (gh-2570 E6)', () {
    test('identical redelivery is not a conflict', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(mux.conflictsWithRemembered(mail('m-1')), isFalse);
      mux.dispose();
    });

    test('same id with changed ciphertext is a conflict', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(
        mux.conflictsWithRemembered(
          NetworkEnvelope(
            kind: NetworkEnvelopeKind.mail,
            msgId: 'm-1',
            network: 'net-a',
            channel: 'chan-1',
            from: 'user:u1',
            to: 'goal_builder@macbook',
            ts: '2026-11-12T10:00:00.000Z',
            ciphertext: 'ATTACKER-PAYLOAD',
          ),
        ),
        isTrue,
      );
      mux.dispose();
    });

    test('same id with a changed route is a conflict', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(
        mux.conflictsWithRemembered(mail('m-1', channel: 'chan-2')),
        isTrue,
      );
      expect(
        mux.conflictsWithRemembered(mail('m-1', network: 'net-b')),
        isTrue,
      );
      expect(mux.conflictsWithRemembered(mail('m-1', to: 'other@mac')), isTrue);
      mux.dispose();
    });

    test('rewritten sender / re-stamped ts alone are NOT a conflict (the '
        'relay rewrites senders at persist time — incident 8ff48b96)', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      expect(
        mux.conflictsWithRemembered(
          NetworkEnvelope(
            kind: NetworkEnvelopeKind.mail,
            msgId: 'm-1',
            network: 'net-a',
            channel: 'chan-1',
            from: 'user:rewritten',
            to: 'goal_builder@macbook',
            ts: '2026-11-12T10:00:05.000Z',
            ciphertext: 'c-m-1',
          ),
        ),
        isFalse,
        reason:
            'only route/ciphertext identity counts; from/ts differ on '
            'legitimate redeliveries',
      );
      mux.dispose();
    });

    test('conflict is per-candidate: the original state stays intact so '
        'benign duplicates still repair the ack', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.markAckable('m-1');
      expect(
        mux.conflictsWithRemembered(mail('m-1', channel: 'chan-2')),
        isTrue,
        reason: 'the conflicting frame itself',
      );
      expect(
        mux.isAckable('m-1'),
        isTrue,
        reason:
            'one attacker frame '
            'must not strip the original terminal state',
      );
      expect(mux.conflictsWithRemembered(mail('m-1')), isFalse);
      expect(
        mux.demux(mail('m-1', channel: 'chan-2')),
        DemuxOutcome.duplicate,
        reason: 'a conflicting frame is still collapsed, never executed',
      );
      mux.dispose();
    });

    test('release clears the fingerprint; unknown id reports no conflict', () {
      final mux = ConnectorMux();
      mux.registerSink(
        const MailRoute(network: 'net-a', channel: 'chan-1'),
        (envelope) async {},
      );
      expect(mux.conflictsWithRemembered(mail('m-9')), isFalse);
      expect(mux.demux(mail('m-1')), DemuxOutcome.delivered);
      mux.release('m-1');
      expect(
        mux.conflictsWithRemembered(mail('m-1')),
        isFalse,
        reason: 'forgotten with the id',
      );
      mux.dispose();
    });
  });
}
