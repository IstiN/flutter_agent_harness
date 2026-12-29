// The TUI live progress region (gh-2851): the Thinking preview block and
// the Preparing-tool rows render as ONE bounded live region above the busy
// row — the job-board mechanism (#429): host-pushed structured state,
// model-rendered at frame time, cleared when the busy bracket closes.
//
// Pinned here:
// - AC1: the thinking zone renders header (model-side elapsed advances at
//   render time, so it ticks even with no host push) + tail lines.
// - AC2/lifecycle: busy-off clears the whole region — no ghost lines (E15).
// - AC5: the provider-silence line renders model-side after
//   `providerLivenessSeconds` of no real messages (busyLastEventMs stale),
//   `0` disables, it disappears on the next real message; it renders even
//   when the region is otherwise empty (E9: a silent provider with no
//   thinking deltas).
// - Frame budget: the region's rows are part of the frame plan (the
//   optional-section budget consumes them like the job board).
library;

import 'package:flutter_agent_harness/src/cli/fa_tui.dart';
import 'package:test/test.dart';

void main() {
  final ansi = RegExp(r'\x1b\[[0-9;?]*[A-Za-z]');

  String strip(String s) => s.replaceAll(ansi, '');

  /// The rendered frame's visible text.
  String frameOf(FaTuiModel model) => strip(model.view().content);

  FaTuiCallbacks callbacks() => FaTuiCallbacks(
    onSubmit: (_, {images = const []}) async {},
    onModelSelected: (_) async {},
    buildSlashMenu: (_) => const [],
    buildModelMenu: (_, _) => const [],
    statusLine: () => '',
    prompt: '',
  );

  FaTuiModel busyModel({int livenessSeconds = 60, DateTime Function()? now}) {
    final model = FaTuiModel(
      callbacks: callbacks(),
      isExited: () => false,
      termWidth: 80,
      kaomojiPick: (_) => 0,
      providerLivenessSeconds: livenessSeconds,
      now: now,
    );
    return model.update(BusyMsg(true, source: 'run')).$1 as FaTuiModel;
  }

  test('AC1: the thinking zone renders header + tail lines while busy', () {
    var model = busyModel();
    final now = DateTime.now().millisecondsSinceEpoch;
    model =
        model
                .update(
                  TuiProgressMsg(
                    thinkingStartedAtMs: now,
                    thinkingChars: 2800,
                    thinkingLines: const [
                      'thought line one',
                      'thought line two',
                    ],
                  ),
                )
                .$1
            as FaTuiModel;
    final frame = frameOf(model);
    expect(frame, contains('Thinking 0s · 2.8k chars'));
    expect(frame, contains('thought line one'));
    expect(frame, contains('thought line two'));
  });

  test('AC1: the header elapsed advances model-side without a host push '
      '(render-time from the window start)', () {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var model = busyModel(
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    model =
        model
                .update(
                  TuiProgressMsg(
                    thinkingStartedAtMs: nowMs - 61000,
                    thinkingChars: 100,
                    thinkingLines: const ['tail'],
                  ),
                )
                .$1
            as FaTuiModel;
    expect(frameOf(model), contains('Thinking 61s'));
  });

  test('AC2/E15: busy-off clears the region — no ghost lines', () {
    var model = busyModel();
    model =
        model
                .update(
                  const TuiProgressMsg(
                    thinkingStartedAtMs: 0,
                    thinkingChars: 10,
                    thinkingLines: ['tail'],
                    preparingLines: ['Preparing write · x.md'],
                  ),
                )
                .$1
            as FaTuiModel;
    model = model.update(const BusyMsg(false, source: 'run')).$1 as FaTuiModel;
    final frame = frameOf(model);
    expect(frame.contains('Thinking 0s'), isFalse);
    expect(frame.contains('tail'), isFalse);
    expect(frame.contains('Preparing write'), isFalse);
  });

  test('an empty region pushes nothing into the frame (no reserved void)', () {
    final model = busyModel();
    final cleared = model.update(const TuiProgressMsg()).$1 as FaTuiModel;
    expect(frameOf(cleared), isNot(contains('Thinking')));
    expect(frameOf(cleared), isNot(contains('waiting for provider')));
  });

  test(
    'AC5: silence past providerLivenessSeconds renders the waiting line',
    () {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      var model = busyModel(
        livenessSeconds: 60,
        now: () => DateTime.fromMillisecondsSinceEpoch(nowMs + 61000),
      );
      model = model.copyWith(busyLastEventMs: nowMs);
      final frame = frameOf(model);
      expect(frame, contains('waiting for provider… 61s'));
    },
  );

  test('AC5: a fresh activity heartbeat clears the waiting line', () {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var model = busyModel(
      livenessSeconds: 60,
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs + 61000),
    );
    model = model.copyWith(busyLastEventMs: nowMs);
    expect(frameOf(model), contains('waiting for provider'));
    // A real message (a stream delta push) refreshes the silence clock.
    model =
        model
                .update(
                  const TuiProgressMsg(
                    preparingLines: ['Preparing read · a.dart'],
                  ),
                )
                .$1
            as FaTuiModel;
    expect(frameOf(model), isNot(contains('waiting for provider')));
    expect(frameOf(model), contains('Preparing read · a.dart'));
  });

  test('AC5: providerLivenessSeconds=0 disables the waiting line', () {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var model = busyModel(
      livenessSeconds: 0,
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs + 600000),
    );
    model = model.copyWith(busyLastEventMs: nowMs);
    expect(frameOf(model), isNot(contains('waiting for provider')));
  });

  test('AC5/E9: the waiting line renders even with an empty region (a '
      'provider that sent nothing at all still gets an honest indicator)', () {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    var model = busyModel(
      livenessSeconds: 60,
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs + 90000),
    );
    model = model.copyWith(busyLastEventMs: nowMs);
    expect(frameOf(model), contains('waiting for provider… 90s'));
  });

  test('idle model never renders the region (progress is run-scoped)', () {
    final model = FaTuiModel(
      callbacks: callbacks(),
      isExited: () => false,
      termWidth: 80,
      kaomojiPick: (_) => 0,
    );
    final pushed =
        model
                .update(
                  const TuiProgressMsg(
                    thinkingStartedAtMs: 0,
                    thinkingChars: 5,
                    thinkingLines: ['tail'],
                  ),
                )
                .$1
            as FaTuiModel;
    expect(frameOf(pushed), isNot(contains('tail')));
  });

  test('AC5: the controller wires the liveness threshold into the boot '
      'model (host config → model seam)', () {
    final controller = FaTuiController(
      callbacks: callbacks(),
      isExited: () => false,
      providerLivenessSeconds: 0,
    );
    expect(controller.model.providerLivenessSeconds, 0);
    final defaultController = FaTuiController(
      callbacks: callbacks(),
      isExited: () => false,
    );
    expect(
      defaultController.model.providerLivenessSeconds,
      60,
      reason: 'the default matches waiting.toolLivenessSeconds (60)',
    );
  });

  test('AC4: preparing rows render one line per call (parallel calls)', () {
    var model = busyModel();
    model =
        model
                .update(
                  const TuiProgressMsg(
                    preparingLines: [
                      'Preparing grep · TODO',
                      'Preparing read · lib/a.dart',
                    ],
                  ),
                )
                .$1
            as FaTuiModel;
    final frame = frameOf(model);
    expect(frame, contains('Preparing grep · TODO'));
    expect(frame, contains('Preparing read · lib/a.dart'));
  });
}
