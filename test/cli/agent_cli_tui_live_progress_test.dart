// IT for the gh-2851 TUI live progress host wiring: the real TUI boots
// headlessly (TuiProgramHooks in/out — the agent_cli_tui_sync_test
// harness), a scripted provider stream gates mid-turn, and the assertions
// ride the rendered FRAME BYTES (the agent_cli_tool_card_live_test
// pattern — the controller's program owns the live model, so the frame
// sink is the observable). The renderer repaints only changed rows, so
// paint ORDER in the sink is meaningful:
//
// - AC1: the bounded Thinking preview (header + rolling tail) paints
//   while thinking deltas stream — BEFORE the collapsed row exists.
// - AC2: the first tool-call event collapses the window to exactly ONE
//   `> Thought for Ns` row; the ghost/cleanup semantics are pinned at the
//   model level (fa_tui_progress_region_test.dart — busy-off clears the
//   region, the region renders only while busy).
// - AC4: `Preparing write · <path>` paints from the tool-call events
//   BEFORE execution (the running card settles later); a degenerate
//   stream (delta without start) still paints one prepare row (E5); a
//   tool-first turn paints NO Thinking block (AC3 — never painted =
//   never in the sink).
// - AC7: a registered secret echoed in a thinking delta is masked in the
//   painted preview (never painted anywhere in the sink; the
//   `[REDACTED:` marker renders instead).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/fa_tui.dart' show FaTuiModel;
import 'package:flutter_agent_harness/src/cli/tui_chrome.dart'
    show tuiChromeEnabled;
import 'package:flutter_agent_harness/src/cli/tui_repl.dart'
    show TuiProgramHooks;
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

final RegExp _ansi = RegExp(r'\x1b\[[0-9;?]*[A-Za-z]');
String _normalize(String s) => s.replaceAll(_ansi, '');

/// Collects rendered frame bytes (dart_tui wraps this into an IOSink).
class _FrameText implements StreamConsumer<List<int>> {
  final _bytes = BytesBuilder(copy: false);

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _bytes.add(chunk);
    }
  }

  @override
  Future<void> close() async {}

  String get text => utf8.decode(_bytes.toBytes(), allowMalformed: true);
}

/// A scripted provider turn: thinking deltas → (gate) → streamed tool-call
/// args → ToolCallEnd → (gate) → Done(toolUse). The gates park the turn
/// mid-phase so the test can observe the frames between phases.
class _ScriptedTurn {
  _ScriptedTurn({
    this.toolName = 'write',
    this.argPath = 'out.md',
    this.withToolCallStart = true,
    this.secret,
  });

  final String toolName;
  final String argPath;
  final bool withToolCallStart;

  /// A credential-shaped value mixed into the thinking stream (AC7).
  final String? secret;

  final thinkingOpened = Completer<void>();
  final gateThinking = Completer<void>();
  final prepareOpened = Completer<void>();
  final gatePrepare = Completer<void>();

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    final stream = AssistantMessageEventStream();
    unawaited(_run(stream));
    // Abort support (E11): a cancelled turn reports aborted and ends —
    // otherwise the loop would park on the gates forever.
    cancelToken?.onCancel.then((_) {
      if (!gateThinking.isCompleted) gateThinking.complete();
      if (!gatePrepare.isCompleted) gatePrepare.complete();
      if (!thinkingOpened.isCompleted) thinkingOpened.complete();
      stream.push(
        ErrorEvent(
          reason: StopReason.aborted,
          error: testAssistant(
            stopReason: StopReason.aborted,
            errorMessage: 'Operation aborted',
          ),
        ),
      );
      stream.end();
    });
    return stream;
  }

  Future<void> _run(AssistantMessageEventStream stream) async {
    final empty = testAssistant();
    stream.push(StartEvent(partial: empty));
    var thinking = '';
    const fragments = [
      'I need to read the workbook and the spec. ',
      'The key constraint is the 12-month window. ',
    ];
    for (final fragment in fragments) {
      thinking += fragment;
      stream.push(
        ThinkingDeltaEvent(
          contentIndex: 0,
          delta: fragment,
          partial: testAssistant(
            content: [ThinkingContent(thinking: thinking)],
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    if (secret != null) {
      thinking += 'the api key is $secret ok';
      stream.push(
        ThinkingDeltaEvent(
          contentIndex: 0,
          delta: 'the api key is $secret ok',
          partial: testAssistant(
            content: [ThinkingContent(thinking: thinking)],
          ),
        ),
      );
    }
    thinkingOpened.complete();
    await gateThinking.future;

    final callBlock = ToolCall(
      id: 't1',
      name: toolName,
      arguments: {'path': argPath, 'content': 'x'},
    );
    final withCall = testAssistant(content: [callBlock]);
    if (withToolCallStart) {
      stream.push(ToolCallStartEvent(contentIndex: 0, partial: empty));
    }
    var args = '';
    for (final fragment in const ['{"path": "out', '.md", "content"']) {
      args += fragment;
      stream.push(
        ToolCallDeltaEvent(
          contentIndex: 0,
          delta: fragment,
          partial: testAssistant(
            content: [
              ToolCall(
                id: 't1',
                name: toolName,
                arguments: const {},
                partialArguments: args,
              ),
            ],
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    stream.push(
      ToolCallEndEvent(contentIndex: 0, toolCall: callBlock, partial: withCall),
    );
    prepareOpened.complete();
    await gatePrepare.future;
    stream.push(DoneEvent(reason: StopReason.toolUse, message: withCall));
    stream.end();
  }
}

typedef _StreamFn =
    AssistantMessageEventStream Function(
      Model,
      Context, {
      CancelToken? cancelToken,
    });

Future<
  (
    AgentCli,
    Future<void>,
    StreamController<List<int>>,
    _FrameText,
    FaTuiModel? Function(),
  )
>
_boot(_StreamFn streamFunction, {RedactionPipeline? redactionPipeline}) async {
  FaTuiModel? live;
  final keys = StreamController<List<int>>();
  final frames = _FrameText();
  final env = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
  final config = AgentCliConfig(
    model: testModel,
    apiKey: '[REDACTED:Sensitive-Value]',
    env: env,
    sessionRoot: '/sessions',
    approvalMode: ApprovalMode.yolo,
    skillsAccess: SkillsAccess.granted,
    redactionPipeline: redactionPipeline,
    tuiProgramHooks: TuiProgramHooks(
      input: keys.stream,
      output: frames,
      width: 80,
      height: 24,
      onModel: (model) => live = model as FaTuiModel,
    ),
  );
  final cli = AgentCli(
    config: config,
    io: FakeCliIO(),
    useTui: true,
    streamFunction: streamFunction,
  );
  final run = cli.run();
  await waitForIt(
    () => frames.text.contains('\x1b[?1049h'),
    reason: 'the TUI boot reached the frame renderer',
  );
  return (cli, run, keys, frames, () => live);
}

Future<void> _abort(Future<void> run, StreamController<List<int>> keys) async {
  keys.add([0x03]);
  keys.add([0x03]);
  await run.timeout(const Duration(seconds: 10), onTimeout: () {});
  await keys.close();
}

void main() {
  test('AC1/AC2/AC4: preview paints while thinking → one collapsed row → '
      'prepare row before execution → no duplicates', () async {
    final turn = _ScriptedTurn();
    final after = FakeStreamFunction([textTurn('all done')]);
    var firstCall = true;
    final (cli, run, keys, frames, live) = await _boot((
      model,
      context, {
      cancelToken,
    }) {
      if (firstCall) {
        firstCall = false;
        return turn.call(model, context, cancelToken: cancelToken);
      }
      return after.call(model, context, cancelToken: cancelToken);
    });
    addTearDown(keys.close);
    try {
      keys.add(utf8.encode('hi'));
      keys.add([0x0d]);
      await waitForIt(
        () => turn.thinkingOpened.isCompleted,
        reason: 'the thinking stream opened',
      );
      String screen() => _normalize(live()!.view().content);
      // AC1: the bounded preview is ON SCREEN while the window is open —
      // the header (model-side elapsed) and the rolling tail line.
      await waitForIt(
        () => RegExp(r'Thinking \d+s · [\d.]+k? chars').hasMatch(screen()),
        reason: 'the live preview header is on screen (AC1)',
      );
      await waitForIt(
        () => screen().contains('The key constraint is'),
        reason: 'the rolling tail line is on screen',
      );
      expect(
        screen(),
        isNot(contains('Thought for')),
        reason: 'the collapsed row is not there while the window is open',
      );

      // Close: the first tool-call event collapses the window; the
      // prepare row paints BEFORE execution starts (the gate below keeps
      // the turn parked before Done → execution).
      turn.gateThinking.complete();
      await waitForIt(
        () => turn.prepareOpened.isCompleted,
        reason: 'the tool-call block completed',
      );
      await waitForIt(
        () => screen().contains('Thought for'),
        reason: 'the collapsed thinking row is on screen (AC2)',
      );
      expect(
        RegExp(r'Thinking \d+s · [\d.]+k? chars').hasMatch(screen()),
        isFalse,
        reason: 'the preview retracted — no ghost lines (AC2)',
      );
      await waitForIt(
        () => screen().contains('Preparing write · out.md'),
        reason: 'the prepare row is on screen with the derived path (AC4)',
      );
      expect(
        screen().split('Thought for').length - 1,
        1,
        reason: 'exactly one collapsed row on screen',
      );

      // Execution: the prepare row yields to the running card; the turn
      // settles with the final text.
      turn.gatePrepare.complete();
      await waitForIt(
        () => screen().contains('all done'),
        reason: 'the second turn settled',
      );
      expect(
        screen().split('Thought for').length - 1,
        1,
        reason: 'still exactly one collapsed row after settle',
      );
      expect(
        screen().contains('Preparing write'),
        isFalse,
        reason: 'the prepare row yielded to the tool card (AC4)',
      );
    } finally {
      await _abort(run, keys);
    }
  }, timeout: const Timeout(Duration(seconds: 120)));

  test(
    'AC4/E5: a degenerate stream (delta without start) still paints one '
    'prepare row; a tool-first turn paints no Thinking block (AC3)',
    () async {
      final turn = _ScriptedTurn(
        withToolCallStart: false,
        toolName: 'read',
        argPath: 'lib/a.dart',
      );
      final after = FakeStreamFunction([textTurn('all done')]);
      var firstCall = true;
      final (cli, run, keys, frames, live) = await _boot((
        model,
        context, {
        cancelToken,
      }) {
        if (firstCall) {
          firstCall = false;
          return turn.call(model, context, cancelToken: cancelToken);
        }
        return after.call(model, context, cancelToken: cancelToken);
      });
      addTearDown(keys.close);
      try {
        // The scripted turn still streams thinking first; release the gate
        // immediately — the point here is the tool-call phase.
        turn.gateThinking.complete();
        keys.add(utf8.encode('go'));
        keys.add([0x0d]);
        await waitForIt(
          () => turn.prepareOpened.isCompleted,
          reason: 'the tool-call block completed',
        );
        String screen() => _normalize(live()!.view().content);
        await waitForIt(
          () => screen().contains('Preparing read · lib/a.dart'),
          reason: 'degenerate stream still paints one prepare row (E5)',
        );
        expect(
          RegExp(r'Thinking \d+s · ').hasMatch(screen()),
          isFalse,
          reason: 'no phantom Thinking block without thinking deltas (AC3)',
        );
        turn.gatePrepare.complete();
        await waitForIt(
          () => screen().contains('all done'),
          reason: 'the turn settled',
        );
        expect(
          screen().contains('Preparing read'),
          isFalse,
          reason: 'the prepare row yielded',
        );
      } finally {
        await _abort(run, keys);
      }
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test('AC8: abort mid-thinking retracts the region — no ghost lines, the '
      'next state is clean', () async {
    final turn = _ScriptedTurn();
    final (cli, run, keys, frames, live) = await _boot(
      (model, context, {cancelToken}) =>
          turn.call(model, context, cancelToken: cancelToken),
    );
    addTearDown(keys.close);
    try {
      keys.add(utf8.encode('hi'));
      keys.add([0x0d]);
      await waitForIt(
        () => turn.thinkingOpened.isCompleted,
        reason: 'the thinking stream opened',
      );
      String screen() => _normalize(live()!.view().content);
      await waitForIt(
        () => RegExp(r'Thinking \d+s · [\d.]+k? chars').hasMatch(screen()),
        reason: 'the preview is up (about to be aborted)',
      );
      // Ctrl-C press 1: the host aborts the run itself; the gated turn
      // ends on the cancel signal, the busy bracket closes, and the model
      // clears the region wholesale (E11/E15).
      keys.add([0x03]);
      await waitForIt(
        () =>
            !screen().contains('Working…') &&
            !RegExp(r'Thinking \d+s · [\d.]+k? chars').hasMatch(screen()),
        reason: 'the run aborted and the region retracted',
      );
      expect(
        RegExp(r'Thinking \d+s · [\d.]+k? chars').hasMatch(screen()),
        isFalse,
        reason: 'the preview retracted on abort — no dangling region',
      );
      expect(
        screen().contains('Preparing'),
        isFalse,
        reason: 'no stale prepare rows after abort',
      );
    } finally {
      keys.add([0x03]);
      await run.timeout(const Duration(seconds: 10), onTimeout: () {});
      await keys.close();
    }
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('AC7: a registered secret echoed in thinking is masked in the '
      'painted preview (render-time redaction)', () async {
    const secret = 'sk-live-abcdef1234567890';
    final turn = _ScriptedTurn(secret: secret);
    final (cli, run, keys, frames, live) = await _boot(
      (model, context, {cancelToken}) =>
          turn.call(model, context, cancelToken: cancelToken),
      redactionPipeline: RedactionPipeline(registeredSecrets: const [secret]),
    );
    addTearDown(keys.close);
    try {
      keys.add(utf8.encode('hi'));
      keys.add([0x0d]);
      await waitForIt(
        () => turn.thinkingOpened.isCompleted,
        reason: 'the thinking stream opened',
      );
      String screen() => _normalize(live()!.view().content);
      await waitForIt(
        () => screen().contains('the api key is'),
        reason: 'the secret-bearing tail reached the preview',
      );
      expect(
        screen().contains(secret),
        isFalse,
        reason: 'the secret never reaches the screen',
      );
      expect(
        screen().contains('[REDACTED:'),
        isTrue,
        reason: 'the masked marker renders instead',
      );
      expect(
        screen().contains('\x1b]'),
        isFalse,
        reason:
            'no OSC bytes in the VIEW — the SGR-only grid keeps model '
            'escapes inert (the wire-level OSC probes are dart_tui\'s own)',
      );
      turn.gateThinking.complete();
      turn.gatePrepare.complete();
    } finally {
      await _abort(run, keys);
      expect(cli, isNotNull);
    }
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('AC4/AC6: tui.classic (chrome kill switch) paints no live region — '
      'no Preparing row while the model streams, none lingers after the '
      'tool runs', () async {
    addTearDown(() => tuiChromeEnabled = true);
    tuiChromeEnabled = false;
    final turn = _ScriptedTurn();
    final after = FakeStreamFunction([textTurn('all done')]);
    var firstCall = true;
    final (cli, run, keys, _, live) = await _boot((
      model,
      context, {
      cancelToken,
    }) {
      if (firstCall) {
        firstCall = false;
        return turn.call(model, context, cancelToken: cancelToken);
      }
      return after.call(model, context, cancelToken: cancelToken);
    });
    addTearDown(keys.close);
    try {
      keys.add(utf8.encode('hi'));
      keys.add([0x0d]);
      await waitForIt(
        () => turn.thinkingOpened.isCompleted,
        reason: 'the thinking stream opened',
      );
      String screen() => _normalize(live()!.view().content);
      turn.gateThinking.complete();
      await waitForIt(
        () => turn.prepareOpened.isCompleted,
        reason: 'the tool-call block completed',
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        screen().contains('Preparing'),
        isFalse,
        reason:
            'classic paints no prepare row — the live region is '
            'chrome-only (AC6)',
      );
      expect(
        screen().contains('Thinking '),
        isFalse,
        reason: 'classic paints no preview header either',
      );
      turn.gatePrepare.complete();
      await waitForIt(
        () => screen().contains('all done'),
        reason: 'the second turn settled',
      );
      expect(
        screen().contains('Preparing'),
        isFalse,
        reason: 'no prepare line ever reaches the classic screen (AC4)',
      );
    } finally {
      await _abort(run, keys);
    }
  }, timeout: const Timeout(Duration(seconds: 120)));
}
