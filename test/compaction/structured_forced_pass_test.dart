// gh-2895 UT-3 (AC3) + E4: a FORCED structured run below the trigger
// (`/compact`, `compactOnHeadlessExit`) executes a real fold toward the
// keep-recent target instead of exiting with 0 passes (which used to fall
// through `_zeroPassIsRelief == false` into the lossy uncached classic
// compactor) — and an explicit nothing-foldable zero-pass outcome is a
// quiet relief, never a classic fallback.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/compaction/structured/engine.dart';
import 'package:flutter_agent_harness/src/compaction/structured/judge.dart';
import 'dart:convert';

import 'package:test/test.dart';

final _regex = RegExp(r'^\[(\d+)\]', multiLine: true);

final _model = Model(
  id: 'm1',
  api: 'openai-completions',
  provider: 'p',
  baseUrl: 'http://localhost:1',
  contextWindow: 800,
  maxTokens: 400,
);

AssistantMessage _assistant(String text) => AssistantMessage(
  content: [TextContent(text: text)],
  api: 'openai-completions',
  provider: 'p',
  model: 'm1',
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

ToolResultMessage _result(String callId, String text) => ToolResultMessage(
  toolCallId: callId,
  toolName: 'read',
  content: [TextContent(text: text)],
  isError: false,
  timestamp: DateTime.utc(2026),
);

/// Window 800, reserve 200 → trigger 600; keep-recent 200. A forced run
/// below the trigger must fold toward keepRecentTokens (+ overhead).
const _settings = CompactionSettings(
  enabled: true,
  reserveTokens: 200,
  keepRecentTokens: 200,
);

void main() {
  late JsonlSessionRepo repo;
  setUp(() {
    repo = JsonlSessionRepo(fs: MemoryFileSystem(), sessionsRoot: '/sessions');
  });

  /// User ask + [pairs] fat tool pairs + closing ask — sized so the
  /// basis sits BELOW the 600-token trigger but ABOVE the 200-token
  /// keep-recent target (the forced-fold window).
  Future<Session> sizedSession(int pairs, int payloadChars) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('fix the login crash'));
    for (var i = 0; i < pairs; i++) {
      await session.appendMessage(_assistant('step $i analysis'));
      await session.appendMessage(
        _result('c$i', 'payload $i ${'x' * payloadChars}'),
      );
    }
    await session.appendMessage(UserMessage.text('what was the exact error?'));
    return session;
  }

  AgentState stateFor(List<Message> messages) =>
      AgentState(model: _model, messages: messages);

  int basisOf(List<Message> messages) =>
      estimateRequestTokens(messages, systemPrompt: null, tools: const []);

  /// The judge picks every ledger line — the fold should have plenty to
  /// hide outside the protected tail.
  HideJudgeFn hideEverything() => (ledgerText, [token]) async {
    final seqs =
        _regex
            .allMatches(ledgerText)
            .map((m) => int.parse(m.group(1)!))
            .toList()
          ..sort();
    return jsonEncode(seqs);
  };

  group('forced structured run below the trigger (gh-2895 UT-3)', () {
    test(
      'executes a real fold (passCount >= 1), never a quiet zero-pass',
      () async {
        final session = await sizedSession(3, 300);
        final messages = await session.buildContextMessages();
        final basis = basisOf(messages);
        // The forced-fold window: below the 600 trigger, above the ~200
        // keep-recent target (this is exactly the /compact + exit-fold
        // shape from the live traces).
        expect(basis, greaterThan(200), reason: 'precondition: foldable');
        expect(
          basis,
          lessThanOrEqualTo(600),
          reason:
              'precondition: below '
              'trigger',
        );

        final passes = <StructuredCompactionPass>[];
        final compactor = StructuredCompactor(
          session: session,
          state: stateFor(messages),
          window: 800,
          settings: _settings,
          judge: hideEverything(),
          summarize: (request) async => SummarizationResult.success('summary'),
          checkpointPrompt: 'P',
          hooks: _PassRecorder(passes),
        );
        final ok = await compactor.run(force: true);

        expect(ok, isTrue);
        // THE fix: at least one structured pass executed (before the fix
        // both pass ladders gated on `before <= trigger` and exited with 0
        // passes, pushing AutoCompactorFactory into the classic fallback).
        expect(passes, isNotEmpty);
        expect(
          passes.any((p) => p.kind == 'hide' || p.kind == 'checkpoint'),
          isTrue,
        );
      },
    );

    test('zero foldable entries past the protected tail is a quiet no-op '
        '(E4)', () async {
      // A tiny 2-message session: everything lives inside the protected
      // tail — nothing foldable, 0 LLM calls, and the run still reports
      // relief (no classic fall-through).
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      await session.appendMessage(UserMessage.text('hello'));
      await session.appendMessage(_assistant('hi, done'));
      final messages = await session.buildContextMessages();

      var judgeCalls = 0;
      var summarizeCalls = 0;
      final passes = <StructuredCompactionPass>[];
      final compactor = StructuredCompactor(
        session: session,
        state: stateFor(messages),
        window: 800,
        settings: _settings,
        judge: (ledger, [token]) async {
          judgeCalls++;
          return '[]'; // no picks — nothing judged hideable
        },
        summarize: (request) async {
          summarizeCalls++;
          return SummarizationResult.success('unused');
        },
        checkpointPrompt: 'P',
        hooks: _PassRecorder(passes),
      );
      // The E4 scenario is USER-invoked (`/compact` on an
      // already-compacted session) — the nothing-foldable relief is
      // user-forced only (gh-1742's observation-forced belt keeps its
      // classic fall-through, pinned in subagent_window_registry AC5).
      final ok = await compactor.run(force: true, userForced: true);

      expect(ok, isTrue);
      expect(passes, isEmpty);
      expect(judgeCalls + summarizeCalls, 0);
      expect(compactor.exitReason, 'nothing foldable past protected tail');
    });
  });
}

final class _PassRecorder implements StructuredCompactorHooks {
  _PassRecorder(this.passes);
  final List<StructuredCompactionPass> passes;

  @override
  void onDelta(String delta) {}

  @override
  void onPass(StructuredCompactionPass pass) => passes.add(pass);
}
