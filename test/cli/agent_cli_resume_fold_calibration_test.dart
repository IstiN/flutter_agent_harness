// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

// gh-2710: a structured fold is NOT a context boundary for PRICING. A
// classic `CompactionRecord` replaces the prefix it drops, so the slice
// after it is the request; a hidden range / checkpoint replaces only the
// records it names, so the slice after it is short by the whole
// still-visible history. Pricing an anchor against that slice clamped
// the overhead ratio at x4.00 on the owner's session (`resume
// calibration source=post-boundary anchor=2cd2164a ratio=x3.99`), and
// every unanchored estimate after a fold read 4x high (55k as 220k, 81k
// as 325 244 — the "compaction doubled the context" report).
//
// This fixture is the owner's shape: a marathon whose windowed walk
// stopped at the newest durable boundary (a checkpoint), with a report
// after it that the resident slice cannot price.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _turn = 'go onward zebra-42';

AgentCliConfig _config(Model model, MemoryExecutionEnv env, String name) =>
    AgentCliConfig(
      model: model,
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: name,
      homeDir: '/home',
      providerKind: 'openai-completions',
      skillsAccess: SkillsAccess.granted,
      compactionEngine: CompactionEngine.structured,
      systemPrompt: tinyPrompt,
      runtimeTools: tinyTools(const ['bash']),
    );

Model _model() => Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 200000,
  maxTokens: 4096,
);

AssistantMessage _reported(String text, int promptTokens) => AssistantMessage(
  content: [TextContent(text: text)],
  api: 'test-api',
  provider: 'test-provider',
  model: 'test-model',
  usage: Usage(
    input: promptTokens,
    output: 100,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: promptTokens + 100,
    cost: const UsageCost(),
  ),
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

void main() {
  late FakeCliIO io;

  setUp(() => io = FakeCliIO());
  tearDown(() => io.close());

  /// The heuristic overhead of this fixture in THIS environment (the
  /// composed prompt carries dynamic sections): probed from a real first
  /// request, never guessed. Closes [io] and leaves a fresh one behind.
  Future<int> probeHeuristicOverhead() async {
    final probeEnv = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
    await probeEnv.writeFile('/work/.fah/memory/.last_maintenance', '');
    final probeStream = FakeStreamFunction([textTurn('probe answer')]);
    final probe = AgentCli(
      config: _config(_model(), probeEnv, 'probe'),
      io: io,
      streamFunction: probeStream.call,
    );
    final probeRun = probe.run();
    await waitForIt(() => probe.agent.state.tools.isNotEmpty);
    io.sendLine('probe ping');
    await waitForIt(
      () => probeStream.contexts.isNotEmpty && !probe.isBusy,
      reason: 'the probe request went out',
    );
    io.sendLine('/exit');
    await probeRun;
    io.close();
    io = FakeCliIO();
    final probeContext = probeStream.contexts.first;
    return estimateRequestOverheadTokens(
      probeContext.systemPrompt,
      probeContext.tools ?? const [],
    );
  }

  test(
    'a mid-chain windowed tail whose newest fold is STRUCTURED does not '
    'price its reports: no calibration line, no x4 ratio, an unmeasured '
    'walk bounded at the boundary',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final overhead = await probeHeuristicOverhead();
      final env = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
      await env.writeFile('/work/.fah/memory/.last_maintenance', '');
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final seed = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
      );
      await seed.appendSessionName('fold-calibration-target');
      // The marathon head the resume window cannot hold: the calibration
      // probe pages at most _calibrationProbeMaxRecords (4096) back, so a
      // file this deep keeps the probe on a MID-CHAIN tail — the owner's
      // shape (a 7.7GB session resumed from its tail).
      for (var i = 0; i < 12000; i++) {
        await seed.appendMessage(UserMessage.text('filler $i'));
      }
      // The report above the fold: no boundary above it, so it is not the
      // probe's anchor — the fallback path is.
      await seed.appendMessage(UserMessage.text('pre-fold turn'));
      await seed.appendMessage(
        _reported('the pre-fold answer', overhead + 900),
      );
      // The structured fold near the tail. It covers only what it names:
      // everything above it stays VISIBLE in the request.
      final foldFirst = await seed.appendMessage(UserMessage.text('fold a'));
      final foldLast = await seed.appendMessage(UserMessage.text('fold b'));
      await seed.appendCompactCheckpoint(
        firstRecordId: foldFirst,
        lastRecordId: foldLast,
        text: 'CHECKPOINT: the buffers are folded.',
        coversRecordIds: [foldFirst, foldLast],
        flattenedRecordIds: const [],
      );
      // The anchor the fallback picks: the first report after the fold.
      // Its request carried the whole visible history (the fold hides two
      // records of it); the slice after the fold carries two messages.
      // Pricing THAT slice clamps the ratio at x4.00.
      await seed.appendMessage(
        UserMessage.text('post-fold turn about the registers'),
      );
      await seed.appendMessage(
        _reported('the post-fold answer', overhead + 4000),
      );
      await seed.appendMessage(
        UserMessage.text('follow-up question about the registers'),
      );

      final stream = FakeStreamFunction([textTurn('answered after resume')]);
      final cli = AgentCli(
        config: _config(_model(), env, 'fold-calibration-target'),
        io: io,
        streamFunction: stream.call,
      );
      final run = cli.run();
      await waitForIt(() => !cli.isBusy, reason: 'idle after boot');
      expect(stream.calls, 0, reason: 'no model call at boot');
      var log = '';
      await waitForIt(() async {
        log =
            (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ??
            '';
        return log.contains('resume walk');
      }, reason: 'the resume-walk line reached fa.log');
      final out = io.out.toString();
      final why = '$log\n--- OUT ---\n$out';

      // The slice after the checkpoint is not the request: nothing
      // vouches, and the walk says so instead of pricing it.
      expect(
        log,
        isNot(contains('resume calibration source=')),
        reason: 'the resident slice must not price the anchor: $why',
      );
      expect(
        log,
        isNot(contains('calibrated x4')),
        reason: 'the x4.00 phantom ratio: $why',
      );
      expect(log, contains('budget=none (unmeasured'), reason: why);
      expect(
        out,
        contains('[resume] loaded the last'),
        reason: 'the walk stops at the newest durable boundary: $why',
      );

      io.sendLine(_turn);
      await waitForIt(
        () => stream.calls >= 1 && !cli.isBusy,
        reason: 'the first user turn answers',
      );
      io.sendLine('/exit');
      await run;

      final texts = stream.contexts.first.messages
          .whereType<UserMessage>()
          .map((m) => m.content.toString())
          .join('\n');
      expect(texts, isNot(contains('filler 1\n')), reason: texts);
      expect(texts, contains(_turn));
      expect(
        cli.agent.state.overheadCalibration.ratio,
        lessThan(2.0),
        reason: 'no x4 phantom calibration reached the agent state',
      );
    },
  );

  test(
    'the R2 surfaced calibration does not price a report against a '
    'window-cut context either: the walk stops at a STRUCTURED boundary, '
    'nothing measures the session',
    timeout: const Timeout(Duration(minutes: 9)),
    () async {
      final overhead = await probeHeuristicOverhead();
      final env = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
      await env.writeFile('/work/.fah/memory/.last_maintenance', '');
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final seed = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
      );
      await seed.appendSessionName('fold-surfaced-target');
      // Deeper than the calibration probe reads (_calibrationProbeMaxRecords
      // = 4096): the probe settles on a MID-CHAIN tail, and the walk —
      // unbudgeted on an unmeasured session — then stops at the newest
      // durable boundary, leaving the head on disk.
      for (var i = 0; i < 4300; i++) {
        await seed.appendMessage(UserMessage.text('filler $i'));
      }
      final foldFirst = await seed.appendMessage(UserMessage.text('fold a'));
      final foldLast = await seed.appendMessage(UserMessage.text('fold b'));
      await seed.appendCompactCheckpoint(
        firstRecordId: foldFirst,
        lastRecordId: foldLast,
        text: 'CHECKPOINT: the buffers are folded.',
        coversRecordIds: [foldFirst, foldLast],
        flattenedRecordIds: const [],
      );
      for (var i = 0; i < 10; i++) {
        await seed.appendMessage(UserMessage.text('later raw $i'));
      }
      // The report IS resident, so the R2 "surfaced" arm sees it — and
      // pricing it against the window-cut context reads the ratio high.
      // The provider priced the request honestly (the whole visible
      // history), so the honest answer is "cannot vouch": nothing measures
      // the session.
      await seed.appendMessage(UserMessage.text('post-fold turn'));
      await seed.appendMessage(
        _reported('the post-fold answer', overhead + 4000),
      );

      final stream = FakeStreamFunction([textTurn('answered after resume')]);
      final cli = AgentCli(
        config: _config(_model(), env, 'fold-surfaced-target'),
        io: io,
        streamFunction: stream.call,
      );
      final run = cli.run();
      await waitForIt(() => !cli.isBusy, reason: 'idle after boot');
      expect(stream.calls, 0, reason: 'no model call at boot');
      var log = '';
      await waitForIt(() async {
        log =
            (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ??
            '';
        return log.contains('resume walk');
      }, reason: 'the resume-walk line reached fa.log');
      final why = '$log\n--- OUT ---\n${io.out.toString()}';
      expect(log, contains('budget=none (unmeasured'), reason: why);
      expect(
        log,
        isNot(contains('resume calibration source=')),
        reason: 'neither the probe nor R2 prices the cut context: $why',
      );
      expect(
        cli.agent.state.overheadCalibration.measured,
        isFalse,
        reason: 'the window-cut context must not measure the session: $why',
      );
      io.sendLine('/exit');
      await run;
    },
  );
}
