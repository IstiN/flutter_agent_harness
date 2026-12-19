/// Compaction report block (issue #276, AC1): the block renders the REAL
/// compaction pass outcome — exact before/after token numbers, the engine
/// (smol/main role) that did the summarizing (review major 3), records
/// hidden vs summarized — and a manual `/compact` that has nothing to do
/// prints a clean note instead of faking a compaction. The report is a UI
/// block: it must never leak into the model context (issue #276 AC5).
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

void main() {
  group('formatCompactionReport: gh-1636 one-line default', () {
    final checkpointPass = AutoCompactorPass(
      pass: 2,
      tokensBefore: 105866,
      tokensAfter: 59496,
      fallback: 'smol',
      ok: true,
      summary:
          '## Goal\n- long internal checkpoint notes\n'
          'hidden segments (compact_expand reopens any id)',
      hiddenRecords: 42,
      summarizedMessages: 17,
    );

    test('the auto report is the single marker line by default', () {
      expect(formatCompactionReport(checkpointPass, auto: true), [
        'auto-compacted · smol · pass 2: 105866 → 59496 tokens '
            '(46370 freed · 44%)',
      ]);
    });

    test('the manual header rides the same one-liner', () {
      expect(formatCompactionReport(checkpointPass, auto: false), [
        'compacted · smol · pass 2: 105866 → 59496 tokens '
            '(46370 freed · 44%)',
      ]);
    });

    test('details: true keeps the full block (records + fenced summary)', () {
      expect(
        formatCompactionReport(checkpointPass, auto: true, details: true),
        [
          'auto-compacted · smol · pass 2',
          'tokens: 105866 → 59496 (46370 freed · 44%)',
          'records: 42 hidden · 17 summarized',
          'summary:',
          '```',
          '## Goal\n- long internal checkpoint notes\n'
              'hidden segments (compact_expand reopens any id)',
          '```',
        ],
      );
    });

    test('the one-liner never carries the checkpoint text', () {
      final line = formatCompactionReport(checkpointPass, auto: true).join();
      expect(line, isNot(contains('checkpoint notes')));
      expect(line, isNot(contains('records:')));
      expect(line, isNot(contains('```')));
    });
  });

  group('formatCompactionReport (UT-report)', () {
    test('renders exact numbers, the engine, and the record counts', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 210925,
        tokensAfter: 45123,
        fallback: 'smol',
        ok: true,
        summary: '## Decisions\n- ship it',
        hiddenRecords: 42,
        summarizedMessages: 17,
      );
      expect(formatCompactionReport(pass, auto: false, details: true), [
        'compacted · smol',
        'tokens: 210925 → 45123 (165802 freed · 79%)',
        'records: 42 hidden · 17 summarized',
        'summary:',
        '```',
        '## Decisions\n- ship it',
        '```',
      ]);
    });

    test('the auto header and pass number ride the same line', () {
      final pass = AutoCompactorPass(
        pass: 2,
        tokensBefore: 40000,
        tokensAfter: 20000,
        fallback: 'main',
        ok: true,
        summary: 's',
      );
      final lines = formatCompactionReport(pass, auto: true, details: true);
      expect(lines.first, 'auto-compacted · main · pass 2');
      // Zero before-count cannot divide: 0%.
      expect(lines[1], 'tokens: 40000 → 20000 (20000 freed · 50%)');
    });

    test('a pass without an engine names nothing instead of lying', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 1000,
        tokensAfter: 100,
        fallback: null,
        ok: true,
        summary: 's',
      );
      expect(
        formatCompactionReport(pass, auto: true).first,
        startsWith('auto-compacted:'),
      );
    });

    test('an empty summary omits the block entirely (issue #578)', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 1000,
        tokensAfter: 100,
        fallback: 'smol',
        ok: true,
      );
      final report = formatCompactionReport(
        pass,
        auto: false,
        details: true,
      ).join('\n');
      expect(report, isNot(contains('summary:')));
      expect(report, isNot(contains('```')));
    });

    test('a restamp that grew the transcript clamps to 0 freed', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 8451,
        tokensAfter: 8481,
        fallback: 'main=test-provider/test-model',
        ok: true,
        summary: 's',
      );
      expect(
        formatCompactionReport(pass, auto: false).single,
        contains('8451 → 8481 tokens (0 freed · 0%)'),
      );
    });

    test('a local-trim pass names its in-memory drop (issue #673 AC3)', () {
      // The incident line — "80% freed / records: 0 hidden · 0
      // summarized" — cannot describe a real compaction: the local-trim
      // valve frees tokens by dropping LIVE messages without hiding
      // session records or folding a summary. The report must say where
      // the tokens went.
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 200056,
        tokensAfter: 40977,
        fallback: 'local-trim',
        ok: true,
        droppedMessages: 312,
      );
      expect(formatCompactionReport(pass, auto: true, details: true), [
        'auto-compacted · local-trim',
        'tokens: 200056 → 40977 (159079 freed · 80%)',
        'records: 312 dropped (in-memory) · 0 hidden · 0 summarized',
      ]);
    });
    test('a summarizer pass keeps the hidden/summarized-only line', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 1000,
        tokensAfter: 100,
        fallback: 'smol',
        ok: true,
        summary: 's',
        hiddenRecords: 4,
        summarizedMessages: 2,
      );
      expect(
        formatCompactionReport(pass, auto: false, details: true)[2],
        'records: 4 hidden · 2 summarized',
      );
    });
  });

  group('formatCompactionReport: gh-2097 basis flip', () {
    test(
      'an upward basis jump renders as an explicit re-read, not 0 freed',
      () {
        // The incident line: a stale pre-run basis, then the post-append
        // re-read lands ~170k above it — "0 freed · 0%" read the FIRST
        // honest measurement as a regression.
        final pass = AutoCompactorPass(
          pass: 1,
          tokensBefore: 1234,
          tokensAfter: 171234,
          fallback: 'structured·hide-fallback',
          ok: true,
          hiddenRecords: 12,
          basisReadTokens: 170000,
        );
        expect(formatCompactionReport(pass, auto: true), [
          'auto-compacted · structured·hide-fallback: '
              '1234 → 171234 tokens (basis re-read: +170k)',
        ]);
      },
    );

    test('details: true renders the flip on the tokens line', () {
      final pass = AutoCompactorPass(
        pass: 2,
        tokensBefore: 59496,
        tokensAfter: 229496,
        fallback: 'structured·ckpt',
        ok: true,
        summarizedMessages: 9,
        basisReadTokens: 170000,
      );
      final lines = formatCompactionReport(pass, auto: false, details: true);
      expect(lines.first, 'compacted · structured·ckpt · pass 2');
      expect(lines[1], 'tokens: 59496 → 229496 (basis re-read: +170k)');
      expect(lines.join(), isNot(contains('freed')));
    });

    test('a negative flip renders its sign without a glued plus', () {
      // gh-2803: the anchor-loss drop (a fold append reset the usage
      // anchors; the re-read re-derived the after-count unanchored) is a
      // DOWNWARD basis switch — the note renders the sign itself rather
      // than prefixing `+` onto the formatted minus.
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 373648,
        // A restamped after-count slightly above the before-count: the
        // clamp zeroes `freed`, so the note alone carries the line.
        tokensAfter: 373653,
        fallback: 'structured·hide-fallback',
        ok: true,
        hiddenRecords: 2,
        basisReadTokens: -215,
      );
      expect(
        formatCompactionReport(pass, auto: true).single,
        contains('(basis re-read: -215)'),
      );
      expect(
        formatCompactionReport(pass, auto: true).single,
        isNot(contains('+-')),
      );
    });

    test('a flip pass that also freed tokens shows both facts', () {
      // gh-2803: the receipt pair is same-basis, so the honest relief and
      // the basis switch render together.
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 373648,
        tokensAfter: 372633,
        fallback: 'structured·hide-fallback',
        ok: true,
        hiddenRecords: 2,
        basisReadTokens: -1015,
      );
      expect(
        formatCompactionReport(pass, auto: true).single,
        contains('(1015 freed · 0% · basis re-read: -1k)'),
      );
    });

    test('a small restamp with no flip metadata keeps the 0 freed clamp', () {
      // The classic engine's restamp jitter (a slightly larger
      // after-count) carries NO basisReadTokens — its rendering is
      // unchanged.
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 8451,
        tokensAfter: 8481,
        fallback: 'main=test-provider/test-model',
        ok: true,
        summary: 's',
      );
      expect(
        formatCompactionReport(pass, auto: false).single,
        contains('8451 → 8481 tokens (0 freed · 0%)'),
      );
    });
  });

  group('formatCompactionReport: gh-2101 pass metrics', () {
    final metered = CompactionUsageTotals(
      calls: 2,
      inputTokens: 6000,
      outputTokens: 700,
      cacheReadTokens: 45000,
      cacheWriteTokens: 700,
      costUsd: 0.0412,
    );

    test('the one-liner carries the duration', () {
      final pass = AutoCompactorPass(
        pass: 2,
        tokensBefore: 105866,
        tokensAfter: 59496,
        fallback: 'structured·ckpt',
        ok: true,
        durationMs: 18234,
      );
      expect(formatCompactionReport(pass, auto: true), [
        'auto-compacted · structured·ckpt · pass 2: 105866 → 59496 tokens '
            '(46370 freed · 44%) · 18.2s',
      ]);
    });

    test('a pass without duration renders byte-identical (legacy)', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 8451,
        tokensAfter: 8481,
        fallback: 'main=test-provider/test-model',
        ok: true,
        summary: 's',
      );
      expect(
        formatCompactionReport(pass, auto: false).single,
        'compacted · main=test-provider/test-model: '
        '8451 → 8481 tokens (0 freed · 0%)',
      );
    });

    test('details render the llm line: calls, duration, cost, cache hit', () {
      final pass = AutoCompactorPass(
        pass: 3,
        tokensBefore: 105866,
        tokensAfter: 59496,
        fallback: 'structured·ckpt',
        ok: true,
        summarizedMessages: 9,
        durationMs: 18234,
        usage: metered,
      );
      final lines = formatCompactionReport(pass, auto: true, details: true);
      expect(
        lines[2],
        'llm: 2 calls · 18.2s · \$0.0412 · cache 87% (45k/51.7k tok)',
      );
    });

    test('zero-cost usage keeps the llm line without a cost part', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 105866,
        tokensAfter: 59496,
        fallback: 'structured·hide',
        ok: true,
        hiddenRecords: 4,
        durationMs: 900,
        usage: CompactionUsageTotals(
          calls: 1,
          inputTokens: 6000,
          outputTokens: 300,
          cacheReadTokens: 0,
          cacheWriteTokens: 0,
          costUsd: 0,
        ),
      );
      final lines = formatCompactionReport(pass, auto: true, details: true);
      expect(lines[2], 'llm: 1 call · 0.9s · cache 0% (0/6k tok)');
    });

    test('a zero-cache-call pass renders no llm line', () {
      final pass = AutoCompactorPass(
        pass: 1,
        tokensBefore: 105866,
        tokensAfter: 59496,
        fallback: 'structured·hide-lru',
        ok: true,
        hiddenRecords: 4,
        durationMs: 3,
      );
      final lines = formatCompactionReport(pass, auto: true, details: true);
      expect(lines.join(), isNot(contains('llm:')));
    });

    test('the one-liner never carries the usage breakdown', () {
      final pass = AutoCompactorPass(
        pass: 2,
        tokensBefore: 105866,
        tokensAfter: 59496,
        fallback: 'structured·ckpt',
        ok: true,
        durationMs: 18234,
        usage: metered,
      );
      final line = formatCompactionReport(pass, auto: true).single;
      expect(line, contains('18.2s'));
      expect(line, isNot(contains('cache')));
      expect(line, isNot(contains(r'$')));
    });
  });

  group('manual /compact (UT-report)', () {
    late MemoryExecutionEnv env;
    late FakeCliIO io;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      io = FakeCliIO();
    });

    AgentCli cliFor(StreamFunction streamFunction, {Model? model}) => AgentCli(
      config: AgentCliConfig(
        model: model ?? testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        skillsAccess: SkillsAccess.granted,
        // The structured default (issue #287) gates every pass on the
        // same threshold the auto guard uses, so a manual /compact on a
        // small transcript is a no-op there. The report block under test
        // is the classic engine's — pin it (the documented rollback).
        compactionEngine: CompactionEngine.classic,
      ),
      io: io,
      streamFunction: streamFunction,
    );

    test(
      'an empty session prints the clean note, never a fake block',
      () async {
        final fake = FakeStreamFunction([textTurn('unused')]);
        final cli = cliFor(fake.call);
        final run = cli.run();
        io.sendLine('/compact');
        await io.out.waitUntilContains('nothing to compact');
        io.sendLine('/exit');
        await run;

        final output = io.out.toString();
        expect(output, isNot(contains('● compacted')));
        expect(output, isNot(contains('● auto-compacted')));
        expect(fake.calls, 0); // no summarizer turn behind the note
        final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
        final sessions = await repo.list(cwd: '/work');
        expect(sessions, isEmpty); // untouched session leaves nothing behind
      },
    );

    test(
      'manual /compact renders the block with the real numbers and engine',
      () async {
        final fake = FakeStreamFunction([
          // A big answer crosses the noise floor: the freed delta must be
          // real, not estimator jitter.
          textTurn('a' * 20000),
          textTurn('SUMMARY TEXT'),
          textTurn('after'),
        ]);
        final cli = cliFor(fake.call);
        final run = cli.run();

        io.sendLine('q');
        await waitForIt(() => fake.calls == 1 && !cli.isBusy);
        io.sendLine('/compact');
        await io.out.waitUntilContains('● compacted');
        io.sendLine('/exit');
        await run;

        final output = io.out.toString();
        // The engine line names the role that summarized (review major
        // 3): role=model, as the compactor labels its attempts.
        final header = RegExp(
          r'● compacted · (smol|main)=\S+',
        ).firstMatch(output);
        expect(header, isNotNull, reason: output);
        // Before → after with a REAL freed delta, self-consistent.
        final numbers = RegExp(
          r'tokens: (\d+) → (\d+) \((\d+) freed · (\d+)%\)',
        ).firstMatch(output);
        expect(numbers, isNotNull, reason: output);
        final before = int.parse(numbers!.group(1)!);
        final after = int.parse(numbers.group(2)!);
        final freed = int.parse(numbers.group(3)!);
        // The freed delta is the before/after pair, clamped at 0 for
        // estimator noise — exactly the pass event's numbers.
        expect(freed, before > after ? before - after : 0);
        expect(
          output,
          contains(RegExp(r'records: \d+ hidden · \d+ summarized')),
        );
        // The full summary is copyable out of the fenced block.
        expect(output, contains('```\nSUMMARY TEXT\n```'));
      },
    );

    test('the report never leaks into the model context (REG-leak)', () async {
      final fake = FakeStreamFunction([
        textTurn('answer'),
        textTurn('SUMMARY TEXT'),
        textTurn('after'),
      ]);
      final cli = cliFor(fake.call);
      final run = cli.run();

      io.sendLine('q');
      await waitForIt(() => fake.calls == 1 && !cli.isBusy);
      io.sendLine('/compact');
      await io.out.waitUntilContains('● compacted');
      io.sendLine('next');
      await waitForIt(() => fake.calls == 3 && !cli.isBusy);
      io.sendLine('/exit');
      await run;

      // The turn AFTER the compaction is what the model actually sees:
      // the projected summary is there, the UI block is not.
      final messages = fake.contexts[2].messages;
      final serialized = messages
          .map((m) => m.toJson().toString())
          .join('\n---\n');
      expect(serialized, contains('<summary>'));
      expect(serialized, contains('SUMMARY TEXT'));
      expect(serialized, isNot(contains('● compacted')));
      expect(serialized, isNot(contains('tokens: ')));
      expect(serialized, isNot(contains('records: ')));
    });
  });

  group('formatCompactionReport: GOAL #2394 hand-over pass (AC14)', () {
    final handOverPass = AutoCompactorPass(
      pass: 1,
      tokensBefore: 120,
      tokensAfter: 640,
      fallback: 'structured·hand-over',
      ok: true,
      summary: '## Open User Requests\n- none',
      hiddenRecords: 2,
      summarizedMessages: 4,
      handOver: const HandOverPassMetrics(
        bucket: 'warm',
        calls: 1,
        nudges: 0,
        budgetRetries: 0,
        hideList: '1 snapped',
        transfer: 'text',
      ),
    );

    test('details: true carries the hand-over metrics line', () {
      final lines = formatCompactionReport(
        handOverPass,
        auto: true,
        details: true,
      );
      expect(lines.first, 'auto-compacted · structured·hand-over');
      expect(
        lines,
        contains(
          'hand-over: merged · bucket warm · calls 1 · '
          'hide list 1 snapped · nudges 0 · budget retries 0 · transfer text',
        ),
      );
    });

    test('the default report stays the single marker line', () {
      final lines = formatCompactionReport(handOverPass, auto: true);
      expect(lines, hasLength(1));
      expect(
        lines.single,
        startsWith('auto-compacted · structured·hand-over: 120 → 640'),
      );
    });
  });

  group('isNoOpCompactionPass: gh-2759 receipt truth (UT-05)', () {
    AutoCompactorPass pass({
      int before = 100,
      int after = 100,
      String? fallback,
      bool ok = true,
      int hidden = 0,
      int summarized = 0,
    }) => AutoCompactorPass(
      pass: 1,
      tokensBefore: before,
      tokensAfter: after,
      fallback: fallback,
      ok: ok,
      hiddenRecords: hidden,
      summarizedMessages: summarized,
    );

    test('a durable checkpoint is never a no-op — even flat, hidden-less, '
        'summary-less (the incident receipt)', () async {
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·ckpt')),
        isFalse,
        reason:
            'AC2: a persisted compact_checkpoint is a real state '
            'change even when the stale basis kept the estimate flat',
      );
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·ckpt-escalation')),
        isFalse,
      );
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·hand-over')),
        isFalse,
      );
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·hide', hidden: 0)),
        isFalse,
        reason: 'an ok structured hide appended state',
      );
    });

    test('flat zeros stay quiet for passes that appended nothing', () async {
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·hide-lru')),
        isFalse,
        reason: 'hide-lru appended evictions',
      );
      expect(
        isNoOpCompactionPass(pass(fallback: 'structured·skipped-judge-latch')),
        isTrue,
        reason:
            'a designed skip appended nothing — flat zeros are '
            'honest',
      );
      expect(isNoOpCompactionPass(pass(fallback: 'smol')), isTrue);
      expect(isNoOpCompactionPass(pass(fallback: null)), isTrue);
    });

    test('real work never reads as a no-op', () async {
      expect(
        isNoOpCompactionPass(pass(fallback: 'smol', after: 40, summarized: 5)),
        isFalse,
      );
      expect(
        isNoOpCompactionPass(pass(fallback: 'smol', after: 40, hidden: 3)),
        isFalse,
      );
      // A failure is reported as a failure, never as a no-op.
      expect(isNoOpCompactionPass(pass(ok: false)), isFalse);
    });
  });
}
