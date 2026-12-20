// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2668 T5 — the [FaChatScreen] delta path (IT-01/IT-02/IT-05, AC10):
/// an opt-in [FaChatDeltaSource] host drives single-row updates through
/// the synchronizer; a legacy host keeps the unchanged snapshot path.
library;

import 'dart:async';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

/// A [FakeChatService] that also implements the gh-2668 capability: a
/// broadcast delta stream plus the snapshot revision.
class _DeltaTestService extends FakeChatService implements FaChatDeltaSource {
  final _deltas = StreamController<FaChatDelta>.broadcast();

  @override
  Stream<FaChatDelta> get deltas => _deltas.stream;

  @override
  int revision = 0;

  List<FaChatMessage> msgs = const [];

  bool streaming = false;

  @override
  List<FaChatMessage> get messages => msgs;

  @override
  bool get isStreaming => streaming;

  int emitted = 0;
  void emit(FaChatDelta delta) {
    emitted++;
    // The host contract: a delta source applies the change to its own
    // transcript and publishes the revision the snapshot now reflects.
    revision = delta.revision;
    _deltas.add(delta);
  }

  void close() => _deltas.close();
}

List<FaChatMessage> _snapshot(int count) => [
  for (var i = 0; i < count; i++)
    FaChatMessage(
      id: 'm-$i',
      role: i.isEven ? 'user' : 'assistant',
      content: 'row $i',
    ),
];

Future<void> _pump(WidgetTester tester, FakeChatService service) async {
  tester.view.physicalSize = const Size(600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: service)));
  // The handshake (subscribe → snapshot → initialize) and the sync
  // settle within fixed pumps.
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() {
    FaChatHost.onDeltaDiagnostic = null;
    FaChatScreen.debugTranscriptSyncGate = null;
  });
  tearDown(() {
    FaChatHost.onDeltaDiagnostic = null;
    FaChatScreen.debugTranscriptSyncGate = null;
  });

  testWidgets('IT-01: 100-row snapshot then 100 streaming updates — one full '
      'projection, exactly 100 target-row updates (AC1)', (tester) async {
    final events = <FaChatDeltaDiagnostic>[];
    FaChatHost.onDeltaDiagnostic = events.add;
    final service = _DeltaTestService()..msgs = _snapshot(100);
    await _pump(tester, service);

    // History renders; the snapshot projection ran exactly once.
    expect(find.text('row 98'), findsOneWidget);
    expect(
      events.where((e) => e.op == 'init'),
      hasLength(1),
      reason: 'one snapshot projection, nothing else',
    );

    // 100 streaming updates to the live tail row.
    for (var n = 1; n <= 100; n++) {
      service.emit(
        FaChatDelta.update(
          FaChatMessage(id: 'm-99', role: 'assistant', content: 'live $n'),
          revision: n,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(milliseconds: 100));

    expect(
      events.where((e) => e.op == 'update'),
      hasLength(100),
      reason: 'every delta applied',
    );
    expect(
      events.where((e) => e.op == 'init'),
      hasLength(1),
      reason: 'NO whole-transcript projection during streaming',
    );
    // Byte-exact final flush; older rows intact.
    expect(find.text('live 100'), findsOneWidget);
    expect(find.text('row 97'), findsOneWidget);
    service.close();
  });

  testWidgets('IT-02: a streaming update rebuilds only the target tile — '
      'unrelated rows keep widget identity (AC2)', (tester) async {
    final service = _DeltaTestService()..msgs = _snapshot(30);
    await _pump(tester, service);

    // Rows near the visible tail: 27 is unrelated, 29 is the live one.
    final unrelatedBefore = tester.widget<Text>(find.text('row 27'));
    await tester.pump();

    for (var n = 1; n <= 3; n++) {
      service.emit(
        FaChatDelta.update(
          FaChatMessage(id: 'm-29', role: 'assistant', content: 'live $n'),
          revision: n,
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('live 3'), findsOneWidget);
    // The unrelated row's Text widget instance did not change: no
    // reproject, no rebuild of that tile (the projection returned the
    // SAME row object; flutter_chat only rebuilt the target).
    final unrelatedAfter = tester.widget<Text>(find.text('row 27'));
    expect(
      identical(unrelatedBefore, unrelatedAfter),
      isTrue,
      reason: 'the unrelated tile must not rebuild',
    );
    expect(find.text('row 27'), findsOneWidget);
    service.close();
  });

  testWidgets(
    'IT-01b: appends through the delta path land at the tail and keep '
    'history stable (AC2)',
    (tester) async {
      final service = _DeltaTestService()..msgs = _snapshot(20);
      await _pump(tester, service);

      service.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'm-20', role: 'user', content: 'a new prompt'),
          revision: 1,
        ),
      );
      service.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'm-21', role: 'tool', content: '{}'),
          revision: 2,
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('a new prompt'), findsOneWidget);
      // Near-tail history intact (the reversed list builds lazily — the
      // oldest row is off-screen and never mounted).
      expect(find.text('row 17'), findsOneWidget);
      expect(find.text('row 19'), findsOneWidget);
      service.close();
    },
  );

  testWidgets(
    'IT-04: a gap delta recovers through a fresh snapshot without ghost '
    'or missing rows (AC5)',
    (tester) async {
      final events = <FaChatDeltaDiagnostic>[];
      FaChatHost.onDeltaDiagnostic = events.add;
      final service = _DeltaTestService()..msgs = _snapshot(10);
      await _pump(tester, service);

      // A revision gap: baseline is 0, this delta skips to 5.
      service.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'm-10', role: 'user', content: 'gap row'),
          revision: 5,
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      // The recovery re-reads the host snapshot (unchanged list) — the
      // gap row must NOT appear guessed.
      expect(find.text('gap row'), findsNothing);
      expect(find.text('row 9'), findsOneWidget);
      expect(
        events.where((e) => e.op == 'gap'),
        hasLength(1),
        reason: 'the gap was detected and recovered',
      );
      expect(
        events.where((e) => e.op == 'recovered'),
        hasLength(1),
        reason: 'one fresh snapshot landed',
      );
      service.close();
    },
  );

  testWidgets(
    'IT-05: a legacy host without the delta capability renders through '
    'the unchanged snapshot path (AC6)',
    (tester) async {
      final events = <FaChatDeltaDiagnostic>[];
      FaChatHost.onDeltaDiagnostic = events.add;
      final service = LegacyHostService()..msgs = _snapshot(5);
      await _pump(tester, service);
      expect(find.text('row 4'), findsOneWidget);

      // Whole-list notification: the legacy sync diffs the projection.
      service.msgs = [
        ...service.msgs,
        FaChatMessage(role: 'assistant', content: 'legacy reply'),
      ];
      service.notifyListeners();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('legacy reply'), findsOneWidget);
      expect(find.text('row 0'), findsOneWidget);
      // No delta instrumentation on the legacy path.
      expect(events, isEmpty);
    },
  );

  testWidgets('AC10/E15: dispose cancels the subscription — late deltas are '
      'ignored and raise nothing', (tester) async {
    final events = <FaChatDeltaDiagnostic>[];
    FaChatHost.onDeltaDiagnostic = events.add;
    final service = _DeltaTestService()..msgs = _snapshot(5);
    await _pump(tester, service);
    final eventsBeforeDispose = events.length;
    expect(eventsBeforeDispose, greaterThan(0));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 100));

    // Late deltas after dispose: no diagnostics, no exceptions.
    service.emit(
      FaChatDelta.append(
        FaChatMessage(id: 'm-5', role: 'user', content: 'too late'),
        revision: 1,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(events.length, eventsBeforeDispose);
    service.close();
  });

  testWidgets(
    'IT-04b: a malformed batch (duplicate row ids) recovers through the '
    'snapshot — the subscription survives, no rows invented',
    (tester) async {
      final events = <FaChatDeltaDiagnostic>[];
      FaChatHost.onDeltaDiagnostic = events.add;
      final service = _DeltaTestService()..msgs = _snapshot(5);
      await _pump(tester, service);

      // Duplicate stable ids: the controller rejects the batch.
      service.emit(
        FaChatDelta.batch([
          FaChatMessage(id: 'd-0', role: 'user', content: 'one'),
          FaChatMessage(id: 'd-0', role: 'assistant', content: 'two'),
        ], revision: 1),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));

      // The recovery re-read the host snapshot: transcript intact.
      expect(find.text('row 4'), findsOneWidget);
      expect(find.text('one'), findsNothing);
      expect(find.text('two'), findsNothing);
      // And the pipe still works afterwards.
      service.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'm-5', role: 'user', content: 'still alive'),
          revision: 2,
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('still alive'), findsOneWidget);
      service.close();
    },
  );

  testWidgets(
    'handshake race: a delta emitted DURING the snapshot read queues and '
    'applies after the snapshot lands — no loss (gh-2668 handshake)',
    (tester) async {
      final service = RacyDeltaService()..msgs = _snapshot(5);
      await _pump(tester, service);
      // The racy delta (revision 1, emitted while the handshake read
      // `messages`) applied on top of the snapshot.
      expect(find.text('live 42'), findsOneWidget);
      expect(find.text('row 3'), findsNothing);
      service.close();
    },
  );

  testWidgets(
    'a parked B delta handshake cannot replace A or drain B queued rows',
    (tester) async {
      final b = _DeltaTestService()
        ..msgs = [
          FaChatMessage(id: 'b-0', role: 'user', content: 'B snapshot'),
        ];
      final a = _DeltaTestService()
        ..msgs = [FaChatMessage(id: 'a-0', role: 'user', content: 'A visible')];
      addTearDown(b.close);
      addTearDown(a.close);
      final bStarted = Completer<void>();
      final releaseB = Completer<void>();
      FaChatScreen.debugTranscriptSyncGate = (service) {
        if (!identical(service, b)) return Future<void>.value();
        if (!bStarted.isCompleted) bStarted.complete();
        return releaseB.future;
      };

      await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: b)));
      await bStarted.future;
      b.emit(
        FaChatDelta.append(
          FaChatMessage(id: 'b-1', role: 'assistant', content: 'B queued'),
          revision: 1,
        ),
      );
      await tester.pump(); // B's event is parked in B's handshake queue.

      await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: a)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('A visible'), findsOneWidget);

      releaseB.complete();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(find.text('A visible'), findsOneWidget);
      expect(find.text('B snapshot'), findsNothing);
      expect(find.text('B queued'), findsNothing);
    },
  );

  testWidgets('a parked B legacy diff cannot replace swapped A', (
    tester,
  ) async {
    final b = LegacyHostService()
      ..msgs = [FaChatMessage(id: 'b-0', role: 'user', content: 'B legacy')];
    final a = LegacyHostService()
      ..msgs = [FaChatMessage(id: 'a-0', role: 'user', content: 'A legacy')];
    final bStarted = Completer<void>();
    final releaseB = Completer<void>();
    FaChatScreen.debugTranscriptSyncGate = (service) {
      if (!identical(service, b)) return Future<void>.value();
      if (!bStarted.isCompleted) bStarted.complete();
      return releaseB.future;
    };

    await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: b)));
    await bStarted.future;
    await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: a)));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('A legacy'), findsOneWidget);

    releaseB.complete();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('A legacy'), findsOneWidget);
    expect(find.text('B legacy'), findsNothing);
  });

  testWidgets('E4: a service swap mid-stream re-subscribes and the new session '
      'snapshot replaces the old rows (reset semantics)', (tester) async {
    final first = _DeltaTestService()..msgs = _snapshot(6);
    await _pump(tester, first);

    final second = _DeltaTestService()
      ..msgs = [
        FaChatMessage(id: 's-0', role: 'user', content: 'fresh session'),
      ];
    await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: second)));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('fresh session'), findsOneWidget);
    expect(
      find.text('row 5'),
      findsNothing,
      reason: 'no ghost rows from the prior session',
    );
    // The old surface's late deltas must not reach the new one.
    first.emit(
      FaChatDelta.append(
        FaChatMessage(id: 'x-0', role: 'user', content: 'ghost'),
        revision: 1,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('ghost'), findsNothing);
    first.close();
    second.close();
  });

  testWidgets(
    'REWORK BLOCKING: a malformed initial snapshot must not wedge the '
    'transcript — the handshake recovers and stays live (gh-2668 review)',
    (tester) async {
      final events = <FaChatDeltaDiagnostic>[];
      FaChatHost.onDeltaDiagnostic = events.add;
      // Duplicate stable ids: the controller rejects the snapshot, so
      // the handshake install throws.
      final service = _DeltaTestService()
        ..msgs = [
          FaChatMessage(id: 'd-0', role: 'user', content: 'one'),
          FaChatMessage(id: 'd-0', role: 'assistant', content: 'two'),
        ];
      await _pump(tester, service);

      // No uncaught async error may escape the handshake, and nothing
      // may render yet (the host snapshot is malformed).
      expect(find.text('one'), findsNothing);
      expect(find.text('two'), findsNothing);

      // The host repairs its transcript; the still-live pipe must
      // recover through a fresh snapshot instead of wedging forever.
      final repaired = [
        ..._snapshot(3),
        FaChatMessage(id: 'm-3', role: 'user', content: 'recovered'),
      ];
      service
        ..msgs = repaired
        ..emit(
          FaChatDelta.append(
            FaChatMessage(id: 'm-3', role: 'user', content: 'recovered'),
            revision: 4,
          ),
        );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('recovered'), findsOneWidget);
      expect(find.text('row 2'), findsOneWidget);
      expect(
        events.where((e) => e.op == 'recovered'),
        isNotEmpty,
        reason: 'the transcript recovered through a fresh snapshot',
      );
      service.close();
    },
  );

  testWidgets(
    'REWORK IMPORTANT: a delta burst applies serialized — no spurious '
    'gap recovery, no ghost rows (gh-2668 review)',
    (tester) async {
      final events = <FaChatDeltaDiagnostic>[];
      FaChatHost.onDeltaDiagnostic = events.add;
      final service = _DeltaTestService()..msgs = _snapshot(2);
      await _pump(tester, service);

      // BURST: two appends emitted in one host turn — broadcast
      // delivery hands both to the screen before either apply settles.
      service
        ..emit(
          FaChatDelta.append(
            FaChatMessage(id: 'm-2', role: 'user', content: 'burst one'),
            revision: 1,
          ),
        )
        ..emit(
          FaChatDelta.append(
            FaChatMessage(id: 'm-3', role: 'assistant', content: 'burst two'),
            revision: 2,
          ),
        );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        events.where((e) => e.op == 'gap' || e.op == 'recovery'),
        isEmpty,
        reason: 'no spurious gap recovery inside a burst',
      );
      expect(find.text('burst one'), findsOneWidget);
      expect(find.text('burst two'), findsOneWidget);
      expect(find.text('row 0'), findsOneWidget);
      expect(find.text('row 1'), findsOneWidget);
      service.close();
    },
  );

  testWidgets('REWORK SUGGESTION: a stale reset queued during the handshake is '
      'dropped — the installed snapshot is not rolled back; a live reset '
      'still applies (gh-2668 review)', (tester) async {
    final service = RebasingResetService()
      ..revision = 9
      ..msgs = [FaChatMessage(id: 'old-0', role: 'user', content: 'current')]
      ..staleReset = FaChatDelta.reset([
        FaChatMessage(id: 'new-0', role: 'user', content: 'rolled'),
      ], revision: 0);
    await _pump(tester, service);

    // The reset (revision rebased to 0) was emitted while the
    // handshake read `messages`: it queues behind a snapshot at
    // revision 9 that already supersedes it — the drain must drop it
    // instead of rolling the fresh transcript back.
    expect(find.text('rolled'), findsNothing);
    expect(find.text('current'), findsOneWidget);

    // A LIVE reset (revision newer than the baseline) still applies
    // at any revision — session switches keep working.
    service.emit(
      FaChatDelta.reset([
        FaChatMessage(id: 'live-0', role: 'user', content: 'switched'),
      ], revision: 10),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('switched'), findsOneWidget);
    expect(find.text('current'), findsNothing);
    service.close();
  });

  testWidgets('a positional jump resolves the stable row KEY (gh-2668/#2697)'
      ': `msg-<index>` lands exactly where the row id itself lands', (
    tester,
  ) async {
    // Rows are keyed by the host's stable id, so a positional `msg-<index>`
    // target has no row of its own: the jump must resolve the position to
    // the live row id, or the key pass misses and only the index-fraction
    // approximation lands. The oracle is self-referential — the positional
    // jump and the row-id jump address the same row and must land the view
    // at the same pixel.
    final service = _ScrollJumpService()
      ..msgs = [
        for (var i = 0; i < 60; i++)
          FaChatMessage(
            id: 'm-$i',
            role: i.isEven ? 'user' : 'assistant',
            content: 'row $i',
          ),
      ];
    await _pump(tester, service);
    expect(service.handler, isNotNull);
    final void Function(String) handler = service.handler!;

    // Park the view on a neighbour so the target row is BUILT: the key
    // pass exists for mounted rows only (the fraction pass is what gets the
    // view there first).
    Future<void> park() async {
      handler('msg-31');
      await tester.pumpAndSettle();
    }

    Future<double> landWith(String id) async {
      await park();
      handler(id);
      await tester.pumpAndSettle();
      return tester.getRect(find.text('row 30')).top;
    }

    final positionalTop = await landWith('msg-30');
    final rowIdTop = await landWith('m-30');

    expect(
      positionalTop,
      closeTo(rowIdTop, 2),
      reason:
          'a positional jump must resolve the stable row key, not the '
          'index-fraction approximation',
    );
  });
}

/// A plain legacy [FakeChatService] (no delta capability).
class LegacyHostService extends FakeChatService {
  List<FaChatMessage> msgs = const [];
  @override
  List<FaChatMessage> get messages => msgs;
  bool streaming = false;
  @override
  bool get isStreaming => streaming;
}

/// Emits a delta (revision 1) while the handshake's snapshot read runs:
/// `messages` fires once mid-read, so the event queues and must drain
/// onto the snapshot (gh-2668 handshake, no loss).
class RacyDeltaService extends _DeltaTestService {
  bool _fired = false;

  @override
  List<FaChatMessage> get messages {
    if (!_fired) {
      _fired = true;
      emit(
        FaChatDelta.update(
          FaChatMessage(id: 'm-3', role: 'assistant', content: 'live 42'),
          revision: 1,
        ),
      );
    }
    return super.messages;
  }
}

/// Emits a stale session-switch reset (revision REBASED to 0) while the
/// handshake's snapshot read runs: the reset queues behind a snapshot
/// whose revision already supersedes it, so the drain must drop it —
/// a rebasing host must not roll the fresh transcript back
/// (gh-2668 review, handshake drain contract).
class RebasingResetService extends _DeltaTestService {
  FaChatDelta? staleReset;
  bool _fired = false;

  @override
  List<FaChatMessage> get messages {
    if (!_fired) {
      _fired = true;
      final reset = staleReset;
      if (reset != null) emit(reset);
    }
    return super.messages;
  }
}

/// A [FakeChatService] that keeps the screen's jump handler reachable, so a
/// test drives jump-to-message the way the marker chip and the messages
/// sheet do.
class _ScrollJumpService extends FakeChatService {
  List<FaChatMessage> msgs = const [];
  void Function(String messageId)? handler;

  @override
  List<FaChatMessage> get messages => msgs;
  @override
  void Function(String messageId)? get scrollToMessageHandler => handler;
  @override
  set scrollToMessageHandler(void Function(String messageId)? value) =>
      handler = value;
}
