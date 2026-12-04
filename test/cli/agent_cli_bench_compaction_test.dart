// gh-1604 items 2+3 — the bench compaction trigger wired through the real
// CLI gates (AC2/AC3 mechanism layer).
//
// `FAH_COMPACT_TRIGGER_TOKENS` fires the auto-compaction at an absolute
// context size (here 32000 on a 200k window, where the default formula
// fires only at 183616) once the run's context crosses it — mirroring a
// bench trial that grows past the trigger mid-run. The compaction event
// lands in the session JSONL, the summarization prompt carries the task
// text (the mechanism that folds it into the rolling summary on real
// runs), and the post-compaction projection still renders the
// obligations ledger block and keeps the latest tool result (protected
// tail). Without the env the same session does not compact at all.
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _window = 200000;
// CompactionSettings.forWindow(200000): reserve 16384 → the DEFAULT
// trigger is 183616 estimated tokens. The bench trigger sits far below.
final _defaultTrigger = _window - 16384;
const _benchTriggerTokens = 32000;

Model get _model => const Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _window,
  maxTokens: 4096,
);

const _taskMarker = 'build the mips interpreter';
const _ledgerText = 'always run the full test suite before pushing';
const _toolResultMarker = 'latest seed tool result';
const _checkpointReply =
    'BENCH CHECKPOINT: the mips task stays open; '
    'folded context summarized here.';
// ~10k estimated tokens: pushes the first turn's context past the 24k
// bench trigger while the boot gate (seed ~16k incl. harness overhead)
// stays under it — the compaction fires MID-RUN, the way a bench trial
// grows past the trigger.
final _bigAnswer = 'growth ${'y' * 40000}';

/// The gh-2411 seam variant of [_bigAnswer] (the tiny-prompt test only):
/// ~12.7k estimated tokens on top of the ~27k tiny-overhead seed — the
/// first turn's context crosses the 32k bench trigger, while the answer
/// itself still fits the 16k keep region, so the seeded tool pair stays
/// the protected tail.
final _benchOverflowAnswer = 'growth ${'y' * 48000}';

/// The main-prompt prefix of the pre-seam fixtures (the second test
/// keeps the real CLI prompt).
final _agentPrompt = RegExp(r'^You are Fa');

/// A structured-compaction-aware fake stream: judge calls (the
/// context-hygiene judge prompt) answer `[]` (hide nothing — the passes
/// proceed deterministically), checkpoint calls answer the canned
/// summary, real turns answer from [turnAnswers] in order.
final class _CompactionAwareStream {
  final turnAnswers = <String>[];
  final contexts = <Context>[];
  var _answered = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(
      Context(
        systemPrompt: context.systemPrompt,
        messages: List.of(context.messages),
        tools: context.tools,
      ),
    );
    final prompt = [
      for (final m in context.messages)
        switch (m) {
          UserMessage() => messageText(m),
          AssistantMessage() =>
            m.content.whereType<TextContent>().map((b) => b.text).join(),
          _ => '',
        },
    ].join('\n');
    final String reply;
    if (isHandOverCall(context)) {
      // GOAL #2394: the merged hand-over call (the default without a smol
      // role) answers with a valid transfer and no hides.
      reply = handOverReplyFor(context, text: _checkpointReply);
    } else if (prompt.contains('context-hygiene judge')) {
      reply = '[]';
    } else if (prompt.contains('Write a checkpoint')) {
      reply = _checkpointReply;
    } else {
      reply = turnAnswers[_answered++ % turnAnswers.length];
    }
    final stream = AssistantMessageEventStream();
    for (final event in textTurn(reply)) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
}

/// [waitForIt] with a LAZY description: the failure text is built at
/// timeout, so it names the state that actually was reached.
Future<void> waitUntil(
  bool Function() condition,
  String Function() describe,
) async {
  for (var i = 0; i < 5000; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting: ${describe()}');
}

void main() {
  late FakeCliIO io;

  setUp(() {
    io = FakeCliIO();
  });
  tearDown(() => io.close());

  /// Seeds a resumed session whose transcript (~11k tokens; ~16k with the
  /// harness's own system-prompt/tool overhead) sits UNDER the bench
  /// trigger: the task text rides the first user message, the obligations
  /// ledger carries one open rule, and a valid tool pair (call + result)
  /// is the NEWEST records — the protected tail at compaction time.
  /// The compaction must fire MID-RUN when the big first answer pushes
  /// the context past the trigger — not at boot.
  ///
  /// [foldableBallast] (gh-2411, the tiny-prompt test only): the ballast
  /// is ASSISTANT text instead of user messages. A user message is an
  /// ask — the structured engine re-homes every folded ask verbatim in
  /// the S0 prefix, so user ballast frees nothing; against the 32k bench
  /// trigger the mid-run pin needs ballast the checkpoint can fold. The
  /// default (user ballast) is byte-identical to the pre-gh-2411 seed.
  Future<MemoryExecutionEnv> seedUnderTrigger(
    String name, {
    bool foldableBallast = false,
  }) async {
    final env = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
    // Suppress session-start memory maintenance (suite pattern).
    await env.writeFile('/work/.fah/memory/.last_maintenance', '');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final seed = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
    );
    await seed.appendSessionName(name);
    await seed.appendMessage(
      UserMessage.text('TASK $_taskMarker; keep the ledger; ${'task ' * 120}'),
    );
    await seed.appendCustomEntry(
      customType: obligationsLedgerRecordType,
      data: [
        {
          'id': 'obl-test-1',
          'kind': 'owner-rule',
          'text': _ledgerText,
          'sourceRecordId': 'rec-1',
          'createdAt': DateTime.utc(2026).toIso8601String(),
          'status': 'open',
        },
      ],
    );
    final fillers = foldableBallast ? 72 : 40;
    for (var i = 0; i < fillers; i++) {
      if (!foldableBallast) {
        await seed.appendMessage(UserMessage.text('filler$i ${'x' * 1000}'));
        continue;
      }
      await seed.appendMessage(
        AssistantMessage(
          content: [TextContent(text: 'filler$i ${'x' * 1000}')],
          api: 'test-api',
          provider: 'test-provider',
          model: 'test-model',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.utc(2026),
        ),
      );
    }
    await seed.appendMessage(
      AssistantMessage(
        content: [
          const ToolCall(id: 'call-seed-1', name: 'read', arguments: {}),
        ],
        api: 'test-api',
        provider: 'test-provider',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: StopReason.toolUse,
        timestamp: DateTime.utc(2026),
      ),
    );
    await seed.appendMessage(
      ToolResultMessage(
        toolCallId: 'call-seed-1',
        toolName: 'read',
        content: [const TextContent(text: _toolResultMarker)],
        isError: false,
        timestamp: DateTime.utc(2026),
      ),
    );
    return env;
  }

  AgentCli cli(
    MemoryExecutionEnv env,
    _CompactionAwareStream stream, {
    Map<String, String> environment = const {
      'FAH_COMPACT_TRIGGER_TOKENS': '$_benchTriggerTokens',
    },
    // gh-2411: the gh-241 fixture seam (tinyPrompt + tinyTools) — with
    // the real CLI prompt the fixed overhead grew ~3.6k tokens and the
    // 32k bench trigger lost its headroom on both sides (the first turn
    // no longer crossed it; after the fold the S0 re-homed asks + the
    // 16k keep region rode above it), so the first test's "every later
    // request stays under the bench cap" pin needs the overhead OUT of
    // the way (the transcript is what overflows). The second test keeps
    // the real prompt: it pins the byte-identical default.
    bool tinyOverhead = false,
  }) => AgentCli(
    config: AgentCliConfig(
      model: _model,
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: 'bench-trigger-target',
      providerKind: 'openai-completions',
      skillsAccess: SkillsAccess.granted,
      systemPrompt: tinyOverhead ? tinyPrompt : null,
      runtimeTools: tinyOverhead ? tinyTools(const ['read', 'bash']) : null,
    ),
    io: io,
    environment: environment,
    streamFunction: stream.call,
    // Issue #2384: the ledger reconciliation ages read this seam — the
    // seeded rule (createdAt 2026-01-01) must be deterministically STALE
    // regardless of the host clock (review round 1, PR #2386).
    ledgerClock: () => DateTime.utc(2026, 11, 1),
  );

  /// The agent-turn requests (the compaction judge/checkpoint calls are
  /// filtered out by their own system prompts).
  Iterable<Context> turnRequests(_CompactionAwareStream stream) =>
      stream.contexts.where(
        (context) =>
            (_agentPrompt.hasMatch(context.systemPrompt ?? '') ||
                (context.systemPrompt ?? '').startsWith(tinyPrompt)) &&
            !isHandOverCall(context),
      );

  test(
    'the bench trigger fires mid-run where the default would not; the '
    'compaction event lands in the JSONL; obligations + latest tool '
    'result survive',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      final env = await seedUnderTrigger(
        'bench-trigger-target',
        foldableBallast: true,
      );
      final stream = _CompactionAwareStream()
        ..turnAnswers.addAll([_benchOverflowAnswer, 'second answer']);
      final agent = cli(env, stream, tinyOverhead: true);

      final run = agent.run();
      io.sendLine('go');
      await waitUntil(
        () => turnRequests(stream).isNotEmpty && !agent.isBusy,
        () =>
            'turn 1: turns=${turnRequests(stream).length} '
            'calls=${stream.contexts.length}',
      );
      io.sendLine('go');
      await waitUntil(
        () => turnRequests(stream).length >= 2 && !agent.isBusy,
        () =>
            'turn 2: turns=${turnRequests(stream).length} '
            'calls=${stream.contexts.length} '
            'out=${io.out.toString().substring(io.out.length > 2000 ? io.out.length - 2000 : 0)}',
      );
      io.sendLine('/exit');
      await run;

      // The compaction fired MID-RUN (after the first turn), not at boot:
      // the first agent request rode the un-compacted seed — under the
      // DEFAULT trigger (only the bench knob could have fired here).
      final firstTurn = turnRequests(stream).first;
      expect(
        messageText(firstTurn.messages.whereType<UserMessage>().last),
        isNot(contains('compacted into the following summary')),
      );
      expect(
        estimateRequestTokens(
          firstTurn.messages,
          systemPrompt: firstTurn.systemPrompt,
          tools: firstTurn.tools ?? const <Tool>[],
        ),
        lessThanOrEqualTo(_defaultTrigger),
      );
      // The auto-compaction ran and was announced.
      expect(io.out.toString(), contains('auto-compacted'));

      // AC3: the compaction event is VISIBLE in the session JSONL — the
      // structured checkpoint record landed.
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.open((await repo.list(cwd: '/work')).single);
      final entries = await session.getEntries();
      expect(
        entries.whereType<CompactCheckpointRecord>(),
        isNotEmpty,
        reason: 'a checkpoint record must land in the session file',
      );

      // The summarization prompt carried the conversation — the task
      // text among it (the mechanism that folds it into the rolling
      // summary on real runs).
      final summaryRequestHadTask = stream.contexts.any(
        (context) => context.messages.any(
          (message) =>
              message is UserMessage &&
              messageText(message).contains(_taskMarker),
        ),
      );
      expect(summaryRequestHadTask, isTrue);

      // AC3: the post-compaction projection renders the obligations
      // block and keeps the latest tool result (protected tail).
      final projected = await session.buildContextMessages();
      final projectedText = [
        for (final m in projected)
          switch (m) {
            UserMessage() => messageText(m),
            ToolResultMessage() =>
              m.content.whereType<TextContent>().map((b) => b.text).join(),
            _ => '',
          },
      ].join('\n');
      expect(projectedText, contains('obligations ledger'));
      // Issue #2384: the seeded rule (createdAt 2026-01-01) is AGED — the
      // projection carries it as the ONE reconciliation summary line, not
      // an itemized [open] quote re-injected after every compaction.
      expect(
        projectedText,
        contains('aged obligations — run ledger reconciliation'),
      );
      expect(projectedText, isNot(contains(_ledgerText)));
      expect(projectedText, contains(_toolResultMarker));

      // Every agent-turn request after the trigger crossing stayed under
      // the bench cap — the run's context was bounded for the rest of
      // the session.
      for (final (index, context) in turnRequests(stream).indexed) {
        if (index == 0) continue; // the pre-trigger turn
        final tokens = estimateRequestTokens(
          context.messages,
          systemPrompt: context.systemPrompt,
          tools: context.tools ?? const <Tool>[],
        );
        expect(
          tokens,
          lessThanOrEqualTo(_benchTriggerTokens),
          reason: 'turn request #$index rode an over-trigger context',
        );
      }
    },
  );

  test(
    'without the env the same session does NOT compact (byte-identical '
    'default behavior)',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      final env = await seedUnderTrigger('bench-trigger-target');
      final stream = _CompactionAwareStream()
        ..turnAnswers.addAll([_bigAnswer, 'second answer']);
      final agent = cli(env, stream, environment: {});

      final run = agent.run();
      io.sendLine('go');
      await waitUntil(
        () => turnRequests(stream).isNotEmpty && !agent.isBusy,
        () =>
            'turn 1: turns=${turnRequests(stream).length} '
            'calls=${stream.contexts.length}',
      );
      io.sendLine('go');
      await waitUntil(
        () => turnRequests(stream).length >= 2 && !agent.isBusy,
        () =>
            'turn 2: turns=${turnRequests(stream).length} '
            'calls=${stream.contexts.length} '
            'out=${io.out.toString().substring(io.out.length > 2000 ? io.out.length - 2000 : 0)}',
      );
      io.sendLine('/exit');
      await run;

      expect(io.out.toString(), isNot(contains('auto-compacted')));
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.open((await repo.list(cwd: '/work')).single);
      final entries = await session.getEntries();
      expect(entries.whereType<CompactCheckpointRecord>(), isEmpty);
      expect(entries.whereType<HiddenRangeRecord>(), isEmpty);
      expect(entries.whereType<CompactionRecord>(), isEmpty);
    },
  );

  group('bench trigger vs an explicit compactionSettings override '
      '(gh-1604 rework)', () {
    // Construction-only CLI: the precedence is a pure getter over the
    // config + env, no run needed.
    AgentCli agent({
      CompactionSettings? compactionSettings,
      Map<String, String> environment = const {
        'FAH_COMPACT_TRIGGER_TOKENS': '$_benchTriggerTokens',
      },
    }) => AgentCli(
      config: AgentCliConfig(
        model: _model,
        apiKey: '[REDACTED:Sensitive-Value]',
        env: MemoryExecutionEnv(cwd: '/work', shell: FakeShell()),
        sessionRoot: '/sessions',
        sessionName: 'bench-trigger-target',
        providerKind: 'openai-completions',
        skillsAccess: SkillsAccess.granted,
        compactionSettings: compactionSettings,
      ),
      io: io,
      environment: environment,
      streamFunction: FakeStreamFunction([textTurn('ok')]).call,
    );

    test('an explicit config pin wins over the env knob — the knob '
        'retunes the DEFAULTS, it never rewrites a pinned section', () {
      const pin = CompactionSettings(
        enabled: true,
        reserveTokens: 500,
        keepRecentTokens: 600,
      );
      final settings = agent(
        compactionSettings: pin,
      ).effectiveCompactionSettingsForTest;
      expect(settings.reserveTokens, 500);
      expect(settings.keepRecentTokens, 600);
    });

    test('an explicit enabled:false pin stays disabled — the env knob '
        'cannot re-enable compaction', () {
      const pin = CompactionSettings(
        enabled: false,
        reserveTokens: 16384,
        keepRecentTokens: 200,
      );
      final settings = agent(
        compactionSettings: pin,
      ).effectiveCompactionSettingsForTest;
      expect(settings.enabled, isFalse);
      expect(settings.reserveTokens, 16384);
      expect(settings.keepRecentTokens, 200);
    });

    test('without a pin the env knob applies (regression anchor)', () {
      final settings = agent().effectiveCompactionSettingsForTest;
      expect(shouldCompact(_benchTriggerTokens, _window, settings), isFalse);
      expect(shouldCompact(_benchTriggerTokens + 1, _window, settings), isTrue);
    });

    test('without a pin and without the env the defaults apply '
        '(byte-identical legacy)', () {
      final settings = agent(
        environment: {},
      ).effectiveCompactionSettingsForTest;
      final defaults = CompactionSettings.forWindow(_window);
      expect(settings.enabled, defaults.enabled);
      expect(settings.reserveTokens, defaults.reserveTokens);
      expect(settings.keepRecentTokens, defaults.keepRecentTokens);
    });
  });

  group('compaction tuning vs bench env (gh-2098)', () {
    AgentCli agent({
      CompactionTuning? tuning,
      Map<String, String> environment = const {},
    }) => AgentCli(
      config: AgentCliConfig(
        model: _model,
        apiKey: '[REDACTED:Sensitive-Value]',
        env: MemoryExecutionEnv(cwd: '/work', shell: FakeShell()),
        sessionRoot: '/sessions',
        sessionName: 'bench-trigger-target',
        providerKind: 'openai-completions',
        skillsAccess: SkillsAccess.granted,
        compactionTuning: tuning,
      ),
      io: io,
      environment: environment,
      streamFunction: FakeStreamFunction([textTurn('ok')]).call,
    );

    test('the ratio moves the trigger line to r × window', () {
      final settings = agent(
        tuning: const CompactionTuning(triggerRatio: 0.75),
      ).effectiveCompactionSettingsForTest;
      expect(_window - settings.reserveTokens, 150000);
      expect(
        settings.keepRecentTokens,
        CompactionSettings.forWindow(_window).keepRecentTokens,
      );
    });

    test('a pinned tuning beats the bench env knob — the knob retunes '
        'the DEFAULTS, it never rewrites a user-pinned section', () {
      final settings = agent(
        tuning: const CompactionTuning(triggerRatio: 0.75),
        environment: const {
          'FAH_COMPACT_TRIGGER_TOKENS': '$_benchTriggerTokens',
        },
      ).effectiveCompactionSettingsForTest;
      expect(_window - settings.reserveTokens, 150000);
    });

    test('the token-budget overrides apply over the scaled curve', () {
      final settings = agent(
        tuning: const CompactionTuning(
          reserveTokens: 50000,
          keepRecentTokens: 80000,
        ),
      ).effectiveCompactionSettingsForTest;
      expect(settings.reserveTokens, 50000);
      expect(settings.keepRecentTokens, 80000);
    });

    test('an empty tuning (an engine-only section) keeps the bench knob '
        'in charge', () {
      final settings = agent(
        tuning: const CompactionTuning(),
        environment: const {
          'FAH_COMPACT_TRIGGER_TOKENS': '$_benchTriggerTokens',
        },
      ).effectiveCompactionSettingsForTest;
      expect(shouldCompact(_benchTriggerTokens + 1, _window, settings), isTrue);
    });

    test('without tuning and without the env the defaults apply '
        '(byte-identical legacy)', () {
      final settings = agent().effectiveCompactionSettingsForTest;
      final defaults = CompactionSettings.forWindow(_window);
      expect(settings.reserveTokens, defaults.reserveTokens);
      expect(settings.keepRecentTokens, defaults.keepRecentTokens);
    });
  });

  group('the active queue entry block rides the live tuning (gh-2582 AC1)', () {
    AgentCli agent(ProviderQueueRuntime runtime) => AgentCli(
      config: AgentCliConfig(
        model: _model,
        apiKey: 'test-key-head',
        env: MemoryExecutionEnv(cwd: '/work', shell: FakeShell()),
        sessionRoot: '/sessions',
        sessionName: 'queue-tuning-target',
        providerKind: 'openai-completions',
        skillsAccess: SkillsAccess.granted,
        compactionTuning: const CompactionTuning(softRatio: 0.8),
        providersQueueRuntime: runtime,
      ),
      io: io,
      streamFunction: FakeStreamFunction([textTurn('ok')]).call,
    );

    ProviderQueueRuntime runtimeWithEntries(
      List<ProviderQueueEntry> entries, {
      Map<String, String> secrets = const {
        'K_API_KEY': 'k',
        'K2_API_KEY': 'k2',
      },
    }) => ProviderQueueRuntime.build(
      ProviderQueueResolution(
        scope: ProviderQueueScope.env,
        entries: entries,
        notices: const [],
      ),
      secrets: secrets,
    );

    test('the active entry block wins over the session tuning', () {
      final cli = agent(
        runtimeWithEntries([
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'm-1',
            apiKeyEnv: 'K_API_KEY',
            compaction: const CompactionTuning(softRatio: 0.3),
          ),
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'm-2',
            apiKeyEnv: 'K2_API_KEY',
            compaction: const CompactionTuning(softRatio: 0.6),
          ),
        ]),
      );
      expect(cli.config.effectiveCompactionTuning?.softRatio, 0.3);
    });

    test('a fallback switches the tuning with the model', () {
      final runtime = runtimeWithEntries([
        ProviderQueueEntry(
          providerType: 'anthropic',
          model: 'm-1',
          apiKeyEnv: 'K_API_KEY',
          compaction: const CompactionTuning(softRatio: 0.3),
        ),
        ProviderQueueEntry(
          providerType: 'anthropic',
          model: 'm-2',
          apiKeyEnv: 'K2_API_KEY',
          compaction: const CompactionTuning(softRatio: 0.6),
        ),
      ]);
      runtime.state.recordCurrentIndex(1);
      expect(agent(runtime).config.effectiveCompactionTuning?.softRatio, 0.6);
    });

    test('an entry without a block falls through to the session tuning', () {
      final runtime = runtimeWithEntries([
        ProviderQueueEntry(
          providerType: 'anthropic',
          model: 'm-1',
          apiKeyEnv: 'K_API_KEY',
        ),
      ]);
      expect(agent(runtime).config.effectiveCompactionTuning?.softRatio, 0.8);
    });
  });
}
