@TestOn('vm')
library;

/// gh-2763 IT-6/IT-7/IT-9 — the CLI failed-turn recovery framing around a
/// catalogued `finish_reason: repeat` verdict:
///
/// - over the compaction trigger: the repetition error is followed by the
///   `recovering context after a failed repetition turn` announce, the ONE
///   existing post-run pass, and the honest result line — the turn stays
///   failed and headless exits non-zero (AC6/AC9);
/// - below the trigger: immediate failed end, zero compaction calls, no
///   announce, no automatic continuation (AC7);
/// - a degraded recovery (the summarizer fails) never claims success — the
///   completion line names the failure and the exit stays non-zero (AC8).
///
/// The canary invariant rides IT-6: the recovery pass's summarization
/// request carries no failed partial text (T6's serializeConversation
/// quarantine, observed end-to-end here through the captured contexts).
import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

// Default-scale window (131072 / reserve 16384 → the post-run trigger
// at 114688) with chars/4 estimates: IT-6 seeds ~50k est tokens of old
// history and a 300k-char prompt (~75k est) — the boot sits under the
// trigger, the pre-send basis stays under the window, and the settled
// transcript (~125k est) crosses the trigger; the fold's cut lands on
// the prompt boundary and frees the seed. IT-8 rides a single ~120k est
// prompt with NOTHING droppable, so the degraded recovery cannot
// relieve and must not claim success.
const _window = 131072;

const _settings = defaultCompactionSettings;

const _canary = 'REPEAT-CANARY-LOOP ';

Model _model() => const Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _window,
  maxTokens: 4096,
);

const _measured = OverheadCalibration(1.0, measured: true);

List<AssistantMessageEvent> repeatTurn() {
  final partial = testAssistant(content: [const TextContent(text: _canary)]);
  final failure = AssistantMessage(
    content: partial.content,
    api: testModel.api,
    provider: testModel.provider,
    model: testModel.id,
    usage: Usage.zero,
    stopReason: StopReason.error,
    rawStopReason: 'repeat',
    errorMessage: 'Provider finish_reason: repeat',
    timestamp: DateTime.utc(2026),
  );
  return [
    StartEvent(partial: testAssistant()),
    TextStartEvent(contentIndex: 0, partial: testAssistant()),
    TextDeltaEvent(contentIndex: 0, delta: _canary, partial: partial),
    TextEndEvent(contentIndex: 0, content: _canary, partial: partial),
    ErrorEvent(reason: StopReason.error, error: failure),
  ];
}

/// The IT-6 shape: a modest repetitive payload on the default scale.
List<AssistantMessageEvent> repeatTurnBulky() => repeatTurnWith(_canary * 10);

/// A failed repetition turn whose partial answer is [text].
List<AssistantMessageEvent> repeatTurnWith(String text) {
  final partial = testAssistant(content: [TextContent(text: text)]);
  final failure = AssistantMessage(
    content: partial.content,
    api: testModel.api,
    provider: testModel.provider,
    model: testModel.id,
    usage: Usage.zero,
    stopReason: StopReason.error,
    rawStopReason: 'repeat',
    errorMessage: 'Provider finish_reason: repeat',
    timestamp: DateTime.utc(2026),
  );
  return [
    StartEvent(partial: testAssistant()),
    TextStartEvent(contentIndex: 0, partial: testAssistant()),
    TextDeltaEvent(contentIndex: 0, delta: text, partial: partial),
    TextEndEvent(contentIndex: 0, content: text, partial: partial),
    ErrorEvent(reason: StopReason.error, error: failure),
  ];
}

void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
  });

  tearDown(() => io.close());

  AgentCli buildCli(FakeStreamFunction stream, {String? sessionName}) =>
      AgentCli(
        config: AgentCliConfig(
          systemPrompt: tinyPrompt,
          runtimeTools: tinyTools(const []),
          model: _model(),
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          sessionRoot: '/sessions',
          sessionName: sessionName,
          providerKind: 'openai-completions',
          compactionEngine: CompactionEngine.classic,
          compactionSettings: _settings,
          initialOverheadCalibration: _measured,
          headless: const HeadlessConfig(compactOnExit: false),
        ),
        io: io,
        streamFunction: stream.call,
      );

  /// Seeds ~800 est tokens of droppable OLD history onto the named
  /// session (the relief the recovery fold drops in IT-6) and a marker
  /// exchange so the resumed transcript is never empty.
  Future<void> seedBulk(String name) async {
    final seedIo = FakeCliIO();
    final seedCli = buildCli(
      FakeStreamFunction([textTurn('seed answer')]),
      sessionName: name,
    );
    await seedCli.runHeadless('seed');
    await seedIo.close();
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final sessions = await repo.list(cwd: '/work');
    final session = await repo.open(sessions.single);
    // ~200k chars ≈ 50k est tokens of droppable old history.
    for (var i = 0; i < 50; i++) {
      await session.appendMessage(UserMessage.text('old $i ${'x' * 4000}'));
    }
  }

  test('IT-6: over the trigger — announce, one pass, honest result, '
      'exit 1, summarization request carries no canary', () async {
    await seedBulk('gh2763-recovery');
    final contexts = <Context>[];
    final stream = FakeStreamFunction([
      repeatTurnBulky(),
      textTurn('checkpoint: the loop turn failed; history summarized'),
      // The pass may retry its own escalation (issue #1914); a spare
      // summary script keeps the assertion on the ANSWER count.
      textTurn('checkpoint retry: the loop turn failed; history summarized'),
    ]);
    final cli = buildCli(stream, sessionName: 'gh2763-recovery');
    final exitCode = await cli.runHeadless('a' * 300000);
    contexts.addAll(stream.contexts);

    final out = io.out.toString();
    expect(exitCode, 1, reason: 'the turn stays failed despite recovery');
    expect(out, contains('repetition'));
    expect(out, contains('finish_reason: repeat'));
    expect(out, contains('recovering context after a failed repetition turn'));
    expect(out, contains('context recovery complete; original turn failed'));
    // AC5: no disguised retry/exhaustion story anywhere in the output.
    expect(out, isNot(contains('the endpoint kept failing')));
    expect(out, isNot(contains('Provider retry chain exhausted')));
    expect(out, isNot(contains('connection failure')));
    // AC2: the failed ANSWER was requested exactly once — answer
    // requests carry the full transcript; the compaction summarizer's
    // request is the single-message context (its pass may retry itself).
    expect(
      stream.contexts.where((c) => c.messages.length > 1).length,
      1,
      reason: 'zero additional attempts of that answer',
    );
    expect(stream.calls, greaterThanOrEqualTo(2));
    // The summarization prompt (the LAST context) carries no canary.
    final summaryText = [
      for (final message in contexts.last.messages)
        if (message is UserMessage) messageText(message),
    ].join('\n');
    expect(summaryText, isNot(contains('REPEAT-CANARY-LOOP')));
  });

  test('IT-7: below the trigger — immediate failure, no announce, no '
      'compaction call, exit 1', () async {
    final stream = FakeStreamFunction([repeatTurn()]);
    final cli = buildCli(stream);

    final exitCode = await cli.runHeadless('hi');

    final out = io.out.toString();
    expect(exitCode, 1);
    expect(out, contains('repetition'));
    expect(out, isNot(contains('recovering context')));
    expect(out, isNot(contains('auto-compacted')));
    expect(stream.calls, 1, reason: 'zero recovery passes below the trigger');
  });

  test('IT-8: a failing recovery pass never claims success — the primary '
      'repetition error stands and the exit stays non-zero', () async {
    // A tight window: the failed answer's own payload pushes the settled
    // transcript over the trigger while the prompt alone stays below it
    // (no boot pre-flight may consume the scenario).
    const smallSettings = CompactionSettings(
      enabled: true,
      reserveTokens: 1000,
      keepRecentTokens: 100,
    );
    final summaryError = [
      StartEvent(partial: testAssistant()),
      ErrorEvent(
        reason: StopReason.error,
        error: testAssistant(
          stopReason: StopReason.error,
          errorMessage: '503: summarizer unavailable',
        ),
      ),
    ];
    // ~57k chars ≈ 14k est tokens of failed repetitive payload: over
    // the 11000-token trigger post-turn, under it pre-send.
    final stream = FakeStreamFunction([
      repeatTurnWith('REPEAT-CANARY-LOOP ' * 3000),
      summaryError, // the recovery pass's summarizer dies the same way
    ]);
    final cli = AgentCli(
      config: AgentCliConfig(
        systemPrompt: tinyPrompt,
        runtimeTools: tinyTools(const []),
        model: Model(
          id: 'test-model',
          api: 'test-api',
          provider: 'test-provider',
          baseUrl: 'https://example.test',
          contextWindow: 12000,
          maxTokens: 4096,
        ),
        apiKey: '[REDACTED:Sensitive-Value]',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        compactionEngine: CompactionEngine.classic,
        compactionSettings: smallSettings,
        initialOverheadCalibration: _measured,
        headless: const HeadlessConfig(compactOnExit: false),
      ),
      io: io,
      streamFunction: stream.call,
    );

    final exitCode = await cli.runHeadless('a' * 25000);

    final out = io.out.toString();
    expect(exitCode, 1);
    expect(out, contains('recovering context after a failed repetition turn'));
    expect(
      out,
      isNot(contains('context recovery complete')),
      reason: 'degraded recovery must not lie',
    );
    expect(out, contains('finish_reason: repeat'));
  });
}
