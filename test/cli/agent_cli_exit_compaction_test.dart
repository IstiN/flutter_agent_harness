@TestOn('vm')
library;

/// gh-2507 — the end-of-run headless compaction (compact on exit): a
/// headless run whose raw history NEVER crossed the mid-run window
/// trigger still lands ONE compaction checkpoint after the drain, before
/// the session seals, so a cached factory session resumed for the next
/// leg starts with minimal cold-start tokens.
///
/// Pinned here:
/// - the floor — a trivial one-turn session stays untouched; a few
///   messages carrying one big tool result clear the token floor;
/// - the kill switch — `headless: compactOnExit: false` opts out (the
///   A/B knob for raw-resume-with-cache vs compacted-resume);
/// - the honest record — the pass appends its own hide record and the
///   exit notice is PERSISTED at the session leaf (an in-memory queue
///   would die with the process), naming the run-exit boundary;
/// - the resume simulation — the next headless run on the compacted
///   session starts with measurably fewer input tokens than on the raw
///   session, and the leg state (branch/PR/test verdicts) rides the
///   checkpoint summary without re-reading files;
/// - the cheap summarizer — with a separate smol role wired, the exit
///   digest rides the smol stream, never the main model;
/// - best-effort — a failed exit pass never fails a finished run.

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

// 131k window with the gh-241 fixture seam: the mid-run trigger sits at
// window − reserve (100) — never crossed by the ~12k-token fixture
// transcript, so the ONLY LM pass of the run is the exit pass.
const _window = 131072;

const _settings = CompactionSettings(
  enabled: true,
  reserveTokens: 100,
  keepRecentTokens: 100,
);

Model _model() => const Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _window,
  maxTokens: 4096,
);

const _measured = OverheadCalibration(1.0, measured: true);

const _sessionName = 'exit-compaction-target';

void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
    // The bulk of the raw history: a real `read` tool result (~48.6k
    // chars ≈ 12k estimated tokens) — big enough to clear the exit floor
    // (4096 transcript tokens), far below the mid-run trigger.
    env.writeFile('big.txt', List.filled(1080, 'x' * 45).join('\n'));
  });

  tearDown(() => io.close());

  AgentCli buildCli(
    FakeStreamFunction stream, {
    HeadlessConfig? headless,
    ModelRolesResolver? rolesResolver,
  }) => AgentCli(
    config: AgentCliConfig(
      systemPrompt: tinyPrompt,
      runtimeTools: tinyTools(const ['read', 'bash']),
      model: _model(),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: _sessionName,
      providerKind: 'openai-completions',
      compactionEngine: CompactionEngine.classic,
      compactionSettings: _settings,
      initialOverheadCalibration: _measured,
      headless: headless ?? const HeadlessConfig(),
      modelRolesResolver: rolesResolver,
    ),
    io: io,
    streamFunction: stream.call,
  );

  /// One turn delegating to `read big.txt` — the executed tool result
  /// carries the ~12k estimated tokens of raw history.
  List<AssistantMessageEvent> bigReadTurn() => toolTurn([
    const ToolCall(id: 't1', name: 'read', arguments: {'path': 'big.txt'}),
  ]);

  /// The scripted exit-pass summary: the leg's key facts the next leg
  /// must be able to name without re-reading files (gh-2507 AC2).
  List<AssistantMessageEvent> exitSummaryTurn() => textTurn(
    'checkpoint: original ask "count the words"; branch ai/gh-2507; '
    'PR #42 open; tests green',
  );

  Future<List<SessionRecord>> recordsOnDisk() async {
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final sessions = await repo.list(cwd: '/work');
    final opened = await repo.open(singles(sessions));
    return opened.getEntries();
  }

  int requestTokensOf(Context context) =>
      estimateContextTokens(context.messages).tokens +
      estimateRequestOverheadTokens(
        context.systemPrompt,
        context.tools ?? const [],
      );

  String requestTextOf(Context context) => [
    for (final message in context.messages)
      if (message is UserMessage) messageText(message),
  ].join('\n');

  test(
    'a run below the mid-run trigger still lands an end-of-run '
    'compaction checkpoint (gh-2507 AC1)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        3,
        reason:
            'the turn + the ONE bounded exit compaction call — '
            'no mid-run pass ever fired (the trigger was never crossed)',
      );
      final records = await recordsOnDisk();
      // The honest record: the exit pass appended its own hide record
      // (the classic compaction boundary) — not a silent rewrite.
      expect(records.where(isHideRecord), isNotEmpty);
      // The exit notice is PERSISTED at the session leaf and names the
      // run-exit boundary, so the next leg's first request carries it.
      final noticeTexts = [
        for (final record in records)
          if (record is MessageRecord)
            if (messageText(
              record.message,
            ).contains('records hidden at run exit'))
              messageText(record.message),
      ];
      expect(noticeTexts, hasLength(1));
      expect(noticeTexts.single, startsWith('<system-notice>'));
      // The fixture writes no working set, so the notice carries the fix
      // clause (a working set would pin the "pinned — continue" one).
      expect(noticeTexts.single, contains('no working set yet'));
    },
  );

  test(
    'a trivial one-turn session stays untouched (the floor, gh-2507 AC1)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([textTurn('done')]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('hi');

      expect(exitCode, 0);
      expect(
        stream.calls,
        1,
        reason:
            'the smol summarization call must not cost more than the '
            'cold-start it saves — no exit pass under the floor',
      );
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
      expect(
        records.whereType<MessageRecord>().map((r) => messageText(r.message)),
        everyElement(isNot(contains('at run exit'))),
      );
    },
  );

  test(
    'compactOnExit: false is the kill switch — no exit pass, no notice',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        headless: const HeadlessConfig(compactOnExit: false),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(stream.calls, 2, reason: 'the raw history rides to the seal');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
    },
  );

  test(
    'resume simulation: the next headless run on the compacted session '
    'starts with measurably fewer input tokens, and the leg state rides '
    'the summary (gh-2507 AC2)',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      Future<int> leg2FirstRequestTokens({
        required HeadlessConfig headless,
        required String expectedSummaryNeedle,
      }) async {
        final leg1 = FakeStreamFunction([
          bigReadTurn(),
          textTurn('task complete: all files counted'),
          exitSummaryTurn(),
        ]);
        await buildCli(leg1, headless: headless).runHeadless('count the words');
        final leg2 = FakeStreamFunction([textTurn('resumed and answered')]);
        await buildCli(
          leg2,
          headless: headless,
        ).runHeadless('continue the leg');
        expect(leg2.calls, 1);
        expect(
          requestTextOf(leg2.contexts.single),
          contains(expectedSummaryNeedle),
          reason: 'the checkpoint summary is in the resumed context',
        );
        expect(
          requestTextOf(leg2.contexts.single),
          contains('records hidden at run exit'),
          reason: 'the persisted exit notice rides the first request',
        );
        return requestTokensOf(leg2.contexts.single);
      }

      final compacted = await leg2FirstRequestTokens(
        headless: const HeadlessConfig(),
        expectedSummaryNeedle: 'tests green',
      );
      final raw = await leg2FirstRequestTokens(
        headless: const HeadlessConfig(compactOnExit: false),
        expectedSummaryNeedle: 'count the words',
      );

      expect(
        compacted,
        lessThan(raw),
        reason: 'the compacted resume measurably undercuts the raw resume',
      );
    },
  );

  test(
    'a lone huge prompt clears no floor — the assignment never folds',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([textTurn('answered the huge ask')]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('ask ' * 4000);

      expect(exitCode, 0);
      expect(
        stream.calls,
        1,
        reason:
            'the floor measures FOLDABLE history — everything before '
            'the newest real user turn — and there is nothing behind the '
            'assignment to fold',
      );
    },
  );

  test(
    'a failed exit pass never fails a finished run (best-effort)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      List<AssistantMessageEvent> errorTurn() {
        final failed = testAssistant(
          content: const [TextContent(text: 'provider exploded')],
          stopReason: StopReason.error,
          errorMessage: 'provider exploded',
        );
        return [
          StartEvent(partial: testAssistant()),
          DoneEvent(reason: StopReason.error, message: failed),
        ];
      }

      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        errorTurn(),
      ]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the turn finished; the exit pass is '
            'best-effort — a dead summarizer must not flip the verdict',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'with a separate smol role wired, the exit digest rides the smol '
    'stream — never the main model (gh-2507: the cheap summarizer)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final smolStream = FakeStreamFunction([exitSummaryTurn()]);
      final resolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: {
            smolModelRole: [
              const ModelRef(
                provider: 'anthropic',
                modelId: 'test-smol',
                contextWindow: 34000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => smolStream.call,
      );
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(stream, rolesResolver: resolver);

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason: 'the exit pass never touches the main stream',
      );
      expect(smolStream.calls, 1, reason: 'ONE bounded smol digest call');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isNotEmpty);
    },
  );
}

/// Single-session guard with a readable failure — the helper every test
/// reads the sealed file through.
SessionMetadata singles(List<SessionMetadata> sessions) {
  if (sessions.length != 1) {
    throw StateError('expected exactly one session, got ${sessions.length}');
  }
  return sessions.single;
}
