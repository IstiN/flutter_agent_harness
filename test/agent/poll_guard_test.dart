import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2495 — the anti-poll guard: shape classification for the poll
/// pattern (`bash` sleep/echo no-op ticks + `bash_job` status/output
/// reads), the id-agnostic cycle shape, the job-id-normalized state
/// signature, and the streak machine (notice at 3 unchanged cycles,
/// honest abort at 6, resets on changed output / changed shape /
/// steering). The guard's reason to exist: job ids VARY across poll
/// cycles, so the gh-2461 identical-call guard never fires on the
/// observed run 46186528757 (201 × `sleep 55; echo tick`, 214 ×
/// `bash_job output/status`, ids sh-1…sh-213).
void main() {
  const model = Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: 100000,
    maxTokens: 4096,
  );

  AssistantMessage assistant(List<ContentBlock> content) => AssistantMessage(
    content: content,
    api: model.api,
    provider: model.provider,
    model: model.id,
    usage: Usage.zero,
    stopReason: StopReason.toolUse,
    timestamp: DateTime.utc(2026),
  );

  ToolCall call(
    String id,
    String name, [
    Map<String, dynamic> args = const {},
  ]) => ToolCall(id: id, name: name, arguments: args);

  ToolResultMessage result(
    String callId,
    String text, {
    String name = 'bash',
    bool isError = false,
  }) => ToolResultMessage(
    toolCallId: callId,
    toolName: name,
    content: [TextContent(text: text)],
    isError: isError,
    timestamp: DateTime.utc(2026),
  );

  /// One poll cycle: a foreground no-op tick plus one `bash_job` read of
  /// a fresh job id — the exact run-46186528757 shape, ids varying.
  (AssistantMessage, List<ToolResultMessage>) pollCycle(
    int n, {
    String tail = '',
  }) {
    final calls = [
      call('c1-$n', 'bash', {'command': 'sleep 55; echo tick'}),
      call('c2-$n', 'bash_job', {'action': 'output', 'id': 'sh-$n'}),
    ];
    final results = [
      result('c1-$n', 'tick\n'),
      result(
        'c2-$n',
        tail.isEmpty ? '(no output yet) sh-$n.log' : tail,
        name: 'bash_job',
      ),
    ];
    return (assistant(calls), results);
  }

  group('unit: no-op tick command classifier', () {
    test('sleep + echo/printf segments are no-op ticks', () {
      expect(isNoOpTickCommand('sleep 55; echo tick'), isTrue);
      expect(isNoOpTickCommand('sleep 5 && echo tick'), isTrue);
      expect(isNoOpTickCommand('sleep 55\necho tick'), isTrue);
      expect(isNoOpTickCommand('echo tick'), isTrue);
      expect(isNoOpTickCommand('printf \'%s\\n\' tick'), isTrue);
      expect(isNoOpTickCommand('sleep 5m'), isTrue);
      expect(isNoOpTickCommand('true'), isTrue);
      expect(isNoOpTickCommand(':'), isTrue);
      expect(isNoOpTickCommand('sleep 1; : ; true'), isTrue);
    });

    test('commands with a substantive segment are NOT no-op ticks', () {
      expect(isNoOpTickCommand('sleep 55; tail -50 sh-1.log'), isFalse);
      expect(isNoOpTickCommand('sleep 5; curl https://example.test'), isFalse);
      expect(isNoOpTickCommand('echo tick > /tmp/state'), isFalse);
      expect(isNoOpTickCommand('echo \$(date)'), isFalse);
      expect(isNoOpTickCommand(''), isFalse);
      expect(isNoOpTickCommand('watch -n 5 status'), isFalse);
    });

    // gh-2495 rework (PRRT_kwDOTXdlLc7KTVnr, ⚠️): the doc contract says
    // "no pipes", but `|` was checked NOWHERE — the fast-fail scan covers
    // only `[><$\`]` and `|` is not a separator, so a piped segment kept
    // its echo/printf head and classified as a tick. RED prediction: all
    // three expect(isFalse) lines FAIL today (the piped commands return
    // true — `tee` writes a file, `nc` hits the network; counting them
    // as no-information cycles can false-abort legitimate work at the
    // abort threshold).
    test('piped commands are NOT no-op ticks — a surviving `|` is a '
        'pipe (`||` is already split away as a separator)', () {
      expect(isNoOpTickCommand("printf y | tee /tmp/f"), isFalse);
      expect(isNoOpTickCommand('echo tick | tee -a /tmp/ticks.log'), isFalse);
      expect(isNoOpTickCommand('echo ping | nc -q1 health.internal'), isFalse);
      expect(isNoOpTickCommand('sleep 5; echo tick | tee /tmp/t'), isFalse);
    });

    test('job-id-bearing output text normalizes to a stable signature', () {
      final a = pollCycleSignature([
        result('c2-1', '(no output yet) sh-1.log', name: 'bash_job'),
      ]);
      final b = pollCycleSignature([
        result(
          'c2-2',
          '(no output yet) sh-2-1750000000123-ab12cd.log',
          name: 'bash_job',
        ),
      ]);
      expect(a, equals(b));
    });

    test('changed log content changes the signature', () {
      final a = pollCycleSignature([
        result('c2-1', 'line one', name: 'bash_job'),
      ]);
      final b = pollCycleSignature([
        result('c2-2', 'line one\nline two', name: 'bash_job'),
      ]);
      expect(a, isNot(equals(b)));
    });

    test('the error flag is part of the state', () {
      final a = pollCycleSignature([result('c1', 'tick\n')]);
      final b = pollCycleSignature([result('c1', 'tick\n', isError: true)]);
      expect(a, isNot(equals(b)));
    });
  });

  group('unit: poll shape keys', () {
    test('bash tick and bash_job status/output classify; others do not', () {
      expect(
        pollToolShapeKey(call('c', 'bash', {'command': 'sleep 55; echo tick'})),
        'bash:tick',
      );
      expect(
        pollToolShapeKey(
          call('c', 'bash_job', {'action': 'output', 'id': 'sh-1'}),
        ),
        'bash_job:output',
      );
      expect(
        pollToolShapeKey(call('c', 'bash_job', {'action': 'status'})),
        'bash_job:status',
      );
      expect(
        pollToolShapeKey(call('c', 'bash', {'command': 'tail -50 f'})),
        isNull,
      );
      expect(
        pollToolShapeKey(
          call('c', 'bash_job', {'action': 'stop', 'id': 'sh-1'}),
        ),
        isNull,
      );
      expect(pollToolShapeKey(call('c', 'read', {'path': 'x'})), isNull);
      expect(pollToolShapeKey(call('c', 'bash', {})), isNull);
    });

    test('turn shape: every call poll-shaped → sorted labels; any '
        'substantive call → null; no calls → null', () {
      final poll = assistant([
        call('c2', 'bash_job', {'action': 'output', 'id': 'sh-1'}),
        call('c1', 'bash', {'command': 'sleep 55; echo tick'}),
      ]);
      expect(pollTurnShape(poll), ['bash:tick', 'bash_job:output']);

      final mixed = assistant([
        call('c1', 'bash', {'command': 'sleep 55; echo tick'}),
        call('c2', 'read', {'path': 'src/main.dart'}),
      ]);
      expect(pollTurnShape(mixed), isNull);

      expect(pollTurnShape(assistant([TextContent(text: 'done')])), isNull);
    });
  });

  group('unit: AntiPollLoopGuard streak machine', () {
    test('varying job ids advance the streak: notice at 3 unchanged '
        'cycles, once per streak, abort at 6', () {
      final guard = AntiPollLoopGuard();
      expect(guard.streak, 0);

      // Cycle 1 and 2: below the threshold.
      for (var n = 1; n <= 2; n++) {
        final (message, results) = pollCycle(n);
        expect(
          guard.acceptTurn(message, results: results).action,
          PollGuardAction.none,
        );
      }
      expect(guard.streak, 2);

      // Cycle 3: the notice arms — exactly once per streak.
      final (third, thirdResults) = pollCycle(3);
      final notice = guard.acceptTurn(third, results: thirdResults);
      expect(notice.action, PollGuardAction.injectNotice);
      expect(notice.text, contains('<system-notice>'));
      expect(notice.text, contains('polling'));
      expect(notice.text, contains('headless drain'));

      final (fourth, fourthResults) = pollCycle(4);
      expect(
        guard.acceptTurn(fourth, results: fourthResults).action,
        PollGuardAction.none,
      );

      // Cycles 5 and 6: the honest abort lands on the 6th unchanged
      // cycle — three more poll cycles after the notice were ignored.
      for (var n = 5; n <= 5; n++) {
        final (message, results) = pollCycle(n);
        expect(
          guard.acceptTurn(message, results: results).action,
          PollGuardAction.none,
        );
      }
      final (sixth, sixthResults) = pollCycle(6);
      final abort = guard.acceptTurn(sixth, results: sixthResults);
      expect(abort.action, PollGuardAction.abortRun);
      expect(abort.text, contains('poll'));
      expect(
        abort.text,
        contains('headless drain'),
        reason: 'the abort names the escape the environment offers',
      );
    });

    test('NEW substantive output between cycles restarts the streak basis '
        '— a legitimate watch loop with changing log tails is never '
        'flagged', () {
      final guard = AntiPollLoopGuard();
      // Two unchanged cycles...
      final (c1, r1) = pollCycle(1, tail: 'build started\n');
      guard.acceptTurn(c1, results: r1);
      final (c2, r2) = pollCycle(2, tail: 'build started\n');
      guard.acceptTurn(c2, results: r2);
      expect(guard.streak, 2);

      // ...then the log MOVES: progress happened — the changed cycle
      // becomes the new baseline (streak 1), not a continuation.
      final (c3, r3) = pollCycle(3, tail: 'build started\ncompile ok\n');
      expect(guard.acceptTurn(c3, results: r3).action, PollGuardAction.none);
      expect(guard.streak, 1);

      // A watch loop whose output changes EVERY cycle keeps restarting
      // the basis and can never arm the notice.
      var tail = 'build started\ncompile ok\n';
      for (var n = 4; n <= 8; n++) {
        tail = '$tail\nstep $n done';
        final (message, results) = pollCycle(n, tail: tail);
        expect(
          guard.acceptTurn(message, results: results).action,
          PollGuardAction.none,
        );
        expect(guard.streak, 1);
      }

      // But a watch that goes QUIET for the baseline + 2 more cycles
      // (log stopped moving — the work settled) gets the notice: that is
      // exactly when the agent should end its turn and let the drain
      // wake it.
      final (c9, r9) = pollCycle(9, tail: tail);
      guard.acceptTurn(c9, results: r9);
      final (c10, r10) = pollCycle(10, tail: tail);
      final verdict = guard.acceptTurn(c10, results: r10);
      expect(verdict.action, PollGuardAction.injectNotice);
    });

    // gh-2495 rework (PRRT_kwDOTXdlLc7KTVpi, 💡): a poller that
    // ALTERNATES its read mix (status ↔ output) flips the shape key every
    // cycle, so the `shapeKey == _lastShape` comparison restarts the
    // streak at 1 forever and the guard never escalates. RED prediction:
    // the expect(injectNotice) FAILS — actual is `none` and `streak` is
    // 1 (under-detection), site: the shape-flip reset branch in
    // `acceptTurn` (poll_guard.dart:237). Fix: compare the incoming
    // cycle against a small ring of recent (shapeKey, signature) pairs.
    test('a poller that ALTERNATES status/output reads still advances: '
        'the ring matches any recent cycle, not only the previous one', () {
      final guard = AntiPollLoopGuard();
      PollGuardVerdict lastVerdict = const PollGuardVerdict.none();
      // Strict alternation, unchanged results: status, output, status,
      // output... each call carries a FRESH job id (id-agnostic shape)
      // and the read text never changes (nothing was learned). With a
      // size-2 ring the alternation advances on every cycle after the
      // first two distinct pairs land: the 4th cycle is the 3rd
      // consecutive cycle with no NEW (shape, signature) pair.
      for (var n = 1; n <= 4; n++) {
        final action = n.isOdd ? 'status' : 'output';
        final message = assistant([
          call('c1-\$n', 'bash', {'command': 'sleep 55; echo tick'}),
          call('c2-\$n', 'bash_job', {'action': action, 'id': 'sh-\$n'}),
        ]);
        final results = [
          result('c1-\$n', '(no output yet)'),
          result('c2-\$n', 'running', name: 'bash_job'),
        ];
        lastVerdict = guard.acceptTurn(message, results: results);
      }
      expect(guard.streak, 3, reason: 'alternation is still no new state');
      expect(lastVerdict.action, PollGuardAction.injectNotice);
    });

    test('a changed shape or a non-poll turn resets the streak', () {
      final guard = AntiPollLoopGuard();
      final (c1, r1) = pollCycle(1);
      guard.acceptTurn(c1, results: r1);
      final (c2, r2) = pollCycle(2);
      guard.acceptTurn(c2, results: r2);
      expect(guard.streak, 2);

      // A different poll mix (status instead of output) is a different
      // cycle kind — the streak restarts at 1.
      final statusTurn = assistant([
        call('c3', 'bash', {'command': 'sleep 55; echo tick'}),
        call('c4', 'bash_job', {'action': 'status'}),
      ]);
      final verdict = guard.acceptTurn(
        statusTurn,
        results: [
          result('c3', 'tick\n'),
          result('c4', 'sh-3 running', name: 'bash_job'),
        ],
      );
      expect(verdict.action, PollGuardAction.none);
      expect(guard.streak, 1);

      // Real work (a read call in the turn) resets fully.
      final work = assistant([
        call('c5', 'read', {'path': 'x'}),
      ]);
      guard.acceptTurn(work, results: [result('c5', 'contents')]);
      expect(guard.streak, 0);

      // A text answer (no tool calls) resets too.
      guard.acceptTurn(assistant([TextContent(text: 'all done')]));
      expect(guard.streak, 0);
    });

    test('a multi-call cycle with two bash_job reads of different jobs '
        'advances as ONE cycle (2+ items, not just the single-item path)', () {
      final guard = AntiPollLoopGuard();
      List<ToolResultMessage> results(int n) => [
        result('a-$n', 'tick\n'),
        result('b-$n', '(no output yet) sh-$n-a.log', name: 'bash_job'),
        result('c-$n', '(no output yet) sh-$n-b.log', name: 'bash_job'),
      ];
      for (var n = 1; n <= 3; n++) {
        final turn = assistant([
          call('a-$n', 'bash', {'command': 'sleep 55; echo tick'}),
          call('b-$n', 'bash_job', {'action': 'output', 'id': 'sh-$n-a'}),
          call('c-$n', 'bash_job', {'action': 'output', 'id': 'sh-$n-b'}),
        ]);
        final verdict = guard.acceptTurn(turn, results: results(n));
        expect(
          verdict.action,
          n == 3 ? PollGuardAction.injectNotice : PollGuardAction.none,
        );
      }
      expect(guard.streak, 3);
    });

    test('all-error results are transparent — no advance, no reset', () {
      final guard = AntiPollLoopGuard();
      final (c1, r1) = pollCycle(1);
      guard.acceptTurn(c1, results: r1);
      final (c2, r2) = pollCycle(2);
      guard.acceptTurn(c2, results: r2);
      expect(guard.streak, 2);

      // Every result errored: the tool-misuse breaker's jurisdiction —
      // the streak neither advances nor resets.
      final (c3, _) = pollCycle(3);
      final failed = [
        result('c3-x', 'Command exited with code 1', isError: true),
      ];
      expect(
        guard.acceptTurn(c3, results: failed).action,
        PollGuardAction.none,
      );
      expect(guard.streak, 2, reason: 'transparent turn');
    });

    test('resetStreak (steering arrived) clears the streak', () {
      final guard = AntiPollLoopGuard();
      final (c1, r1) = pollCycle(1);
      guard.acceptTurn(c1, results: r1);
      final (c2, r2) = pollCycle(2);
      guard.acceptTurn(c2, results: r2);
      guard.resetStreak();
      expect(guard.streak, 0);
      // And the notice flag: one fresh cycle starts from zero.
      final (c3, r3) = pollCycle(3);
      expect(guard.acceptTurn(c3, results: r3).action, PollGuardAction.none);
    });

    test('a non-positive notice threshold cannot construct the guard — '
        'the documented ≤ 0 disable is enforced at construction', () {
      expect(
        () => AntiPollLoopGuard(noticeThreshold: 0),
        throwsA(isA<AssertionError>()),
      );
      expect(
        () => AntiPollLoopGuard(noticeThreshold: -1),
        throwsA(isA<AssertionError>()),
      );
    });
  });
}
