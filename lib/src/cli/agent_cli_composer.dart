/// The composer-submit glue for clipboard chips (issue #276) — split out of
/// `agent_cli.dart` to keep it under the repo's 2800-line size gate. A
/// facade library importing `agent_cli.dart`, so the extension reaches the
/// class's public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import 'agent_cli.dart';
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';
import 'paste_image.dart';
import 'tui_theme.dart';

/// The one-line error panel the submit boundary renders for a throw that
/// escaped a command or settings flow (gh-1787): the exception's message
/// on ONE line. A raw stack trace never reaches the transcript — a
/// multi-line payload (the yaml parser's box, an uncaught-zone dump
/// replayed as data) collapses to its first meaningful line, so frame
/// markers and `<asynchronous suspension>` can never ride the panel.
String submitErrorPanelLine(Object error) {
  // A leading line that IS the bare zone-print header (`Unhandled
  // exception:` — an uncaught-zone dump replayed as data) names nothing;
  // the CAUSE rides the next line. Leading headers are skipped so the
  // panel always carries the error itself; a body that merely mentions
  // the words is content, not boilerplate, and stays.
  var leading = true;
  for (final line in error.toString().split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) continue;
    if (leading && trimmed == 'Unhandled exception:') continue;
    leading = false;
    return trimmed;
  }
  return error.runtimeType.toString();
}

/// The TUI submit boundary's containment (gh-1787): runs [body] and
/// reports any throw through [report] — never rethrows. One choke point at
/// `handleTuiSubmit`: every settings flow reachable from a submit inherits
/// the guard, a failed flow renders the clean one-line error panel
/// (validate-first writes leave the config untouched — nothing to roll
/// back), and the session stays usable.
Future<void> runContainedSubmit(
  Future<void> Function() body,
  void Function(Object error) report,
) async {
  try {
    await body();
  } on Object catch (error) {
    report(error);
  }
}

extension ComposerChipsSubmit on AgentCli {
  /// A TUI submit: runs the line, waits for the run to settle, drains the
  /// queued messages, and schedules the quit when `/exit` marked the
  /// session exited.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleTuiSubmit(
    FaTuiController controller,
    String line,
    List<TuiImageAttachment> images,
  ) async {
    controller.sendBusy(true, source: 'submit');
    // gh-1929: a stale restore (a cancelled line-mode submission this
    // process can never have made — the mode is boot-fixed) must never
    // leak into this submit; cleared before the body can set it.
    submissionCancelRestorePending = false;
    try {
      // gh-1787: the catch is the trust boundary. A settings-flow throw
      // used to escape to the zone and dump a raw async stack trace into
      // the transcript; now it renders as the clean one-line error panel
      // and the session keeps accepting input.
      await runContainedSubmit(() async {
        await handleLine(line, images: images);
        // Runs are fire-and-forget (startRun only records the future):
        // wait for the run to actually settle so the busy spinner lives
        // for the whole stream instead of flashing for one frame.
        // gh-2168: an exit submit aborted the run — settle BOUNDED, so a
        // token-ignoring wedged provider cannot park the quit before
        // sendQuit is even scheduled.
        await (exited ? waitForIdle() : settled);
        await drainTuiQueue(controller);
      }, (error) => io.writeln(tuiError(submitErrorPanelLine(error))));
    } finally {
      abortRequested = false;
      controller.sendBusy(false, source: 'submit');
    }
    // gh-1929: the submission was cancelled in the pre-flight window —
    // the agent never saw it — so hand the typed text back to the
    // composer: a resubmit is one Enter away, with the dim
    // `submission cancelled` receipt right above.
    if (submissionCancelRestorePending) {
      submissionCancelRestorePending = false;
      controller.sendInputText(line);
    }
    // `/exit` marks the session exited during handling. Quit in a later
    // event-loop batch: dart_tui drains the whole queue before rendering
    // and skips the render when a quit lands in the same batch, which
    // would swallow the farewell output just pushed above.
    if (exited) {
      unawaited(
        Future<void>.delayed(
          const Duration(milliseconds: 100),
          controller.sendQuit,
        ),
      );
    }
  }

  /// Test seam: builds the real TUI controller (the wiring under test:
  /// callbacks, clipboard reader, busy gate) without booting a terminal,
  /// and runs a composer submit through the full
  /// busy-gate → handleLine → settle → queue-drain path (issue #276).
  @visibleForTesting
  Future<void> tuiSubmitForTest(String line, List<TuiImageAttachment> images) {
    final controller = tuiController ?? createTuiController();
    tuiController = controller;
    return handleTuiSubmit(controller, line, images);
  }
}
