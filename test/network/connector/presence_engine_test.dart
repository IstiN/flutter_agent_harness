// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/presence_engine.dart';
import 'package:test/test.dart';

/// Fake clock + manually-fired timers: presence tests drive every tick
/// deterministically (no real waits).
final class FakeClock implements ConnectorClock {
  DateTime _now = DateTime.utc(2026, 11, 12, 10);

  @override
  DateTime now() => _now;

  void advance(Duration delta) => _now = _now.add(delta);
}

final class FakeTimer implements ConnectorTimer {
  FakeTimer({required this.fire});
  final void Function() fire;
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;
}

final class FakeTimers implements ConnectorTimers {
  final periodicTimers = <FakeTimer>[];
  final delayedTimers = <FakeTimer>[];

  @override
  ConnectorTimer periodic(Duration interval, void Function() onTick) {
    final timer = FakeTimer(fire: onTick);
    periodicTimers.add(timer);
    return timer;
  }

  @override
  ConnectorTimer delayed(Duration duration, void Function() onFire) {
    final timer = FakeTimer(fire: onFire);
    delayedTimers.add(timer);
    return timer;
  }

  void fireHeartbeats([int count = 1]) {
    for (var i = 0; i < count; i++) {
      for (final timer in List.of(periodicTimers)) {
        if (!timer.cancelled) timer.fire();
      }
    }
  }

  void fireDelayed() {
    for (final timer in List.of(delayedTimers)) {
      if (!timer.cancelled) timer.fire();
    }
  }
}

/// Broadcast streams deliver asynchronously — drain the event queue so
/// synchronously-emitted frames land in [frames].
Future<void> pump() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late FakeClock clock;
  late FakeTimers timers;
  late PresenceEngine engine;
  late List<PresenceFrame> frames;
  late StreamSubscription<PresenceFrame> subscription;

  setUp(() {
    clock = FakeClock();
    timers = FakeTimers();
    engine = PresenceEngine(clock: clock, timers: timers);
    frames = <PresenceFrame>[];
    subscription = engine.frames.listen(frames.add);
  });

  tearDown(() async {
    await subscription.cancel();
    engine.dispose();
  });

  test('presence agents carry dmPub from the dmPubFor delegate '
      '(fanet1 addressing must survive presence writes)', () {
    final engine = PresenceEngine(timers: FakeTimers(), clock: FakeClock());
    var delegateCalls = 0;
    engine.dmPubFor = (address) {
      delegateCalls++;
      return address == 'alpha@dev-1' ? 'PUBKEY-ALPHA' : null;
    };
    engine.setAgentStates(const {
      'alpha@dev-1': AgentRunState.live,
      'beta@dev-1': AgentRunState.busy,
    });
    delegateCalls = 0;
    final envelope = engine.snapshot().toEnvelope();
    final agents = (envelope.payload['agents']! as List)
        .cast<Map<String, Object?>>();
    final alpha = agents.singleWhere((a) => a['address'] == 'alpha@dev-1');
    final beta = agents.singleWhere((a) => a['address'] == 'beta@dev-1');
    expect(alpha['dmPub'], 'PUBKEY-ALPHA');
    expect(
      beta.containsKey('dmPub'),
      isFalse,
      reason: 'agents without a key stay additive-clean',
    );
    expect(alpha['state'], 'live');
    expect(beta['state'], 'busy');
    expect(
      delegateCalls,
      2,
      reason: 'one lookup per agent; the guard must not repeat the delegate',
    );

    final decoded = PresenceFrame.fromEnvelope(envelope);
    expect(decoded?.agentDmPubs, {
      'alpha@dev-1': 'PUBKEY-ALPHA',
    }, reason: 'presence receive must preserve the same additive dmPub field');
  });

  test('heartbeat constant sits inside the contract §5 window (15–30 s)', () {
    expect(
      PresenceEngine.presenceHeartbeatInterval.inSeconds,
      inInclusiveRange(15, 30),
    );
  });

  test('offline grace default is the ~45 s contract window', () {
    expect(PresenceEngine.defaultOfflineGrace, const Duration(seconds: 45));
  });

  test(
    'start emits an initial offline snapshot and arms the heartbeat',
    () async {
      engine.start();
      await pump();
      expect(engine.isRunning, isTrue);
      expect(frames, hasLength(1));
      expect(frames.single.machine, MachinePresence.offline);
      expect(timers.periodicTimers, hasLength(1));
      expect(frames.single.ts, '2026-11-12T10:00:00.000Z');
    },
  );

  test('heartbeat ticks emit a snapshot per tick', () async {
    engine.start();
    await pump();
    frames.clear();
    timers.fireHeartbeats(3);
    await pump();
    expect(frames, hasLength(3));
  });

  test(
    'markConnected flips online immediately; heartbeat keeps flowing',
    () async {
      engine
        ..start()
        ..markConnected();
      await pump();
      expect(frames.last.machine, MachinePresence.online);
      expect(engine.machineState, MachinePresence.online);
      frames.clear();
      timers.fireHeartbeats(1);
      await pump();
      expect(frames.single.machine, MachinePresence.online);
    },
  );

  test(
    'socket lost: degraded immediately, offline after the grace window',
    () async {
      engine
        ..start()
        ..markConnected()
        ..markSocketLost();
      await pump();
      expect(frames.last.machine, MachinePresence.degraded);
      expect(timers.delayedTimers, hasLength(1));
      frames.clear();
      timers.fireDelayed();
      await pump();
      expect(frames, hasLength(1), reason: '§5: flip emits immediately');
      expect(frames.single.machine, MachinePresence.offline);
      expect(engine.machineState, MachinePresence.offline);
    },
  );

  test('reconnect inside the grace window cancels the offline flip', () async {
    engine
      ..start()
      ..markConnected()
      ..markSocketLost()
      ..markConnected();
    await pump();
    frames.clear();
    timers.fireDelayed();
    await pump();
    expect(frames, isEmpty, reason: 'grace timer was cancelled');
    expect(engine.machineState, MachinePresence.online);
  });

  test('agent states flip immediately and ride the machine frame', () async {
    engine
      ..start()
      ..setAgentState('goal_builder@macbook', AgentRunState.busy);
    await pump();
    expect(frames.last.agents['goal_builder@macbook'], AgentRunState.busy);
    engine.setAgentState('goal_builder@macbook', AgentRunState.busy);
    expect(frames, hasLength(2), reason: 'no flip, no frame');
    engine.setAgentStates({
      'goal_builder@macbook': AgentRunState.live,
      'scout@macbook': AgentRunState.busy,
    });
    await pump();
    expect(frames.last.agents['goal_builder@macbook'], AgentRunState.live);
    expect(frames.last.agents['scout@macbook'], AgentRunState.busy);
  });

  test('session presence derives from exposure + lease delegates', () async {
    final leased = PresenceEngine(
      clock: clock,
      timers: timers,
      exposedSessions: () => {'sess-live', 'sess-asleep'},
      liveLeases: () => {'sess-live'},
    );
    final seen = <PresenceFrame>[];
    final sub = leased.frames.listen(seen.add);
    leased
      ..start()
      ..markConnected();
    await pump();
    expect(seen.last.sessions['sess-live'], ConnectorSessionPresence.live);
    expect(
      seen.last.sessions['sess-asleep'],
      ConnectorSessionPresence.wakeOnDm,
    );
    // Device offline → every session offline, lease or not.
    leased.markSocketLost();
    timers.fireDelayed();
    await pump();
    expect(seen.last.sessions['sess-live'], ConnectorSessionPresence.offline);
    expect(seen.last.sessions['sess-asleep'], ConnectorSessionPresence.offline);
    sub.cancel();
    leased.dispose();
  });

  test('clean stop deregisters immediately and stops all timers', () async {
    engine
      ..start()
      ..markConnected()
      ..stop();
    await pump();
    expect(frames.last.machine, MachinePresence.offline);
    expect(engine.isRunning, isFalse);
    expect(timers.periodicTimers.every((timer) => timer.cancelled), isTrue);
    frames.clear();
    timers.fireHeartbeats(1);
    timers.fireDelayed();
    await pump();
    expect(frames, isEmpty);
    engine.stop();
    await pump();
    expect(frames, isEmpty, reason: 'stop is idempotent');
  });

  test(
    'frame round trips with presence collections at the wire top level',
    () async {
      final engine2 = PresenceEngine(
        clock: clock,
        timers: timers,
        exposedSessions: () => {'sess-1'},
        liveLeases: () => const <String>{},
        idFactory: () => 'fixed-id',
      );
      engine2
        ..start()
        ..markConnected()
        ..setAgentState('goal_builder@macbook', AgentRunState.live);
      await pump();
      final envelope = engine2.snapshot().toEnvelope(
        idFactory: () => 'fixed-id',
      );
      expect(envelope.kind, NetworkEnvelopeKind.presence);
      expect(envelope.network, isNull, reason: 'device-level frame, §3');
      expect(envelope.channel, isNull);
      expect(envelope.isValid, isTrue);
      expect(envelope.toJson(), {
        'v': 1,
        'kind': 'presence',
        'msgId': 'fixed-id',
        'ts': '2026-11-12T10:00:00.000Z',
        'machine': 'online',
        'agents': [
          {
            'address': 'goal_builder@macbook',
            'name': 'goal_builder',
            'state': 'live',
          },
        ],
        'sessions': [
          {'id': 'sess-1', 'state': 'wake_on_dm'},
        ],
      });
      final parsed = PresenceFrame.fromEnvelope(
        NetworkEnvelope.fromJson(envelope.toJson()),
      );
      expect(parsed, isNotNull);
      expect(parsed!.msgId, 'fixed-id');
      expect(parsed.machine, MachinePresence.online);
      expect(parsed.agents, {'goal_builder@macbook': AgentRunState.live});
      expect(parsed.sessions, {'sess-1': ConnectorSessionPresence.wakeOnDm});
      expect(
        PresenceFrame.fromEnvelope(
          NetworkEnvelope(
            kind: NetworkEnvelopeKind.mail,
            msgId: 'm',
            network: 'n',
            channel: 'c',
            ts: '2026-11-12T10:00:00.000Z',
            ciphertext: 'c',
          ),
        ),
        isNull,
      );
      engine2.dispose();
    },
  );

  test('session metadata is additive and legacy id-only rows still decode', () {
    final engine2 = PresenceEngine(
      clock: clock,
      timers: timers,
      exposedSessions: () => {'sess-rich', 'sess-legacy'},
      liveLeases: () => {'sess-rich'},
      idFactory: () => 'metadata-id',
    );
    engine2.sessionMetadata = () => const {
      'sess-rich': ConnectorSessionMetadata(
        title: 'Release plan',
        path: '/work/flutter_agent',
        lastActivity: null,
      ),
    };
    final rich = PresenceFrame(
      msgId: 'metadata-id',
      ts: '2026-11-12T10:00:00.000Z',
      machine: MachinePresence.online,
      sessions: const {
        'sess-rich': ConnectorSessionPresence.live,
        'sess-legacy': ConnectorSessionPresence.wakeOnDm,
      },
      sessionMetadata: const {
        'sess-rich': ConnectorSessionMetadata(
          title: 'Release plan',
          path: '/work/flutter_agent',
          lastActivity: null,
        ),
      },
    );
    final envelope = rich.toEnvelope();
    final rows = envelope.payload['sessions'] as List;
    expect(rows[0], {
      'id': 'sess-rich',
      'state': 'live',
      'title': 'Release plan',
      'path': '/work/flutter_agent',
    });
    expect(rows[1], {'id': 'sess-legacy', 'state': 'wake_on_dm'});
    final decoded = PresenceFrame.fromEnvelope(envelope)!;
    expect(decoded.sessionMetadata['sess-rich']?.title, 'Release plan');
    expect(decoded.sessionMetadata['sess-rich']?.path, '/work/flutter_agent');
    expect(decoded.sessionMetadata.containsKey('sess-legacy'), isFalse);
    expect(decoded.sessions['sess-legacy'], ConnectorSessionPresence.wakeOnDm);
    expect(
      ConnectorSessionPresence.tryParse('wake-on-DM'),
      ConnectorSessionPresence.wakeOnDm,
    );
    engine2.dispose();
  });

  test('ConnectorSessionMetadata equality and hashCode cover every field', () {
    final activity = DateTime.utc(2026, 11, 14, 12);
    const base = ConnectorSessionMetadata(
      title: 'Release plan',
      path: '/work/flutter_agent',
    );
    final full = ConnectorSessionMetadata(
      title: 'Release plan',
      path: '/work/flutter_agent',
      lastActivity: activity,
    );
    expect(base == base, isTrue);
    expect(base == full, isFalse); // lastActivity differs
    expect(
      base,
      const ConnectorSessionMetadata(
        title: 'Release plan',
        path: '/work/flutter_agent',
      ),
    );
    expect(base.hashCode, base.hashCode);
    expect(
      base ==
          const ConnectorSessionMetadata(
            title: 'Other title',
            path: '/work/flutter_agent',
          ),
      isFalse,
    );
    expect(
      base ==
          const ConnectorSessionMetadata(
            title: 'Release plan',
            path: '/other/path',
          ),
      isFalse,
    );
    expect(base == Object(), isFalse);
    expect(full == base, isFalse);
    expect(
      full,
      ConnectorSessionMetadata(
        title: 'Release plan',
        path: '/work/flutter_agent',
        lastActivity: activity,
      ),
    );
    expect(
      full.hashCode,
      ConnectorSessionMetadata(
        title: 'Release plan',
        path: '/work/flutter_agent',
        lastActivity: activity,
      ).hashCode,
    );
  });

  test('toString hides payload details (diagnostics hygiene)', () async {
    engine.start();
    await pump();
    expect(engine.snapshot().toString(), contains('machine: offline'));
    expect(engine.snapshot().toString(), contains('metadata: 0'));
  });

  group('presence metadata budget (issue #2571)', () {
    /// One realistic catalog row: title, full path, cwd slug, activity.
    ConnectorSessionMetadata row(int index, {DateTime? activity}) =>
        ConnectorSessionMetadata(
          title: 'Release plan $index',
          path: '/Users/owner/git/flutter_agent/worktree-$index',
          cwd: 'worktree-$index',
          lastActivity:
              activity ??
              clock.now().subtract(Duration(minutes: index)), // newer = lower
        );

    /// The budget's own measure: UTF-8 JSON bytes of every attached row.
    int wireBytes(PresenceFrame frame) => frame.sessionMetadata.values
        .map((metadata) => utf8.encode(jsonEncode(metadata.toJson())).length)
        .fold(0, (sum, bytes) => sum + bytes);

    int rowBytes(ConnectorSessionMetadata metadata) =>
        utf8.encode(jsonEncode(metadata.toJson())).length;

    PresenceEngine budgeted({
      required int metadataBudgetBytes,
      required Set<String> exposed,
      required Map<String, ConnectorSessionMetadata> Function() metadata,
    }) => PresenceEngine(
      clock: clock,
      timers: timers,
      exposedSessions: () => exposed,
      liveLeases: () => const <String>{},
      metadataBudgetBytes: metadataBudgetBytes,
      idFactory: () => 'budget-id',
    )..sessionMetadata = metadata;

    test('default budget is 16 KiB', () {
      expect(PresenceEngine.presenceMetadataBudgetBytes, 16 * 1024);
      expect(
        engine.metadataBudgetBytes,
        PresenceEngine.presenceMetadataBudgetBytes,
      );
    });

    test('N sessions: serialized metadata stays within the default budget, '
        'newest kept, every session keeps its presence state', () async {
      const count = 200;
      final ids = [
        for (var i = 0; i < count; i++) 'sess-${i.toString().padLeft(3, '0')}',
      ];
      final engine2 = budgeted(
        metadataBudgetBytes: PresenceEngine.presenceMetadataBudgetBytes,
        // Exposure order is NOT recency order: the budget must sort.
        exposed: ids.reversed.toSet(),
        metadata: () => {
          for (final id in ids) id: row(int.parse(id.substring(5))),
        },
      );
      final seen = <PresenceFrame>[];
      final sub = engine2.frames.listen(seen.add);
      engine2
        ..start()
        ..markConnected();
      await pump();
      final frame = seen.last;
      expect(wireBytes(frame), lessThanOrEqualTo(16 * 1024));
      expect(frame.metadataCount, frame.sessionMetadata.length);
      expect(frame.metadataCount, greaterThan(0));
      expect(frame.metadataCount, lessThan(count), reason: 'budget cuts');
      // Newest-first: the kept ids are exactly the newest `metadataCount`.
      expect(
        frame.sessionMetadata.keys.toList(),
        orderedEquals(ids.take(frame.metadataCount)),
      );
      expect(frame.sessionMetadata.containsKey(ids.last), isFalse);
      // Presence states are complete: the cut only drops metadata.
      expect(frame.sessions, hasLength(count));
      expect(frame.sessions.keys, containsAll(ids));
      expect(frame.sessions[ids.last], ConnectorSessionPresence.wakeOnDm);
      // The wire round trip keeps every session row (metadata or not).
      expect(
        PresenceFrame.fromEnvelope(frame.toEnvelope())!.sessions,
        hasLength(count),
      );
      await sub.cancel();
      engine2.dispose();
    });

    test('the cut is tight: the next row would have exceeded the budget', () {
      const budget = 1024;
      final ids = [
        for (var i = 0; i < 60; i++) 'sess-${i.toString().padLeft(2, '0')}',
      ];
      final engine2 = budgeted(
        metadataBudgetBytes: budget,
        exposed: ids.toSet(),
        metadata: () => {
          for (final id in ids) id: row(int.parse(id.substring(5))),
        },
      );
      final frame = engine2.snapshot();
      final used = wireBytes(frame);
      expect(used, lessThanOrEqualTo(budget));
      final next = row(frame.metadataCount);
      expect(used + rowBytes(next), greaterThan(budget));
      expect(frame.sessions, hasLength(60));
      expect(frame.metadataCount, greaterThan(1));
      engine2.dispose();
    });

    test('non-positive budget attaches no metadata, sessions intact', () {
      final engine2 = budgeted(
        metadataBudgetBytes: 0,
        exposed: const {'sess-1', 'sess-2'},
        metadata: () => {'sess-1': row(1)},
      );
      final frame = engine2.snapshot();
      expect(frame.sessionMetadata, isEmpty);
      expect(frame.metadataCount, 0);
      expect(frame.sessions.keys, ['sess-1', 'sess-2']);
      expect(frame.toEnvelope().payload['sessions'], [
        {'id': 'sess-1', 'state': 'offline'},
        {'id': 'sess-2', 'state': 'offline'},
      ]);
      engine2.dispose();
    });

    test('zero / absent / non-exposed metadata path is unchanged', () {
      final bare = PresenceEngine(
        clock: clock,
        timers: timers,
        exposedSessions: () => const {'sess-1', 'sess-2'},
        idFactory: () => 'bare-id',
      );
      var frame = bare.snapshot();
      expect(frame.sessionMetadata, isEmpty);
      expect(frame.metadataCount, 0);
      expect(frame.sessions, hasLength(2));
      expect(frame.toEnvelope().payload['sessions'], [
        {'id': 'sess-1', 'state': 'offline'},
        {'id': 'sess-2', 'state': 'offline'},
      ]);

      bare.sessionMetadata = () => const <String, ConnectorSessionMetadata>{};
      expect(bare.snapshot().metadataCount, 0);

      // Metadata for a session that is not exposed never rides the frame.
      bare.sessionMetadata = () => {'sess-other': row(0)};
      frame = bare.snapshot();
      expect(frame.sessionMetadata, isEmpty);
      expect(frame.metadataCount, 0);
      expect(frame.sessions.keys, ['sess-1', 'sess-2']);
      bare.dispose();
    });

    test('every session row carries its network memberships; without the '
        'delegate the legacy stripped form is unchanged', () {
      final engine2 = PresenceEngine(
        clock: clock,
        timers: timers,
        exposedSessions: () => const {'sess-1', 'sess-2'},
        idFactory: () => 'nets-id',
      );
      engine2.sessionNetworks = () => const ['net-personal'];
      expect(engine2.snapshot().toEnvelope().payload['sessions'], [
        {
          'id': 'sess-1',
          'state': 'offline',
          'networks': ['net-personal'],
        },
        {
          'id': 'sess-2',
          'state': 'offline',
          'networks': ['net-personal'],
        },
      ]);

      // An empty/absent delegate keeps the legacy `{id,state}`-only row.
      engine2.sessionNetworks = () => const [];
      expect(engine2.snapshot().toEnvelope().payload['sessions'], [
        {'id': 'sess-1', 'state': 'offline'},
        {'id': 'sess-2', 'state': 'offline'},
      ]);
      engine2.dispose();
    });

    test('only phone-rendered fields ride the wire: no snippet, '
        'subagent filter kept, snippet-only rows skipped', () {
      final engine2 = budgeted(
        metadataBudgetBytes: 4096,
        exposed: const {'sess-a', 'sess-b', 'sess-c'},
        metadata: () => const {
          'sess-a': ConnectorSessionMetadata(
            title: 'Release plan',
            snippet: 'a long first-prompt snippet that must not ride',
            path: '/work/flutter_agent',
            lastActivity: null,
          ),
          'sess-b': ConnectorSessionMetadata(isSubagent: true),
          'sess-c': ConnectorSessionMetadata(snippet: 'snippet only'),
        },
      );
      final frame = engine2.snapshot();
      expect(frame.metadataCount, 2);
      expect(frame.sessionMetadata['sess-a']?.title, 'Release plan');
      expect(frame.sessionMetadata['sess-a']?.snippet, isNull);
      expect(frame.sessionMetadata.containsKey('sess-c'), isFalse);
      expect(frame.toEnvelope().payload['sessions'], [
        {
          'id': 'sess-a',
          'state': 'offline',
          'title': 'Release plan',
          'path': '/work/flutter_agent',
        },
        {'id': 'sess-b', 'state': 'offline', 'subagent': true},
        {'id': 'sess-c', 'state': 'offline'},
      ]);
      // Legacy decoding stays lenient: a peer's snippet still decodes.
      final legacy = PresenceFrame(
        msgId: 'legacy',
        ts: '2026-11-12T10:00:00.000Z',
        machine: MachinePresence.online,
        sessions: const {'sess-a': ConnectorSessionPresence.live},
        sessionMetadata: const {
          'sess-a': ConnectorSessionMetadata(snippet: 'peer snippet'),
        },
      );
      final decoded = PresenceFrame.fromEnvelope(legacy.toEnvelope())!;
      expect(decoded.sessionMetadata['sess-a']?.snippet, 'peer snippet');
      expect(decoded.metadataCount, 1);
      engine2.dispose();
    });

    test('unstamped rows rank last; equal stamps tie-break by id', () {
      final stamped = row(1, activity: clock.now());
      final unstamped = ConnectorSessionMetadata(title: 'Release plan 1');
      final rows = <String, ConnectorSessionMetadata>{
        'sess-b': stamped,
        'sess-a': stamped,
        'sess-z': unstamped,
      };
      // Exactly one row fits.
      final engine2 = budgeted(
        metadataBudgetBytes: rowBytes(stamped) * 2 - 1,
        exposed: rows.keys.toSet(),
        metadata: () => rows,
      );
      expect(engine2.snapshot().sessionMetadata.keys, ['sess-a']);
      engine2.dispose();
      // Two fit: both stamped rows (either order of id) beat the unstamped one.
      final engine3 = budgeted(
        metadataBudgetBytes: rowBytes(stamped) * 2,
        exposed: rows.keys.toSet(),
        metadata: () => rows,
      );
      expect(
        engine3.snapshot().sessionMetadata.keys,
        unorderedEquals(['sess-a', 'sess-b']),
      );
      engine3.dispose();
    });
  });

  group('presence metadata title wire bound', () {
    test(
      'heartbeat titles use the same 64-rune server bound as roster PATCH',
      () {
        final metadata = ConnectorSessionMetadata(
          title: List.filled(80, '😀').join(),
        );
        final wire = metadata.toJson()['title']! as String;
        expect(wire.runes.length, 64);
        expect(wire, '${List.filled(63, '😀').join()}…');
      },
    );
  });
}
