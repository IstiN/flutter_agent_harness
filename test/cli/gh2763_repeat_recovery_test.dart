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

/// gh-2763 regime fixtures (see the tests): window 500 / reserve 600 —
/// the regime threshold pins below zero, so a fresh session IS the
/// soft-window regime from its first prompt (the heavy-reserve shape).
const _regimeSettings = CompactionSettings(
  enabled: true,
  reserveTokens: 600,
  keepRecentTokens: 400,
);
const _regimeWindow = 500;

/// The IT-6 regime twin rides its own arithmetic (probed; the CLI's real
/// fixed request overhead is ≈1057 est tokens even on tinyPrompt): the
/// 2000-char prompt (~500 est) is the turn, a seeded old exchange
/// (~300 est) survives the boot (walk budget = window − reserve −
/// overhead ≈ 443) and gives the relief's trim valve real tokens to
/// drop. Window 1900 / reserve 400: the regime threshold (1500) holds
/// at overhead+turn (1557), the post-turn request (≈2007) crosses the
/// window, and the valve's kept set (marker 64 + carried turn 500 +
/// partial 150 + overhead 1057 ≈ 1771) lands back under it — the
/// framing reads recovery=pass.
const _regimePassSettings = CompactionSettings(
  enabled: true,
  reserveTokens: 400,
  keepRecentTokens: 400,
);
const _regimePassWindow = 1900;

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

  // gh-2763 review round 2 (F3 regime twin): the soft-window regime's
  // hide-only relief IS the recovery pass — the framing must wrap it
  // exactly like the default-config fold does. Fixture arithmetic (the
  // measured chars/4 calibration, probed: tinyPrompt + no tools is
  // ~9 est tokens, the 100-char prompt ~25, a 10-canary partial ~190.
  // Window 500 / reserve 600 → the regime threshold pins below zero, so
  // a fresh session IS the regime from its first prompt (reserve >
  // window is the documented heavy-reserve shape). The relief's real
  // tokens come from a BUSTER tool result: the turn calls `bash`, the
  // fake shell answers ~180 chars (~450 est) — one result that alone
  // crosses the buster floor (window − 64) — so the emergency tier's
  // stale hide folds it deterministically (no LM pass) and the framing
  // reads recovery=pass. A turn with no such result stays under the
  // window: the stand-down branch, no announce, recovery=below-trigger.

  Model regimeModel({int window = _regimeWindow}) => Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: window,
    maxTokens: 4096,
  );

  AgentCli buildRegimeCli(
    FakeStreamFunction stream, {
    required String home,
    bool withRead = false,
    int window = _regimeWindow,
    CompactionSettings settings = _regimeSettings,
    String? sessionName,
  }) => AgentCli(
    config: AgentCliConfig(
      systemPrompt: tinyPrompt,
      runtimeTools: withRead ? tinyTools(const ['read']) : tinyTools(const []),
      model: regimeModel(window: window),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: sessionName,
      homeDir: home,
      skillsAccess: SkillsAccess.granted,
      providerKind: 'openai-completions',
      compactionEngine: CompactionEngine.classic,
      compactionSettings: settings,
      initialOverheadCalibration: _measured,
      headless: const HeadlessConfig(compactOnExit: false),
    ),
    io: io,
    streamFunction: stream.call,
  );

  test(
    'IT-6 regime twin: over the window in the soft-window regime — '
    'the framing wraps the hide-only relief, recovery=pass, exit 1',
    () async {
      // Seed ONE droppable old exchange (~600 est) on a pinned session;
      // the run itself is the regime fixture above (a fresh-name boot
      // would re-open the same session file here).
      final seedIo = FakeCliIO();
      final seedCli = buildRegimeCli(
        FakeStreamFunction([textTurn('seed answer')]),
        home: '/home/regime-pass',
        window: _regimePassWindow,
        settings: _regimePassSettings,
        sessionName: 'gh2763-regime-pass',
      );
      await seedCli.runHeadless('seed');
      await seedIo.close();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final sessions = await repo.list(cwd: '/work');
      final session = await repo.open(sessions.single);
      await session.appendMessage(UserMessage.text('old ${'x' * 1200}'));
      await session.appendMessage(
        AssistantMessage(
          content: const [TextContent(text: 'old answer')],
          api: 'test-api',
          provider: 'test-provider',
          model: 'test-model',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.utc(2026),
        ),
      );
      final stream = FakeStreamFunction([repeatTurnWith('x' * 600)]);
      final cli = buildRegimeCli(
        stream,
        home: '/home/regime-pass',
        window: _regimePassWindow,
        settings: _regimePassSettings,
        sessionName: 'gh2763-regime-pass',
      );
      final exitCode = await cli.runHeadless('a' * 2000);

      final out = io.out.toString();
      expect(exitCode, 1, reason: 'the turn stays failed despite relief');
      expect(
        out,
        contains('recovering context after a failed repetition turn'),
      );
      expect(out, contains('context recovery complete; original turn failed'));
      // The exact order: repetition error → announce → honest tail.
      final errorAt = out.indexOf('finish_reason: repeat');
      final announceAt = out.indexOf('recovering context after');
      final doneAt = out.indexOf('context recovery complete');
      expect(errorAt, greaterThanOrEqualTo(0));
      expect(announceAt, greaterThan(errorAt));
      expect(doneAt, greaterThan(announceAt));
      // AC2: the failed ANSWER ran exactly once — the relief is the
      // hide-only cut, never a re-ask of the turn.
      expect(stream.contexts.where((c) => c.messages.length > 1).length, 1);
      // The diagnostic names the regime recovery outcome honestly.
      final diag =
          (await env.readTextFile(
            '/home/regime-pass/.fah/logs/fa.log',
          )).valueOrNull ??
          '';
      // ignore: avoid_print
      print('DIAG>>$diag<<');
      expect(diag, contains('recovery=pass'));
      expect(diag, isNot(contains('recovery=below-trigger')));
    },
  );

  test('IT-7 regime twin: regime but below the window — the stand-down '
      'branch prints no announce and runs no pass', () async {
    final stream = FakeStreamFunction([repeatTurn()]);
    final cli = buildRegimeCli(stream, home: '/home/regime-below');
    final exitCode = await cli.runHeadless('a' * 300);

    final out = io.out.toString();
    expect(exitCode, 1);
    expect(out, contains('finish_reason: repeat'));
    expect(out, isNot(contains('recovering context')));
    expect(out, isNot(contains('context recovery complete')));
    expect(stream.calls, 1, reason: 'zero recovery passes below the window');
    final diag =
        (await env.readTextFile(
          '/home/regime-below/.fah/logs/fa.log',
        )).valueOrNull ??
        '';
    expect(diag, contains('recovery=below-trigger'));
  });
}
