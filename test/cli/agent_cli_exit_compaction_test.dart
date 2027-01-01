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

// gh-2892 REG-1: the whole legacy suite exercises TINY synthetic
// transcripts (≈12k tokens against a 131k window — 9% fill), which the
// new window-ratio floor would rightly skip. Every legacy shape here
// pins ratio 0.0 (the ticket-sanctioned legacy restore) so the gh-2507
// assertions keep byte-identical meaning; the ratio gate itself is
// pinned by the dedicated gh-2892 tests below, which pass the default
// explicitly.
const _legacy = HeadlessConfig(compactOnExitMinWindowRatio: 0.0);

Model _model() => const Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _window,
  maxTokens: 4096,
);

// gh-2892 AC2's live-stall shape: the glm-class 700k window the pr_review
// legs ride. 136k foldable tokens = 19.4% (< 20% — skip); 160k = 22.8%
// (≥ 20% — fold).
const _wideWindow = 700000;

Model _wideModel() => const Model(
  id: 'test-model-wide',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _wideWindow,
  maxTokens: 4096,
);

const _settings = CompactionSettings(
  enabled: true,
  reserveTokens: 100,
  keepRecentTokens: 100,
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
    // gh-2892 AC2 fixtures on the 700k window: the `read` tool caps a
    // single result at ~50KB (≈ 12k estimated tokens), so the 136k/160k
    // transcripts stack N reads (10 ≈ 121k — below the 140k floor; 13 ≈
    // 158k — above it).
    for (var i = 1; i <= 13; i++) {
      env.writeFile('wide$i.txt', List.filled(1080, 'w' * 45).join('\n'));
    }
  });

  tearDown(() => io.close());

  AgentCli buildCli(
    FakeStreamFunction stream, {
    HeadlessConfig? headless,
    ModelRolesResolver? rolesResolver,
    String? homeDir,
    Model? model,
    String? sessionName = _sessionName,
    CompactionEngine compactionEngine = CompactionEngine.classic,
  }) => AgentCli(
    config: AgentCliConfig(
      systemPrompt: tinyPrompt,
      runtimeTools: tinyTools(const ['read', 'bash']),
      model: model ?? _model(),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: sessionName,
      providerKind: 'openai-completions',
      compactionEngine: compactionEngine,
      compactionSettings: _settings,
      initialOverheadCalibration: _measured,
      headless: headless ?? _legacy,
      modelRolesResolver: rolesResolver,
      homeDir: homeDir,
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
        headless: _legacy,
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
    'the exit-pass snapshot read failing never flips a finished run '
    '(best-effort covers the session I/O around the pass)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final repo = _FaultRepo(
        JsonlSessionRepo(fs: env, sessionsRoot: '/sessions'),
      );
      // Arm while the 'task complete' turn streams: its request build
      // has already read entries; the next getEntries is the exit
      // pass's own snapshot.
      final stream = _HookedStream(
        [
          bigReadTurn(),
          textTurn('task complete: all files counted'),
          exitSummaryTurn(),
        ],
        (callIndex) {
          if (callIndex == 1) repo.faults.failSnapshotRead = true;
        },
      );
      final cli = buildCli(stream);
      cli.repoForTest = repo;

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the getEntries() snapshot sits before the compaction call '
            'but inside the same best-effort guard — a finished run '
            'keeps its verdict (gh-1589 semantics)',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'the persisted exit notice failing to write never flips a finished '
    'run (best-effort covers the post-hide notice persist)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(stream);
      cli.repoForTest = _FaultRepo(
        JsonlSessionRepo(fs: env, sessionsRoot: '/sessions'),
        failNoticePersist: true,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the notice persist is a session append AFTER the guarded '
            'pass — under a full disk it must stay one dim line, not '
            'exit 1 on a successful run',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'a session dropped before the exit pass still names its skip on the '
    'diagnostic log — the no-session reason reaches the A/B log',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      AgentCli? cliRef;
      // Swap the session out while the last turn streams: its request
      // build already ran, and the exit pass then gates on
      // `hasSession: false`.
      final stream = _HookedStream(
        [bigReadTurn(), textTurn('task complete: all files counted')],
        (callIndex) {
          if (callIndex == 1) cliRef?.sessionForTest = null;
        },
      );
      final cli = buildCli(stream, homeDir: '/home');
      cliRef = cli;

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      final log =
          (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ?? '';
      expect(
        log,
        contains('exit-compaction skipped'),
        reason:
            'every skip names itself on the diagnostic log — the line '
            'the A/B measurement reads — including the null-session bail',
      );
      expect(log, contains('no session'));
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

  // ── gh-2892: the window-ratio floor, the session-reuse intent and the
  // bounded exit budget. RED prediction (behavioral, recorded in
  // outputs/gh-2892/rca.md before any production change): the ratio-floor
  // test below fails at the exit-pass gate site with stream.calls == 3
  // where the mandated behavior is 2 — the gate did not exist.

  /// One turn reading [count] wide fixtures — the executed tool results
  /// carry ~12k estimated tokens each as raw foldable history.
  List<AssistantMessageEvent> wideReadTurn(int count) => toolTurn([
    for (var i = 1; i <= count; i++)
      ToolCall(id: 't-wide$i', name: 'read', arguments: {'path': 'wide$i.txt'}),
  ]);

  test(
    'a low-fill named session skips the exit pass — the window ratio '
    'floor (gh-2892 AC2: 136k/700k = 19.4% < 20%)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        wideReadTurn(10),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        model: _wideModel(),
        // Explicitly the DEFAULT config: the ratio gate must hold at
        // default settings, with no knob pinning.
        headless: const HeadlessConfig(),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason:
            'the turn + the reply only — folding 19% of a 700k window '
            'spends 40s-180s of uncached summarization to shrink a '
            'session the next leg resumes cheaper raw (prompt-cached)',
      );
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
      expect([
        for (final record in records)
          if (record is MessageRecord) messageText(record.message),
      ], everyElement(isNot(contains('records hidden at run exit'))));
    },
  );

  test(
    'the same session folds when it clears the ratio floor '
    '(gh-2892 AC2: 160k/700k = 22.8% >= 20%)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        wideReadTurn(13),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(
        stream,
        model: _wideModel(),
        headless: const HeadlessConfig(),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(stream.calls, 3, reason: 'the exit pass fires above the floor');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isNotEmpty);
    },
  );

  test(
    'a low-fill named session with MANY SEQUENTIAL turns skips — the '
    'ratio floor is token-only (review PRRT_…uNM: 9 sequential tool '
    'rounds ≈ 20 foldable messages > 16 must not clear the floor)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      // RED prediction: the exit pass RUNS today — the legacy gh-2507
      // message dimension (messageCount > 16) clears the floor inside
      // compactOnExitFloorReached even though ≈108k/700k = 15.4% sits
      // far below the 140k ratio floor — exactly the real review-leg
      // shape (20–30 mostly-sequential tool calls) the ticket names.
      final turns = [
        for (var i = 1; i <= 9; i++)
          toolTurn([
            ToolCall(
              id: 't-seq$i',
              name: 'read',
              arguments: {'path': 'wide$i.txt'},
            ),
          ]),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ];
      final stream = FakeStreamFunction(turns);
      final cli = buildCli(
        stream,
        model: _wideModel(),
        headless: const HeadlessConfig(),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        // 9 sequential read rounds + the final reply ONLY — the exit
        // pass must not spend a single summarizer call (the scripted
        // exitSummaryTurn stays unconsumed when the gate skips).
        10,
        reason:
            '9 sequential read rounds + the reply only — the ~16% fill '
            'skips the exit pass no matter how many small turns it took',
      );
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
    },
  );

  test(
    'ratio 0.0 restores the legacy flat floor on the wide window '
    '(gh-2892 AC2: byte-identical legacy behavior)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        wideReadTurn(10),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(
        stream,
        model: _wideModel(),
        headless: const HeadlessConfig(compactOnExitMinWindowRatio: 0.0),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        3,
        reason: '12k tokens > the flat 4096 floor — the legacy pass fires',
      );
    },
  );

  test(
    'an unnamed one-shot print run skips the exit pass — session-reuse '
    'intent (gh-2892 AC1: no --session/--resume on argv)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        sessionName: null,
        homeDir: '/home',
        headless: const HeadlessConfig(),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason: 'a throwaway session nobody can resume by name never folds',
      );
      final log =
          (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ?? '';
      expect(log, contains('exit-compaction skipped'));
      expect(log, contains('ephemeral print run'));
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
    },
  );

  test(
    'an explicit always-force compacts even an unnamed print run '
    '(gh-2892: --compact-on-exit / FA_COMPACT_ON_EXIT=1 mode)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(
        stream,
        sessionName: null,
        headless: const HeadlessConfig(
          compactOnExitAlways: true,
          // The tiny synthetic transcript sits below the default ratio
          // floor — the force test isolates the session-intent gate, so
          // the legacy floor keeps it eligible.
          compactOnExitMinWindowRatio: 0.0,
        ),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(stream.calls, 3, reason: 'the explicit force wins');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isNotEmpty);
    },
  );

  test(
    'a stalled exit summarizer is cancelled at the configured budget — '
    'raw session, verdict untouched (gh-2892 AC4/IT-2)',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final stream = _HangingSmolStream([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        rolesResolver: _hangingSmolResolver(stream),
        // The tiny synthetic transcript sits below the default ratio
        // floor — this test isolates the BUDGET gate (AC4), so the
        // legacy floor keeps the pass eligible (the ratio gate itself is
        // pinned by the AC2 tests above).
        headless: const HeadlessConfig(
          compactOnExitTimeoutSeconds: 1,
          compactOnExitMinWindowRatio: 0.0,
        ),
      );

      final watch = Stopwatch()..start();
      final exitCode = await cli.runHeadless('count the words');
      watch.stop();
      expect(exitCode, 0, reason: 'the finished run keeps its verdict');
      expect(
        watch.elapsed,
        lessThan(const Duration(seconds: 30)),
        reason:
            'the 1s exit budget bounds the pass — a hung summarizer '
            'never stalls the exit for the mid-run 300s',
      );
      expect(
        stream.cancelledTokens,
        isNotEmpty,
        reason: 'the deadline cancels the child cancel token',
      );
      final records = await recordsOnDisk();
      expect(
        records.where(isHideRecord),
        isEmpty,
        reason: 'no partial checkpoint lands past the deadline',
      );
      expect([
        for (final record in records)
          if (record is MessageRecord) messageText(record.message),
      ], everyElement(isNot(contains('records hidden at run exit'))));
      expect(
        io.out.toString(),
        contains('exit compaction'),
        reason: 'one dim diagnostic line names the bounded failure',
      );
    },
  );

  /// A VALID hand-over reply (the `## Open User Requests` heading is
  /// graded — a missing heading buys ONE corrective retry): the transfer
  /// text rides after the `## Hand-over` heading.
  List<AssistantMessageEvent> handOverSummaryTurn() => textTurn(
    '## Open User Requests\n- none open\n## Hand-over\n'
    'checkpoint: original ask "count the words"; branch ai/gh-2507; '
    'PR #42 open; tests green',
  );

  test(
    'structured engine + no smol role: the exit fold rides the warm-cache '
    'merged hand-over — ONE call replaying the S0 prefix (gh-2895 AC4)',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        handOverSummaryTurn(),
      ]);
      final cli = buildCli(
        stream,
        compactionEngine: CompactionEngine.structured,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        3,
        reason:
            'the turn + the ONE bounded exit fold — the merged '
            'hand-over rides the main stream (the session model) over '
            'the S0 prefix',
      );
      final exitCall = stream.contexts.last;
      // The merged hand-over REPLAYS the S0 prefix (the original
      // assignment and its tool result ride as history) and appends the
      // hand-over instruction — never the flat serialized digest prompt
      // of the standalone path (1 message, 0 cache hits).
      expect(
        exitCall.messages.map(messageText).join('\n'),
        contains('count the words'),
        reason: 'the S0 prefix rides the request (cache-warm)',
      );
      expect(exitCall.messages.length, greaterThan(1));
      expect(
        messageText(exitCall.messages.last),
        isNot(contains('[User]:')),
        reason: 'no serialized-conversation digest prompt',
      );
    },
  );

  test(
    'structured engine + a DISTINCT smol role: the exit digest still '
    'rides the smol stream standalone (gh-2895 AC4, mode table row 3)',
    timeout: const Timeout(Duration(seconds: 180)),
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
      final cli = buildCli(
        stream,
        compactionEngine: CompactionEngine.structured,
        rolesResolver: resolver,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason: 'the exit pass never touches the main stream',
      );
      expect(smolStream.calls, 1, reason: 'ONE bounded smol digest call');
      // Standalone digest shape: ONE flat serialized prompt on smol.
      expect(smolStream.contexts.single.messages, hasLength(1));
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

/// gh-2892 IT-2: the smol summarizer endpoint that accepts and never
/// answers. The first [turns] calls replay normally (the run's own
/// turns); every later call — the exit pass's digest request — pushes
/// NOTHING and never ends, until the cancellation the deadline fires
/// reaches its cancel token. Records every token it was handed so the
/// test can assert the child-token cancellation actually arrived.
final class _HangingSmolStream extends FakeStreamFunction {
  _HangingSmolStream(super.turns);

  final cancelledTokens = <CancelToken>[];

  @override
  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    // Serve the scripted turns FIFO; hang ONLY once the script is
    // exhausted (the smol digest request arrives after the run's own
    // turns are all served). `turns` shrinks as super.call serves it, so
    // a calls-vs-length comparison goes false one turn early.
    if (turns.isNotEmpty) {
      return super.call(model, context, cancelToken: cancelToken);
    }
    final stream = AssistantMessageEventStream();
    if (cancelToken != null) {
      cancelledTokens.add(cancelToken);
      unawaited(
        cancelToken.onCancel.then((_) {
          // The honest cancellation shape: the request aborts, the
          // stream closes without a digest.
          stream.end();
        }),
      );
    }
    return stream;
  }
}

/// Wires [_HangingSmolStream] as the smol role's stream (the digest rides
/// smol when the role exists — gh-2507's cheap-summarizer rule).
ModelRolesResolver _hangingSmolResolver(_HangingSmolStream stream) =>
    ModelRolesResolver(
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
      streamFactory: (kind, apiKey) => stream.call,
    );

/// The exit-pass fault switches (the review-thread regression seam): the
/// snapshot read ([SessionStorage.getEntries]) the pass takes before its
/// compaction call. The stream arms it mid-run — a shared mutable switch
/// is deterministic here because the arm lands while a scripted turn
/// streams: every request build has already read its entries (a request
/// build precedes its stream call), so arming during the turn BEFORE the
/// exit pass puts the fault live for the pass's own snapshot and nothing
/// earlier (arming any later lands inside the guarded compaction pass).
final class _ExitFaults {
  var failSnapshotRead = false;
}

/// A [FakeStreamFunction] that reports every call index before serving
/// the scripted turn — each test arms its fault at the exact turn it
/// names.
final class _HookedStream extends FakeStreamFunction {
  _HookedStream(super.turns, this._onCall);

  final void Function(int callIndex) _onCall;

  @override
  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    _onCall(calls);
    return super.call(model, context, cancelToken: cancelToken);
  }
}

/// The storage fault seam: forwards everything to [inner] except the two
/// exit-pass failures the review thread pins — the snapshot read (armed
/// via [_ExitFaults]) and the persisted post-hide notice append (the
/// record carrying the `records hidden at run exit` needle — only that
/// record of the whole run matches).
final class _FaultStorage implements SessionStorage {
  _FaultStorage(this._inner, this._faults, {required this.failNoticePersist});

  final SessionStorage _inner;
  final _ExitFaults _faults;
  final bool failNoticePersist;
  var _snapshotFaultSpent = false;

  @override
  Future<List<SessionRecord>> getEntries() async {
    if (_faults.failSnapshotRead && !_snapshotFaultSpent) {
      _snapshotFaultSpent = true;
      throw StateError('disk full reading the session file');
    }
    return _inner.getEntries();
  }

  @override
  Future<void> appendEntry(SessionRecord record) async {
    if (failNoticePersist &&
        record is MessageRecord &&
        messageText(record.message).contains('records hidden at run exit')) {
      throw StateError('disk full appending the exit notice');
    }
    return _inner.appendEntry(record);
  }

  @override
  Future<SessionMetadata> getMetadata() => _inner.getMetadata();

  @override
  Future<String?> getLeafId() => _inner.getLeafId();

  @override
  Future<void> setLeafId(String? leafId) => _inner.setLeafId(leafId);

  @override
  Future<String> createEntryId() => _inner.createEntryId();

  @override
  Future<SessionRecord?> getEntry(String id) => _inner.getEntry(id);

  @override
  Future<List<SessionRecord>> findEntries(String type) =>
      _inner.findEntries(type);

  @override
  Future<String?> getLabel(String id) => _inner.getLabel(id);

  @override
  Future<List<SessionRecord>> getPathToRoot(String? leafId) =>
      _inner.getPathToRoot(leafId);
}

/// The repo seam: decorates every session it hands out with
/// [_FaultStorage] (the CLI boots its session through the repo, so the
/// faults reach the exit pass without swapping a live session mid-run).
final class _FaultRepo implements SessionRepo {
  _FaultRepo(this._inner, {this.failNoticePersist = false});

  final SessionRepo _inner;
  final _ExitFaults _faults = _ExitFaults();
  final bool failNoticePersist;

  /// The fault switches the scripted stream arms mid-run.
  _ExitFaults get faults => _faults;

  Session _decorate(Session session) => session.decorateStorage(
    (storage) =>
        _FaultStorage(storage, _faults, failNoticePersist: failNoticePersist),
  );

  @override
  Future<Session> create(JsonlSessionCreateOptions options) async =>
      _decorate(await _inner.create(options));

  @override
  Future<Session> open(
    SessionMetadata metadata, {
    bool windowed = false,
    bool wholeFileOnly = false,
  }) async => _decorate(
    await _inner.open(
      metadata,
      windowed: windowed,
      wholeFileOnly: wholeFileOnly,
    ),
  );

  @override
  Future<List<SessionMetadata>> list({String? cwd}) => _inner.list(cwd: cwd);

  @override
  Future<List<SessionMetadata>> listArchived({String? cwd}) =>
      _inner.listArchived(cwd: cwd);

  @override
  Future<void> delete(SessionMetadata metadata, {String actor = 'unknown'}) =>
      _inner.delete(metadata, actor: actor);

  @override
  Future<Session> fork(
    SessionMetadata source, {
    required String cwd,
    String? entryId,
    ForkPosition position = ForkPosition.before,
    String? id,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
  }) async => _decorate(
    await _inner.fork(
      source,
      cwd: cwd,
      entryId: entryId,
      position: position,
      id: id,
      parentSessionPath: parentSessionPath,
      metadata: metadata,
    ),
  );
}
