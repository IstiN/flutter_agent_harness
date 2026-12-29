import 'dart:async';

import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'agent_hub_tui.dart';
import 'tui_prompt.dart';
import 'tui_repl.dart' show MenuItem;
import 'sigint_action.dart';
import 'subagent_board.dart';

/// Message carrying host output into the TUI.
final class OutputMsg extends Msg {
  OutputMsg(this.text, {this.newline = false});

  final String text;
  final bool newline;
}

/// Message replacing the composer text (the `/skills` menu prefills
/// `/skill:<name> ` so the user can add arguments before sending).
/// Internal: shared across the fa_tui facade files.
@internal
final class SetInputTextMsg extends Msg {
  SetInputTextMsg(this.text);
  final String text;
}

/// Message replacing the submitted-message history (a resumed session
/// restores its recorded messages so ↑ recalls them instead of scrolling).
final class SetInputHistoryMsg extends Msg {
  SetInputHistoryMsg(this.history);
  final List<String> history;
}

/// Message marking the resumed boot's replay anchor (issue #446 wave-14):
/// [line] is the controller's newline count at the `markReplayAnchor()`
/// call — the exact outputLines index the next write (the reconciliation
/// summary) lands on. The count is captured at the call site, NOT when
/// the model consumes the queued message: the queue lag after the boot
/// backlog made a model-side count name the transcript END, folding the
/// whole boot banner on every boot (CI round 2). The follow window
/// anchors there while the boot chrome + transcript overflow the glass
/// together (the banner rides the fold under the #827 indicator).
final class SetBootAnchorMsg extends Msg {
  const SetBootAnchorMsg(this.line);

  final int line;
}

/// Message asking the model picker to refresh its items.
/// Internal: shared across the fa_tui facade files.
@internal
final class ModelsRefreshMsg extends Msg {}

/// Message announcing a session theme switch (issue #279): invalidates
/// rendered-color caches; the next frame repaints in the new palette.
/// Internal: shared across the fa_tui facade files.
@internal
final class ThemeChangedMsg extends Msg {}

/// Message asking the model picker to open.
/// Internal: shared across the fa_tui facade files.
@internal
final class OpenModelMenuMsg extends Msg {}

/// Message opening a generic host picker (sessions, mode, approval, ...).
final class OpenPickerMsg extends Msg {
  OpenPickerMsg(this.pickerId, this.title, this.items, {this.initialIndex = 0});
  final String pickerId;
  final String title;
  final List<MenuItem> items;

  /// The initially highlighted item (wizard prefills).
  final int initialIndex;
}

/// Test hook (gh-1049): reveals ONE more row of the open generic picker.
/// `FA_TUI_PICKER_REVEAL_MS` splits the picker's row set across frames —
/// the way a loaded host's frame pacing legally does — so the PTY suites
/// prove their screen waits survive progressive picker painting. Never
/// sent when the env is unset.
/// Internal: shared across the fa_tui facade files.
@internal
final class RevealPickerRowsMsg extends Msg {
  const RevealPickerRowsMsg();
}

/// Message asking the program to quit because the host marked exit.
/// Internal: shared across the fa_tui facade files.
@internal
final class QuitRequestedMsg extends Msg {}

/// Message toggling the busy ("thinking") indicator while a run streams.
final class BusyMsg extends Msg {
  const BusyMsg(this.busy, {this.phase, this.source});

  /// `true` starts a busy stretch, `false` ends it.
  final bool busy;

  /// Silent post-answer phase label ("Compacting context…"). Non-null on an
  /// ALREADY-busy message means relabel-only: the spinner chain and the
  /// elapsed window stay untouched.
  final String? phase;

  /// Who armed/released the row ('run', 'submit', …) — rendered next to the
  /// label and logged on every transition so a wedged row names its owner.
  final String? source;
}

/// Busy-row forensic sink: the host (agent_cli) points this at its
/// diagnostic log so every arm/release/relabel/drop/watchdog-fire is
/// attributable — the answer to "who left Working… on".
void Function(String line)? faTuiBusyDiagnostics;

/// Internal spinner-frame tick; re-scheduled while the model stays busy.
final class SpinnerTickMsg extends Msg {}

/// Host push of the pending scheduled follow-up count (`schedule_message`
/// records): rendered as a dim row on top of the busy row (issue #115).
final class ScheduledStatusMsg extends Msg {
  const ScheduledStatusMsg(this.count, this.nextDueMs);

  /// Deliverable pending records.
  final int count;

  /// Earliest due time (epoch ms); null when unknown.
  final int? nextDueMs;
}

/// Host push of the visible-waiting row state (issue #450): the waiter
/// aggregate — running background jobs (render purposes), armed self-wake
/// timers (absolute due epoch ms + preview) — and how many background
/// jobs a previous run lost. The host pushes on every waiter enter/leave;
/// the row is never polled per frame.
final class WaitingStatusMsg extends Msg {
  const WaitingStatusMsg({
    required this.jobs,
    required this.timers,
    this.lostJobs = 0,
    this.registryNotice,
  });

  /// Running background jobs, one purpose per job (command + id).
  final List<String> jobs;

  /// Armed timers: due epoch ms + text preview.
  final List<({int dueMs, String preview})> timers;

  /// Background jobs the previous run of this session left running.
  final int lostJobs;

  /// The surfaced registry-lock failure (issue #2266 AC2): a manifest
  /// mutation skipped at the queued-wait bound, named; null clears it.
  final String? registryNotice;
}

/// Host push of the background-job board's live region (issue #429): the
/// summary lines and live rows for the transient area above the busy row.
/// Plain strings — the model clips per frame at the live width.
final class JobBoardMsg extends Msg {
  const JobBoardMsg(this.lines);

  /// Pre-rendered live lines (possibly empty — hides the region).
  final List<String> lines;
}

/// Host push of the subagent status board's live region (gh-1415): one
/// compact line per subagent, pre-rendered by [TaskBoardRegion] (state,
/// name, age, cost). An empty list hides the region — quiet zero.
final class SubagentBoardMsg extends Msg {
  const SubagentBoardMsg(this.rows);

  /// Pre-rendered rows (possibly empty — hides the region).
  final List<SubagentBoardRow> rows;
}

/// Host push of the TUI live progress region (gh-2851): the bounded
/// Thinking preview block (header stamp + rolling tail lines) and the
/// in-flight tool-call prepare rows — the run's semantic progress above
/// the busy row, the job-board mechanism (#429). All lines arrive
/// PRE-RENDERED and sanitized by the host (`tui_live_progress.dart`
/// helpers over `redactRendered` output); a negative [thinkingStartedAtMs]
/// hides the thinking zone, an empty [preparingLines] hides the prepare
/// zone. The region clears when the busy bracket closes (model-side) — a
/// stale preview can never leak into an idle session.
final class TuiProgressMsg extends Msg {
  const TuiProgressMsg({
    this.thinkingStartedAtMs = -1,
    this.thinkingChars = 0,
    this.thinkingLines = const [],
    this.preparingLines = const [],
  });

  /// The thinking window's start (epoch ms) for the MODEL-SIDE header
  /// elapsed — the header ticks at render time, so `Thinking 61s` advances
  /// during a provider silence with no host push. Negative hides the zone.
  final int thinkingStartedAtMs;

  /// The thinking window's accumulated char count (the honest header unit,
  /// gh-2851 open question 5).
  final int thinkingChars;

  /// The rolling tail lines (already wrapped to the live width).
  final List<String> thinkingLines;

  /// One `Preparing <tool> [· detail]` row per in-flight model-phase call.
  final List<String> preparingLines;
}

/// Host push of the run-liveness state (issue #514): the wedge watchdog's
/// classifier (heartbeat silent past `steeringStaleAfter`) drives the busy
/// row's `Stalled…` label — the row, the banner and the steering panels
/// name ONE state. Busy bookkeeping: it must not refresh the activity
/// heartbeat.
final class RunStalledMsg extends Msg {
  const RunStalledMsg(this.stalled);

  /// Whether the run currently looks wedged.
  final bool stalled;
}

/// One-shot minute-boundary tick keeping the scheduled-follow-ups
/// indicator's "next in Nm" countdown live while the TUI is idle (issue
/// #213): the row recomputes from the clock at render time, so the tick
/// only triggers a repaint and re-arms.
final class ScheduledTickMsg extends Msg {
  const ScheduledTickMsg();
}

/// Message draining the queued messages (kimi-cli semantics: after a run
/// settles the host takes them one-by-one as separate turns). The model
/// echoes them into the history before clearing.
final class DrainQueueMsg extends Msg {
  DrainQueueMsg(this.completer);
  final Completer<List<String>> completer;
}

/// Message clearing the queued messages without running them (`/queue
/// clear`, issue #275): the visible strip is the user's contract that
/// these texts are pending — a silent clear would be a lost message.
final class ClearQueueMsg extends Msg {
  const ClearQueueMsg();
}

/// SIGINT press 1 of the double-press contract (issue #830): the host's
/// SIGINT handler resolved [SigintAction.interruptAndStay] and stays
/// alive — the model clears the composer (idle only) and arms the dim
/// `press ctrl+c again to exit` footer hint, which the next keypress
/// clears. The raw/kitty KeyMsg path never sees this message: it resolves
/// the shared policy directly in the model.
final class InterruptArmedMsg extends Msg {
  const InterruptArmedMsg();
}

/// The double-press window ran out (issue #830): the dim footer hint goes
/// away and the next ctrl+c is a fresh press 1. Scheduled as a Cmd when a
/// press 1 arms, `window` later — an armed hint must never outlive the
/// window it describes. [generation] stamps the arm that scheduled the
/// timer: a stale timer from a previous arm must never kill a freshly
/// re-armed window (re-review regression fix).
final class CtrlCWindowExpiredMsg extends Msg {
  const CtrlCWindowExpiredMsg([this.generation = 0]);
  final int generation;
}

/// Message opening the interactive prompt zone (ask/secret/approval).
final class OpenPromptMsg extends Msg {
  OpenPromptMsg(this.spec, this.completer);
  final TuiPromptSpec spec;
  final Completer<TuiPromptAnswer?> completer;
}

/// Message opening or refreshing the agents-hub overlay (issue #277).
final class HubStateMsg extends Msg {
  HubStateMsg(this.state, {this.refreshOnly = false});
  final FaHubState state;

  /// Refresh-only push (issue #382): the model drops it while the overlay
  /// is closed — background events may refresh an open hub, never open one.
  final bool refreshOnly;
}

/// Message hiding the agents-hub overlay (issue #277).
/// Internal: shared across the fa_tui facade files.
@internal
final class CloseHubMsg extends Msg {
  const CloseHubMsg();
}
