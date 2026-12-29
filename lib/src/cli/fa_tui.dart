import 'dart:async';
import 'dart:math' as math;
import 'dart:io'
    show IOSink, Platform, Process, ProcessException, ProcessResult, stdin;

// The composer's editor types come from the vendored tui_editor.dart
// (issue #613): hosted dart_tui exports none, so this file compiles
// against BOTH resolutions.
import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'termios_guard.dart' show kTermiosClearArgs;
import 'ansi_markdown.dart';
import 'agent_hub_tui.dart';
import 'tui_editor.dart';
import 'tui_hit_regions.dart';
import 'tui_prompt.dart';
import 'tui_status_line.dart' show StatusLineRoleKey;
import 'tui_theme.dart';
import 'tui_chrome.dart';
import 'termios_guard.dart' show SttyRunner;
import 'tui_repl.dart' show MenuItem, QueuedMessage, TuiProgramHooks;
import 'system_notice_render.dart';
import '../viewport/follow_mode.dart';
import 'tui_text_width.dart' show tuiFitWidth, tuiTextWidth;
import 'paste_image.dart';
import 'sigint_action.dart';
import 'subagent_board.dart';

// The kaomoji thinking-indicator data (issue #1374) is shared with the
// app/web hosts — ONE pure-Dart source the busy row renders from. The
// export keeps the face set/palette names visible to every importer of
// this library (the facade's sibling libraries use them through their
// fa_tui.dart import).
import '../kaomoji_faces.dart';
export '../kaomoji_faces.dart';

import 'fa_tui_rows.dart';
export 'fa_tui_rows.dart';
import 'fa_tui_viewport.dart';
export 'fa_tui_viewport.dart';
export 'fa_tui_slash_menu.dart';
export 'fa_tui_picker.dart';
export 'fa_tui_paste.dart';
import 'fa_tui_mouse.dart';
export 'fa_tui_mouse.dart';
export 'fa_tui_keys.dart';
export 'fa_tui_composer_wrap.dart';
import 'fa_tui_composer.dart';
export 'fa_tui_composer.dart';
import 'fa_tui_render.dart';
export 'fa_tui_render.dart';

import 'fa_tui_callbacks.dart';
export 'fa_tui_callbacks.dart';

import 'fa_tui_messages.dart';
export 'fa_tui_messages.dart';
import 'fa_tui_heartbeat.dart';
export 'fa_tui_heartbeat.dart';
export 'fa_tui_interrupt.dart';
export 'fa_tui_hub.dart';
export 'fa_tui_theme_swap.dart';
import 'fa_tui_controller_io.dart';
export 'fa_tui_controller_io.dart';
import 'fa_tui_kaomoji.dart';
export 'fa_tui_kaomoji.dart';
export 'fa_tui_busy.dart';
export 'fa_tui_subagent_board.dart';
import 'fa_tui_dispatch.dart';
export 'fa_tui_dispatch.dart';
import 'fa_tui_actions.dart';
export 'fa_tui_actions.dart';

typedef ModelCmdPair = (Model, Cmd?);

// Record type aliases (issue #1997, crap4dart record gates): the update
// pipeline and the composer/viewport geometry shapes are declared once,
// here, and referenced by name — record literals stay legal values, and
// `.$N` accesses destructure into locals at the boundary.

/// The internal update-pipeline pair: the next model + an optional
/// follow-up command. The public [FaTuiModel.update] override keeps the
/// framework's exact positional `(Model, Cmd?)`; every internal handler
/// declares this alias.
typedef UiUpdate = (Model, Cmd?);

/// The [UiUpdate] pair when the model is statically [FaTuiModel].
typedef FaTuiUpdate = (FaTuiModel, Cmd?);

/// Output-append result: the (possibly rewritten) lines and how many
/// head lines the history trim dropped.
typedef OutputAppend = (List<String>, int);

/// The input text soft-wrapped, plus the cursor's row/column inside it.
typedef WrappedInput = (List<String>, int, int);

/// A menu item window (start inclusive, end exclusive).
typedef MenuWindow = (int, int);

/// The composer input window (visible rows, first painted row).
typedef InputWindow = (int, int);

/// A cursor position (row within the window, cell column).
typedef CursorCell = (int, int);

/// The held follow anchor after a head trim (anchor line, scroll offset).
typedef HeldAnchor = (int, int);

/// Hidden-rows accounting for the scroll indicators (above, below).
typedef FoldAccount = (int above, int below);

/// A waiting-row timer (due-at epoch ms, one-line preview).
typedef WaitingTimer = ({int dueMs, String preview});

/// One rendered status-band span (text, role style key).
typedef StatusSpan = (String, StatusLineRoleKey);

/// The queue block's progressive yield (visible, header, hint).
typedef QueueYield = (int, bool, bool);

/// Translates the (web-safe) headless test hooks into dart_tui program
/// options: a scripted key byte stream replaces stdin, the rendered frames
/// go to the given byte consumer, and the OS signal handler stays off (the
/// test runner owns the signals). Empty without hooks.
List<ProgramOption> _programHookOptions(TuiProgramHooks? hooks) {
  if (hooks == null) return const [];
  return [
    if (hooks.input != null) withInput(hooks.input),
    if (hooks.output != null) withOutput(IOSink(hooks.output!)),
    if (hooks.width != null && hooks.height != null)
      withWindowSize(hooks.width!, hooks.height!),
    withoutSignalHandler(),
  ];
}

/// The session TUI theme (issue #279) supplies every palette escape;
/// width math in the view always uses the raw strings — escapes are
/// added only at write time. Byte-identical to the historical site
/// palette (teal #5eead4, indigo #818cf8) under the default theme.
/// Internal: shared across the fa_tui facade files.
@internal
String faTuiAccent(String s) => tuiAccent(s);

/// Internal: shared across the fa_tui facade files.
@internal
String faTuiAccent2(String s) => tuiAccent2(s);

/// Internal: shared across the fa_tui facade files.
@internal
String faTuiAccent2Plain(String s) => tuiAccent2Soft(s);

/// Internal: shared across the fa_tui facade files.
@internal
String faTuiDim(String s) => tuiDim(s);

/// The composer gutter / chrome border color (#806 band composer).
/// Internal: shared across the fa_tui facade files.
@internal
String faTuiBorderMuted(String s) => FaThemeController.instance.borderMuted(s);

/// The omp prompt gutter (band.ts `defaultPromptGutter`): the first
/// composer row's leading cue in the border color; continuation rows
/// indent by the same width (omp `gutter.continuation`).
/// Internal: shared across the fa_tui facade files.
@internal
const String faTuiComposerGutter = '╰─ ';

/// `tuiTextWidth('╰─ ')` — narrow-cell box glyphs + one space.
/// Internal: shared across the fa_tui facade files.
@internal
const int faTuiComposerGutterWidth = 3;

/// Memoized markdown+wrap pass over [FaTuiModel.outputLines]. Formatting is
/// O(transcript) (regex-heavy markdown plus ANSI-safe wrapping) and used to
/// run two to four times PER event (update handler, `echoEndRow`, view),
/// which made wheel scrolling and streaming visibly stutter. The result is
/// shared across model copies and recomputed only when the source list
/// (identity — every mutation path builds a new list) or the width changes,
/// so scrolling and re-renders stay O(1) in markdown work. [lineStartRows]
/// maps a raw line index to its first physical row so the sticky echo math
/// is O(1) as well.
/// Internal: shared across the fa_tui facade files.
@internal
final class WrapCache {
  /// The [FaTuiModel.outputLines] instance the pass ran on.
  List<String>? source;
  int width = -1;
  List<String> rows = const [];

  /// `lineStartRows[i]` = first wrapped row of raw line `i`; the final entry
  /// is the total row count (sentinel for end-of-buffer calculations).
  List<int> lineStartRows = const [0];

  /// The persistent incremental formatter bound to [width]. An append now
  /// costs O(delta) instead of one full markdown+wrap pass over the whole
  /// bounded history on every coalesced streaming flush — measured at
  /// 26.96 ms/pass over a 2000-line history before this (see
  /// docs/performance-cli-tui.md). A width change starts a fresh session;
  /// its rebuild path IS the legacy byte-exact pass.
  /// Internal: shared across the fa_tui facade files.
  @internal
  TranscriptMarkdown? tx;
}

/// Physical rows in [s] — identical to `s.split('\n').length`, minus the
/// per-frame `List<String>` allocation. Used by the view assembly for cursor
/// row math on every rendered frame.
/// Internal: shared across the fa_tui facade files.
@internal
int faTuiLineCount(String s) {
  var n = 1;
  var start = 0;
  for (;;) {
    final i = s.indexOf('\n', start);
    if (i < 0) break;
    n++;
    start = i + 1;
  }
  return n;
}

/// Sentinel for nullable copyWith fields (distinguishes "keep" from "set
/// null").
const Object _unset = Object();

/// The dart_tui model backing the Fa interactive REPL.
final class FaTuiModel extends Model {
  FaTuiModel({
    required this.callbacks,
    required this.isExited,
    this.prompt,
    this.outputLines = const [],
    TuiLineEditor? editor,
    this.scrollOffset = 0,
    this.follow = const FollowMode.live(),
    this.heldAnchorLine = -1,
    this.menuOpen = false,
    this.menuModelMode = false,
    this.menuSelected = 0,
    this.menuTokenStart = -1,
    this.modelFilter = '',
    this.menuItems = const [],
    this.menuAllItems = const [],
    this.pickerId = '',
    this.pickerTitle = '',
    this.termWidth = 80,
    this.termHeight = 24,
    this.busy = false,
    this.busyStartedAtMs = -1,
    this.busyPhase = '',
    this.busySource = '',
    this.busyLastEventMs = -1,
    this.runStalled = false,
    this.mouseCapture = true,
    this.forceSyncUpdates = false,
    this.spinnerFrame = 0,
    this.kaomojiFace = 0,
    int Function(int max)? kaomojiPick,
    this.stickyLines = const [],
    this.stickyIndex = -1,
    this.stickyEchoLineCount = 0,
    this.bootAnchorLine = 0,
    this.queue = const [],
    this.attachments = const [],
    this.inputHistory = const [],
    this.historyIndex = -1,
    this.historyDraft,
    this.scheduledCount = 0,
    this.scheduledNextDueMs = -1,
    this.jobBoardLines = const [],
    this.subagentBoardRows = const [],
    this.progressThinkingStartedAtMs = -1,
    this.progressThinkingChars = 0,
    this.progressThinkingLines = const [],
    this.progressPreparingLines = const [],
    this.providerLivenessSeconds = 60,
    this.waitingJobs = const [],
    this.waitingTimers = const [],
    this.waitingLostJobs = 0,
    this.waitingRegistryNotice,
    this.scheduledTickPending = false,
    this.frameNonce = 0,
    this.hub,
    SigintPolicy? sigintPolicy,
    this.ctrlCArmed = false,
    this.ctrlCGeneration = 0,
    DateTime Function()? now,
  }) : nowFn = now ?? DateTime.now,
       kaomojiPick = kaomojiPick ?? defaultKaomojiPick,
       sigintPolicy = sigintPolicy ?? SigintPolicy(),
       editor = editor ?? const TuiLineEditor.empty();

  final FaTuiCallbacks callbacks;
  final bool Function() isExited;

  /// The interactive prompt zone (ask/secret/approval) rendered in place of
  /// the input zone while the agent needs a decision from the user; null
  /// outside prompt mode.
  final TuiPromptState? prompt;

  /// Completer for the active prompt zone, filled when it resolves so the
  /// host's [FaTuiController.openPrompt] future can complete.
  /// Internal: shared across the fa_tui facade files.
  @internal
  Completer<TuiPromptAnswer?>? promptCompleter;

  /// Issue #1067: when the last pasteboard probe fired — one probe per
  /// paste gesture (window in `_pasteboardGestureWindowMs`).
  /// Internal: shared across the fa_tui facade files.
  @internal
  int pasteboardProbeFiredAtMs = -1;

  final List<String> outputLines;

  /// The readline-grade line editor (issue #275 scope 3): single source of
  /// truth for the composer text + caret, carrying the per-session
  /// kill-ring and grouped undo (E4: the ring survives submissions —
  /// the model lives for the whole session).
  final TuiLineEditor editor;

  String get inputText => editor.text;
  int get cursor => editor.cursor;

  /// The open agents-hub overlay state (issue #277); null when closed.
  final FaHubState? hub;

  /// Fired on every WindowSizeMsg the model processes (gh-1433 E8): the
  /// controller attaches a hook here so its width seam tracks the LIVE
  /// program size. The boot model's `termWidth` is only a fallback —
  /// without this hook a desktop window at any real size rendered the
  /// hub's cards and overlays at the stale boot width.
  void Function(int width, int height)? onResized;

  /// The double-press Ctrl+C contract (issue #830). The host passes the
  /// process-wide instance so the SIGINT path (bin/fah.dart) and this
  /// KeyMsg path resolve ONE window state (ACX.5); the default builds a
  /// policy on this model's own clock ([now]) so model-driven tests get
  /// injectable time for free.
  final SigintPolicy sigintPolicy;

  /// Press 1 landed inside the window: the prompt-zone footer row shows
  /// the dim [kCtrlCExitHint] instead of the status line until the next
  /// keypress.
  final bool ctrlCArmed;

  /// Double-press window generation: bumped on every press-1 arm. The
  /// expiry timer stamps its arm's generation, so a stale timer from a
  /// previous arm can never kill a freshly re-armed window (issue #830
  /// re-review regression fix — press 2 silently stopped exiting).
  final int ctrlCGeneration;

  /// Persistent viewport scroll offset (0 = top). Snapped to the bottom on
  /// new output while [followTail] holds; kept (clamped) otherwise.
  final int scrollOffset;

  /// The follow-mode state (gh-1439): `live` snaps new output to the
  /// bottom; `held` (user scrolled up) keeps the window anchored while
  /// arrivals count into [FollowMode.unseen] — the `● N new` counter on
  /// the rule row. Only USER scrolling changes it (wheel/PgUp detach,
  /// wheel-to-bottom / PgDn into the near-bottom band re-arm — the shared
  /// [FollowMode] classifier decides); transient viewport shrinkage
  /// (picker menu, busy row, queue) never does. Held carries a
  /// transcript-line anchor ([heldAnchorLine]) so trims and resizes
  /// re-anchor the same logical position (E1/E2).
  final FollowMode follow;

  /// Auto-follow latch: new output snaps the viewport to the bottom. Only
  /// USER scrolling changes it (wheel/arrows detach, scrolling back to the
  /// exact bottom re-attaches) — transient viewport shrinkage (picker menu,
  /// busy row, queue) must NOT detach it, which the old per-event
  /// `offset >= bottom` check got wrong: opening a picker broke follow
  /// until the user scrolled to the bottom by hand.
  bool get followTail => follow.isLive;

  /// While held: the transcript LINE anchored at the window's top edge
  /// (gh-1439 E1/E2) — trims shift it by the cut, resizes recompute the
  /// wrapped row through the new wrap, so the user keeps reading the same
  /// logical position. -1 when live (no anchor).
  final int heldAnchorLine;
  final bool menuOpen;
  final bool menuModelMode;
  final int menuSelected;

  /// Where the completed token starts inside [inputText] (issue #275):
  /// 0 for a slash command line, the offset after '@' or the shell-word
  /// start for path completion. -1 = no token (whole-input replace on
  /// accept, the legacy slash/picker behavior).
  final int menuTokenStart;
  final String modelFilter;
  final List<MenuItem> menuItems;

  /// The picker's full unfiltered item list — the local type-to-filter base
  /// for generic pickers (the `models` picker rebuilds via
  /// [FaTuiCallbacks.buildModelMenu] instead). Empty outside picker mode.
  final List<MenuItem> menuAllItems;

  /// Identifies the active picker: 'models' for the model picker (typing
  /// filters via [FaTuiCallbacks.buildModelMenu]), anything else for a
  /// generic host picker (static items, selection via
  /// [FaTuiCallbacks.onPickerSelected]). Empty outside picker mode.
  final String pickerId;
  final String pickerTitle;
  final int termWidth;
  final int termHeight;

  /// Whether a run is streaming; drives the animated thinking indicator.
  final bool busy;

  /// When the current busy stretch started (epoch ms; -1 while idle) — the
  /// busy row shows the elapsed seconds so a wedged endpoint is visible
  /// instead of looking like a frozen UI.
  final int busyStartedAtMs;

  /// Post-answer phase label overriding the generic "Working…" while set
  /// ("Compacting context…", "Extracting memory…"); cleared whenever a
  /// busy stretch ends so the next run starts generic.
  final String busyPhase;

  /// Provenance tag of the current busy stretch ('run', 'submit', …).
  final String busySource;

  /// Last activity timestamp while busy (any non-tick message). Feeds the
  /// "quiet Nm" hint and the watchdog.
  final int busyLastEventMs;

  /// Whether the run is currently wedged (issue #514): pushed by the
  /// host's wedge watchdog (heartbeat silent past `steeringStaleAfter`)
  /// — the busy row's `Stalled…` label reads this instead of guessing
  /// from TUI output activity.
  final bool runStalled;

  /// Pending scheduled follow-up messages (`schedule_message` records this
  /// instance can still deliver); 0 hides the indicator row (issue #115).
  final int scheduledCount;

  /// Earliest pending due time (epoch ms; -1 unknown) — rendered as the
  /// "next in 25m" suffix.
  final int scheduledNextDueMs;

  /// The background-job board's live region (issue #429): summary lines +
  /// live rows, dim, above the busy row. Empty hides the region.
  final List<String> jobBoardLines;

  /// The subagent status board's live region (gh-1415): one compact line
  /// per subagent (state, name, age, cost), pre-rendered by the host's
  /// TaskBoardRegion. Empty hides the region (quiet zero — AC4).
  final List<SubagentBoardRow> subagentBoardRows;

  /// The live progress region's thinking-zone stamp (gh-2851): the open
  /// thinking window's start (epoch ms; negative hides the zone) and
  /// accumulated char count. The header elapsed renders from the stamp at
  /// frame time, so it advances during a provider silence.
  final int progressThinkingStartedAtMs;
  final int progressThinkingChars;

  /// The live progress region's rolling tail lines (gh-2851 AC1) and
  /// in-flight tool prepare rows (AC4) — host-sanitized, pre-rendered.
  final List<String> progressThinkingLines;

  /// One `Preparing <tool>` row per model-phase tool call, cleared per
  /// call at its execution start (the running card takes over).
  final List<String> progressPreparingLines;

  /// The provider-silence threshold for the live region's
  /// `waiting for provider… Ns` line (gh-2851 AC5): seconds without a real
  /// message while busy; 0 disables; wired from
  /// `waiting.toolLivenessSeconds` by the host.
  final int providerLivenessSeconds;

  /// The visible-waiting row state (issue #450): purposes of the running
  /// background jobs and the armed self-wake timers (due epoch ms +
  /// preview), pushed by the host on every waiter enter/leave. The row
  /// renders only while idle — the busy row owns the screen while working.
  final List<String> waitingJobs;
  final List<WaitingTimer> waitingTimers;

  /// Background jobs the previous run of this session left running — the
  /// honesty note under the waiting row after a restart.
  final int waitingLostJobs;

  /// The surfaced registry-lock failure (issue #2266 AC2): the named
  /// text of a manifest mutation skipped at the queued-wait bound,
  /// rendered as a dim note under the waiting rows until cleared.
  final String? waitingRegistryNotice;

  /// Whether a [ScheduledTickMsg] timer is outstanding (issue #213) — the
  /// guard that keeps the countdown chain at one pending timer max.
  final bool scheduledTickPending;

  /// Clock seam (issue #213 tests): the scheduled-row ETA and the tick
  /// delay read this instead of [DateTime.now] directly.
  final DateTime Function() nowFn;

  /// Whether the TUI captures the mouse (wheel scrolling) instead of
  /// leaving it to the terminal's native text selection. Default on: the
  /// session lives in the alternate screen with no terminal scrollback, so
  /// without capture a two-finger scroll does nothing. Selection still
  /// works through the bypass modifier (Shift); `FA_TUI_MOUSE=0` opts out.
  final bool mouseCapture;

  /// Force DEC 2026 synchronized output ON at boot (`FA_TUI_SYNC=1`):
  /// [init] emits a synthetic capability report the program consumes
  /// exactly like a terminal's DECRQM answer — public API on the hosted
  /// package and the vendored fork alike, replacing the fork-only
  /// `withSyncUpdates` ProgramOption (issue #613).
  final bool forceSyncUpdates;

  /// The busy-row tick counter: +1 per [SpinnerTickMsg] (100 ms apart).
  /// No longer a frame index — the face lives in [kaomojiFace]; this
  /// counter only drives the swap cadence ([kKaomojiSwapTicks], #1374).
  final int spinnerFrame;

  /// Index into [kKaomojiFaces] — the face the busy row shows. Picked
  /// randomly at busy start and re-picked (never the same face) every
  /// [kKaomojiSwapTicks] ticks (~0.9 s) while the run streams (issue
  /// #1374). Not a rotation: the pick is random via [kaomojiPick].
  final int kaomojiFace;

  /// The face-picker seam (issue #1374 tests): returns an index in
  /// `0…max-1`. Defaults to a process-random pick; tests inject a
  /// deterministic function instead of seeding [math.Random] at the
  /// call sites.
  final int Function(int max) kaomojiPick;

  /// The last submitted user echo (rule + first input line), pinned to the
  /// top of the viewport while a run streams and the echo itself has
  /// scrolled out of view — Copilot's sticky user message for long answers.
  final List<String> stickyLines;

  /// Index into [outputLines] where the sticky echo starts; -1 when unset.
  final int stickyIndex;

  /// History lines the echo occupies (rule + input lines + trailing blank),
  /// set at submit time; the sticky pins only when these rows have fully
  /// scrolled out of view.
  final int stickyEchoLineCount;

  /// The resumed boot's replay anchor (issue #446 wave-14): the LOGICAL
  /// line index of the restored session's first row. While following and
  /// the glass overflows, the window anchors here — the banner rides the
  /// fold under the #827 indicator. 0 = no boot anchor (plain bottom
  /// follow). Cleared by the first live submit and by any user scroll.
  final int bootAnchorLine;

  /// Messages typed while a run streams (kimi-cli's queue): Enter enqueues
  /// a follow-up, ↑ pops the last one back into the input, ctrl+x deletes
  /// it, ctrl+s steers everything into the running agent, and the host
  /// drains them as separate turns afterwards. [QueuedMessage.steer] rows
  /// interrupt at the next step boundary (the soft-yield steering path)
  /// and render badged; plain rows wait for the run to settle.
  final List<QueuedMessage> queue;

  /// Clipboard images attached via Ctrl+V, waiting in the composer as
  /// chips; consumed by the next plain submit (slash/bang commands keep
  /// them), rendered above the input frame.
  final List<TuiImageAttachment> attachments;

  /// Submitted non-empty lines, oldest first (shell-style input history).
  /// Slash and bang commands are not recorded — ↑ recalls MESSAGES.
  final List<String> inputHistory;

  /// The browsed history index, or -1 when editing fresh text (not
  /// browsing). Any edit resets it to -1.
  final int historyIndex;

  /// The input stashed when history browsing started, restored when the
  /// user browses back down past the newest entry.
  final String? historyDraft;

  /// Monotonic frame counter, bumped by every `copyWith` (i.e. every model
  /// change). The view mixes it into the cursor line's invisible SGR suffix
  /// so the row carrying the cursor-home escape differs on EVERY content
  /// change — dart_tui's row diff only re-emits the home sequence when that
  /// row changed, and a static suffix stranded the cursor mid-history after
  /// a lone output append while idle (spinner ticks only vary it while
  /// busy).
  final int frameNonce;

  /// Shared markdown+wrap memo (see [WrapCache]); `copyWith` hands the same
  /// instance to the next model version so unchanged content never
  /// re-formats.
  /// Internal: shared across the fa_tui facade files.
  @internal
  var wrapCache = WrapCache();

  /// Formatted sticky-echo rows: view() runs on every painted frame, and
  /// during streaming that means keystroke-rate forced paints — re-running
  /// markdown formatting over the whole echoed prompt each time made
  /// typing cost O(echo lines). The echo only changes when the user
  /// submits, so the cache is keyed by its content and width.
  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String> stickyFmtRows = const [];

  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String>? stickyFmtSource;

  /// Internal: shared across the fa_tui facade files.
  @internal
  int? stickyFmtWidth;

  /// Hit-regions of the LAST RENDERED frame + press/drag router (issue
  /// #278): input plumbing, NOT model state; view() rebuilds the registry
  /// (E2), copyWith carries all three (press survives copies, hint once).
  /// Internal: shared across the fa_tui facade files.
  @internal
  TuiHitRegionRegistry hitRegions = TuiHitRegionRegistry();

  /// Internal: shared across the fa_tui facade files.
  @internal
  TuiMouseRouter mouseRouter = TuiMouseRouter();

  /// Whether the E4 degrade hint already printed this session.
  /// Internal: shared across the fa_tui facade files.
  @internal
  bool mouseHintShown = false;

  FaTuiModel copyWith({
    TuiPromptState? prompt,
    bool clearPrompt = false,
    List<String>? outputLines,
    String? inputText,
    int? cursor,
    TuiLineEditor? editor,
    int? scrollOffset,
    FollowMode? follow,
    int? heldAnchorLine,
    bool? menuOpen,
    bool? menuModelMode,
    int? menuSelected,
    int? menuTokenStart,
    String? modelFilter,
    List<MenuItem>? menuItems,
    List<MenuItem>? menuAllItems,
    String? pickerId,
    String? pickerTitle,
    int? termWidth,
    int? termHeight,
    bool? busy,
    int? busyStartedAtMs,
    String? busyPhase,
    String? busySource,
    int? busyLastEventMs,
    bool? mouseCapture,
    bool? forceSyncUpdates,
    int? spinnerFrame,
    int? kaomojiFace,
    List<String>? stickyLines,
    int? stickyIndex,
    int? stickyEchoLineCount,
    int? bootAnchorLine,
    List<QueuedMessage>? queue,
    List<TuiImageAttachment>? attachments,
    List<String>? inputHistory,
    int? historyIndex,
    int? scheduledCount,
    int? scheduledNextDueMs,
    List<String>? jobBoardLines,
    List<SubagentBoardRow>? subagentBoardRows,
    int? progressThinkingStartedAtMs,
    int? progressThinkingChars,
    List<String>? progressThinkingLines,
    List<String>? progressPreparingLines,
    int? providerLivenessSeconds,
    List<String>? waitingJobs,
    List<WaitingTimer>? waitingTimers,
    int? waitingLostJobs,
    Object? waitingRegistryNotice = _unset,
    bool? scheduledTickPending,
    bool? runStalled,
    Object? historyDraft = _unset,
    FaHubState? hub,
    bool clearHub = false,
    bool? ctrlCArmed,
    int? ctrlCGeneration,
  }) {
    final copy = FaTuiModel(
      callbacks: callbacks,
      isExited: isExited,
      prompt: clearPrompt ? null : (prompt ?? this.prompt),
      outputLines: outputLines ?? this.outputLines,
      editor:
          editor ??
          (inputText == null && cursor == null
              ? this.editor
              : this.editor.withBuffer(
                  TuiLineBuffer(
                    inputText ?? this.inputText,
                    cursor ?? this.cursor,
                  ),
                )),
      scrollOffset: scrollOffset ?? this.scrollOffset,
      follow: follow ?? this.follow,
      heldAnchorLine: heldAnchorLine ?? this.heldAnchorLine,
      menuOpen: menuOpen ?? this.menuOpen,
      menuModelMode: menuModelMode ?? this.menuModelMode,
      menuSelected: menuSelected ?? this.menuSelected,
      menuTokenStart: menuTokenStart ?? this.menuTokenStart,
      modelFilter: modelFilter ?? this.modelFilter,
      menuItems: menuItems ?? this.menuItems,
      menuAllItems: menuAllItems ?? this.menuAllItems,
      pickerId: pickerId ?? this.pickerId,
      pickerTitle: pickerTitle ?? this.pickerTitle,
      runStalled: runStalled ?? this.runStalled,
      termWidth: termWidth ?? this.termWidth,
      termHeight: termHeight ?? this.termHeight,
      busy: busy ?? this.busy,
      busyStartedAtMs: busyStartedAtMs ?? this.busyStartedAtMs,
      busyPhase: busyPhase ?? this.busyPhase,
      busySource: busySource ?? this.busySource,
      busyLastEventMs: busyLastEventMs ?? this.busyLastEventMs,
      mouseCapture: mouseCapture ?? this.mouseCapture,
      forceSyncUpdates: forceSyncUpdates ?? this.forceSyncUpdates,
      spinnerFrame: spinnerFrame ?? this.spinnerFrame,
      kaomojiFace: kaomojiFace ?? this.kaomojiFace,
      // copyWith cannot override the picker seam; this re-supplies the
      // FIELD so an injected kaomojiPick survives every copy (dropping it
      // would reset deterministic tests to the random default).
      kaomojiPick: kaomojiPick,
      stickyLines: stickyLines ?? this.stickyLines,
      stickyIndex: stickyIndex ?? this.stickyIndex,
      stickyEchoLineCount: stickyEchoLineCount ?? this.stickyEchoLineCount,
      bootAnchorLine: bootAnchorLine ?? this.bootAnchorLine,
      queue: queue ?? this.queue,
      attachments: attachments ?? this.attachments,
      inputHistory: inputHistory ?? this.inputHistory,
      historyIndex: historyIndex ?? this.historyIndex,
      scheduledCount: scheduledCount ?? this.scheduledCount,
      scheduledNextDueMs: scheduledNextDueMs ?? this.scheduledNextDueMs,
      jobBoardLines: jobBoardLines ?? this.jobBoardLines,
      subagentBoardRows: subagentBoardRows ?? this.subagentBoardRows,
      progressThinkingStartedAtMs:
          progressThinkingStartedAtMs ?? this.progressThinkingStartedAtMs,
      progressThinkingChars:
          progressThinkingChars ?? this.progressThinkingChars,
      progressThinkingLines:
          progressThinkingLines ?? this.progressThinkingLines,
      progressPreparingLines:
          progressPreparingLines ?? this.progressPreparingLines,
      providerLivenessSeconds:
          providerLivenessSeconds ?? this.providerLivenessSeconds,
      waitingJobs: waitingJobs ?? this.waitingJobs,
      waitingTimers: waitingTimers ?? this.waitingTimers,
      waitingLostJobs: waitingLostJobs ?? this.waitingLostJobs,
      // Sentinel, not `??`: a successful push must be able to CLEAR the
      // surfaced lock failure (issue #2266), not re-supply the old text.
      waitingRegistryNotice: waitingRegistryNotice == _unset
          ? this.waitingRegistryNotice
          : waitingRegistryNotice as String?,
      scheduledTickPending: scheduledTickPending ?? this.scheduledTickPending,
      now: nowFn,
      historyDraft: historyDraft == _unset
          ? this.historyDraft
          : historyDraft as String?,
      hub: clearHub ? null : (hub ?? this.hub),
      sigintPolicy: sigintPolicy,
      ctrlCArmed: ctrlCArmed ?? this.ctrlCArmed,
      ctrlCGeneration: ctrlCGeneration ?? this.ctrlCGeneration,
      // Every copy is a new model state: bump the frame nonce so the view's
      // cursor line always differs after a change (see [frameNonce]).
      frameNonce: frameNonce + 1,
    );
    copy.wrapCache = wrapCache;
    copy.stickyFmtRows = stickyFmtRows;
    copy.stickyFmtSource = stickyFmtSource;
    copy.stickyFmtWidth = stickyFmtWidth;
    copy.promptCompleter = promptCompleter;
    copy.pasteboardProbeFiredAtMs = pasteboardProbeFiredAtMs;
    copy.hitRegions = hitRegions;
    copy.mouseRouter = mouseRouter;
    copy.mouseHintShown = mouseHintShown;
    // gh-1433 E8: the live-width seam must survive copies — update()
    // returns a copyWith copy and the program swaps to it on almost
    // every message (the busy-heartbeat alone re-copies); a dropped
    // hook would freeze the hub cards at the boot width after the
    // first resize.
    copy.onResized = onResized;
    return copy;
  }

  @override
  Cmd? init() =>
      forceSyncUpdates ? () => ModeReportMsg(mode: 2026, value: 1) : null;

  @override
  ModelCmdPair update(Msg msg) {
    // Activity heartbeat for the busy row: any real message while busy
    // (stream deltas, tool rows, key input) proves the stretch is alive;
    // only spinner ticks and busy bookkeeping are excluded. The stamp
    // reads the model's clock seam (nowFn) — the gh-2851 silence
    // liveness renders from this stamp, and pinned-clock tests must see
    // the same value the renderer sees.
    final FaTuiModel self =
        (busy &&
            msg is! SpinnerTickMsg &&
            msg is! BusyMsg &&
            msg is! RunStalledMsg &&
            msg is! ScheduledTickMsg)
        ? copyWith(busyLastEventMs: nowFn().millisecondsSinceEpoch)
        : this;
    return self.updateWithHeartbeat(msg);
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleOutputMsg(OutputMsg msg) {
    // System-notice blocks and service lines (the compaction report
    // header) render as dim blockquotes, not raw text.
    final displayText = needsSystemNoticeRewrite(msg.text)
        ? renderSystemNoticeLines(msg.text).join('\n')
        : msg.text;
    final (newLines, cut) = _appendOutput(
      outputLines,
      displayText,
      msg.newline,
    );
    final next = copyWith(
      outputLines: newLines,
      // A head trim shifts every transcript index — the pin (#827).
      bootAnchorLine: bootAnchorShiftedBy(cut),
      stickyIndex: stickyShiftedBy(cut),
    );
    // Held (gh-1439): the append is COUNTED, never shown by force — the
    // window re-anchors to the same transcript line (E1: a head trim
    // shifts the anchor by the cut; the wrapped-row offset is recomputed
    // from the anchor, not preserved raw). Live: today's behavior — the
    // stream owns the window (issue #1348).
    if (followTail) {
      final nextWrapped = next.wrappedLines();
      return (
        next.copyWith(scrollOffset: next.followAnchor(nextWrapped)),
        null,
      );
    }
    final (anchorLine, anchorOffset) = heldAnchorShiftedByCut(cut);
    final reanchored = next.copyWith(
      heldAnchorLine: anchorLine,
      scrollOffset: anchorOffset,
      follow: follow.appended(1),
    );
    return (reanchored, null);
  }

  /// Last-resort busy bracket: a row with zero activity for this long is a
  /// wedge — every arm site has a matching release, so a fire means a bug.
  /// The diagnostic log names the last armer.
  static const busyWatchdogMs = 10 * 60 * 1000;

  /// Test seam: the private [ThemeChangedMsg] (tests drive the model
  /// update loop directly and cannot name the class).
  static Msg themeChangedMsgForTest() => ThemeChangedMsg();

  /// Whether the open menu is the model picker (not the slash menu).
  /// Internal: shared across the fa_tui facade files.
  @internal
  bool get modelPickerOpen => menuOpen && menuModelMode;

  /// gh-1049 test hook: per-row reveal delay for the generic picker, read
  /// from `FA_TUI_PICKER_REVEAL_MS`. 0/unset = the production atomic open.
  ///
  /// Unit-test seam: `Platform.environment` is immutable in-process, so
  /// model-level tests set [pickerRevealDelayMsOverride] instead; null
  /// falls through to the env var (the production default).
  @visibleForTesting
  static int? pickerRevealDelayMsOverride;

  static int get _pickerRevealDelayMs =>
      pickerRevealDelayMsOverride ??
      int.tryParse(Platform.environment['FA_TUI_PICKER_REVEAL_MS'] ?? '') ??
      0;

  /// gh-1374 test hook: the in-process override of the `FA_KAOMOJI_FACE`
  /// pin (env is immutable in-process; resolution — override ?? env,
  /// clamped — lives in [kaomojiFacePin] in fa_tui_kaomoji.dart). Null =
  /// the production random pick.
  /// Internal: shared across the fa_tui facade files.
  @internal
  static int? kaomojiFacePinOverride;

  /// The progressive-reveal open (gh-1049 test hook), or null when the
  /// hook is off (the production atomic open above) or the picker has a
  /// single row. The first frame carries the title + ONE row, every later
  /// frame adds one — the hostile frame-gap condition the PTY screen waits
  /// must survive with content predicates. The selection stays clamped to
  /// the FULL item list so the cursor lands on the initial row once it is
  /// revealed.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate? pickerRevealOpen(OpenPickerMsg msg) {
    final revealMs = _pickerRevealDelayMs;
    if (revealMs <= 0 || msg.items.length <= 1) return null;
    return (
      copyWith(
        menuOpen: true,
        menuModelMode: true,
        modelFilter: '',
        menuItems: msg.items.take(1).toList(),
        menuAllItems: msg.items,
        menuSelected: msg.initialIndex.clamp(
          0,
          msg.items.isEmpty ? 0 : msg.items.length - 1,
        ),
        pickerId: msg.pickerId,
        pickerTitle: msg.title,
      ),
      schedulePickerReveal(revealMs),
    );
  }

  /// The next reveal leg, or null when the hook switched off mid-run
  /// (row-set completeness is the caller's check).
  /// Internal: shared across the fa_tui facade files.
  @internal
  Cmd? pickerRevealNextCmd() {
    final revealMs = _pickerRevealDelayMs;
    if (revealMs <= 0) return null;
    return schedulePickerReveal(revealMs);
  }

  /// ONE implementation of a ctrl+c press for every key path (normal mode
  /// and the hub overlay — issue #830) lives in fa_tui_interrupt.dart, as
  /// do the other double-press members.

  /// Whether [keystroke] carries a command modifier (ctrl/alt/meta/hyper/
  /// super). The dart_tui decoder puts the BASE LETTER into `text` for
  /// control bytes (0x01 → ctrl+a with text 'a'), so a catch-all insert
  /// that trusts `text` prints the letter of every unhandled combo —
  /// macOS Cmd+Left (sends ^A) typed "aaaa" in the composer. Shift is
  /// deliberately NOT blocked: shifted letters arrive as plain runes in
  /// legacy mode and as `shift+<key>` with text under the kitty protocol.
  /// Internal: shared across the fa_tui facade files.
  @internal
  static bool isCommandKeystroke(String keystroke) {
    return keystroke.startsWith('ctrl+') ||
        keystroke.startsWith('alt+') ||
        keystroke.startsWith('meta+') ||
        keystroke.startsWith('hyper+') ||
        keystroke.startsWith('super+');
  }

  /// Normal-mode character insert: the editing cluster's catch-all for
  /// single-character keys.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleCharInsertKey(KeyMsg msg) {
    if (isCommandKeystroke(msg.key)) return (this, null);
    final text = msg.keyEvent.text;
    if (text.isNotEmpty && text.length == 1) {
      return (
        updateMenuForEditedInput(copyWith(editor: editor.insert(text))),
        null,
      );
    }
    return (this, null);
  }

  /// A printable character keystroke, unless it is a command chord.
  /// Internal: shared across the fa_tui facade files.
  @internal
  PromptKey? promptChar(KeyMsg msg) =>
      !isCommandKeystroke(msg.key) && msg.keyEvent.text.length == 1
      ? PromptChar(msg.keyEvent.text)
      : null;

  static bool _isWordBreak(String ch) => ch == ' ' || ch == '\n' || ch == '\t';

  /// The user-message echo: a dim full-width rule above backgrounded input
  /// lines (background stored UNPADDED — the view-time formatter pads it to
  /// the then-current width, and the bg escape marks the lines as pre-styled
  /// so the markdown formatter leaves them alone). Two blank lines follow:
  /// the first is consumed by the run's first output line (thinking or the
  /// `>_Fa` prefix), leaving one visible empty line after the user message.
  ///
  /// Chrome mode (issue #807) drops the rule — the omp bubble band IS the
  /// turn separator — and wraps the input in [tuiUserBubble] (blank band
  /// rows above/below, one leading space per row). The pre-styled contract
  /// is shared: rows carry the bg SGR marker and the view re-pads/repaints.
  /// Internal: shared across the fa_tui facade files.
  @internal
  OutputAppend echoAppend(List<String> lines, String text) {
    if (tuiChromeEnabled) {
      final (appended, cut) = _appendOutput(
        lines,
        tuiUserBubble(text.split('\n')).join('\n'),
        true,
      );
      final (rest, tailCut) = _appendOutput(appended, '', true);
      return (rest, cut + tailCut);
    }
    final rule = faTuiDim('─' * termWidth);
    final styledInput = text.split('\n').map(tuiUserMessageLine).join('\n');
    final (appended, cut) = _appendOutput(lines, '$rule\n$styledInput', true);
    final (rest, tailCut) = _appendOutput(appended, '', true);
    return (rest, cut + tailCut);
  }

  /// Appends [text] as a service line (dim hint/error) and keeps the
  /// pinned-echo index accurate across a head-trim the append may fire
  /// (issue #827).
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiModel appendServiceLine(String text) {
    final (lines, cut) = _appendOutput(outputLines, text, true);
    return copyWith(
      outputLines: lines,
      bootAnchorLine: bootAnchorShiftedBy(cut),
      stickyIndex: stickyShiftedBy(cut),
    );
  }

  /// Submits [text]: echoes the input into the history immediately (no rule
  /// below — the run's thinking/answer flows directly under the user
  /// message), clears the input, snaps the viewport to the bottom, and runs
  /// the host callback.
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiUpdate submit(String text) {
    // The TUI-side /mouse toggle executes locally (never reaches the host,
    // never echoes into history) — including while a run streams, since
    // slash commands bypass the busy queue.
    final mouseCommand = handleMouseCommand(text);
    if (mouseCommand != null) return mouseCommand;
    // Slash/bang commands execute instantly and never consume clipboard
    // chips — they persist for the next real message (E2).
    final keepAttachments = text.startsWith('/') || text.startsWith('!');
    final images = keepAttachments
        ? const <TuiImageAttachment>[]
        : List<TuiImageAttachment>.of(attachments);
    // Empty submits (guided-flow "keep the default" answers) skip the
    // message echo — an empty backgrounded block would read as a glitch.
    if (inputText.isEmpty) {
      return (
        copyWith(
          inputText: '',
          cursor: 0,
          menuOpen: false,
          menuTokenStart: -1,
          attachments: keepAttachments ? null : const [],
        ),
        submitCmd(text, images),
      );
    }
    final (echoed, echoCut) = echoAppend(outputLines, inputText);
    // Shell-style input history: plain messages only (no slash/bang
    // commands), consecutive duplicates collapsed, capped at 100.
    final history = _recordInputHistory(inputHistory, text);
    final (sticky, stickyEchoLineCount) = _pinnedEcho(inputText);
    final cleared = copyWith(
      inputText: '',
      cursor: 0,
      inputHistory: history,
      historyIndex: -1,
      historyDraft: null,
      outputLines: echoed,
      menuOpen: false,
      menuTokenStart: -1,
      stickyLines: sticky,
      // The echo lands at the old length minus the cut the append may
      // have fired — the sticky math shares the exact same index.
      stickyIndex: outputLines.length - echoCut,
      stickyEchoLineCount: stickyEchoLineCount,
      // A live submit dissolves the boot anchor: the window returns to
      // the live edge (issue #1348).
      bootAnchorLine: 0,
      attachments: keepAttachments ? null : const [],
    );
    return (
      // A fresh submit always jumps to the bottom AND re-attaches follow:
      // without it, a latch detached by an earlier scroll-up froze the
      // stream off-screen (and the sticky echo never activated). #1348:
      // the landing spot is the live edge — the echo sits at the BOTTOM
      // above the composer, prior history directly above it.
      cleared.copyWith(
        scrollOffset: cleared.followAnchor(cleared.wrappedLines()),
        follow: const FollowMode.live(),
        heldAnchorLine: -1,
      ),
      submitCmd(text, images),
    );
  }

  /// The pinned echo for long answers (Copilot-style) and its echo-line
  /// count: the first input line, truncated to the width with an ellipsis
  /// marking any remainder — a multi-line message or one simply longer
  /// than a row (a bare long line previously got visually cut without any
  /// marker). The ellipsis is stored PLAIN: the sticky formatter paints it
  /// with the current theme at emit time; a baked dim SGR would freeze the
  /// old palette after a mid-session /theme switch (issue #279 E1).
  /// Chrome mode pins the bubble's leading band rows (issue #807); the
  /// echo grows by the second band row. Pinned rows are pre-styled bubble
  /// rows, so the sticky painter re-themes them like any echo line.
  OutputAppend _pinnedEcho(String text) {
    final firstLine = text.split('\n').first;
    // Cell-width math (issue #859 family): UTF-16 length both mis-measures
    // wide glyphs and can split a surrogate pair mid-echo.
    final budget = termWidth - 3;
    final fits = tuiTextWidth(firstLine) <= budget || termWidth <= 3;
    final shown = fits ? firstLine : tuiFitWidth(firstLine, budget);
    final more = text.contains('\n') || !fits ? ' …' : '';
    final sticky = tuiChromeEnabled
        ? [tuiUserMessageLine(''), tuiUserMessageLine(' $shown$more')]
        : [faTuiDim('─' * termWidth), '${tuiUserMessageLine(shown)}$more'];
    return (sticky, (tuiChromeEnabled ? 3 : 2) + text.split('\n').length);
  }

  /// The input history after recording [text]: plain messages only (no
  /// slash/bang commands), consecutive duplicates collapsed, capped at 100.
  /// Extracted from [submit] to keep its CRAP in budget.
  static List<String> _recordInputHistory(List<String> history, String text) {
    final recordable =
        text.isNotEmpty && !text.startsWith('/') && !text.startsWith('!');
    if (!recordable || (history.isNotEmpty && history.last == text)) {
      return history;
    }
    final next = [...history, text];
    return next.length > 100 ? next.sublist(next.length - 100) : next;
  }

  /// Busy-mode Ctrl+S: steers the queue into the running agent (each
  /// message becomes a separate user turn), echoing them into the history
  /// first. Steering rows go before follow-ups.
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiUpdate steerAll({bool includePending = true}) {
    final messages = [
      if (includePending && inputText.trim().isNotEmpty) inputText.trim(),
      // Steering rows interrupt first; follow-ups keep queue order.
      ...[for (final m in queue.where((m) => m.steer)) m.text],
      ...[for (final m in queue.where((m) => !m.steer)) m.text],
    ];
    if (messages.isEmpty) return (this, null);
    var lines = outputLines;
    var echoCut = 0;
    for (final message in messages) {
      final (appended, cut) = echoAppend(lines, message);
      lines = appended;
      echoCut += cut;
    }
    // A visible receipt: an echoed-but-unanswered message otherwise reads
    // as "sent into the void" while the turn runs (or wedges on a dead
    // endpoint).
    final (receipted, receiptCut) = _appendOutput(
      lines,
      faTuiDim('⤷ steered into the running turn — esc aborts'),
      true,
    );
    lines = receipted;
    echoCut += receiptCut;
    // Steered messages are sent for real — they join the input history.
    var history = inputHistory;
    for (final message in messages) {
      if (message.startsWith('/') || message.startsWith('!')) continue;
      if (history.isEmpty || history.last != message) {
        history = [...history, message];
      }
    }
    if (history.length > 100) {
      history = history.sublist(history.length - 100);
    }
    final cleared = copyWith(
      inputText: '',
      cursor: 0,
      queue: const [],
      inputHistory: history,
      historyIndex: -1,
      historyDraft: null,
      outputLines: lines,
      // Echo/receipt-time head trims shift every anchored index
      // (#827 review): a boot anchor trimmed mid-region would re-qualify
      // for the boot park at a foreign row; the running turn's sticky pin
      // drifts the same way.
      stickyIndex: stickyShiftedBy(echoCut),
      bootAnchorLine: bootAnchorShiftedBy(echoCut),
    );
    return (
      cleared.copyWith(
        scrollOffset: cleared.followAnchor(cleared.wrappedLines()),
        follow: const FollowMode.live(),
        heldAnchorLine: -1,
      ),
      () async {
        await callbacks.onSteer?.call(messages);
        return null;
      },
    );
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  int wordStartBefore(String text, int pos) {
    var i = pos;
    while (i > 0 && _isWordBreak(text[i - 1])) {
      i--;
    }
    while (i > 0 && !_isWordBreak(text[i - 1])) {
      i--;
    }
    return i;
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  int wordEndAfter(String text, int pos) {
    var i = pos;
    while (i < text.length && _isWordBreak(text[i])) {
      i++;
    }
    while (i < text.length && !_isWordBreak(text[i])) {
      i++;
    }
    return i;
  }

  @override
  View view() {
    // Hub overlay: a full-screen modal frame replaces the whole view.
    if (hub != null) {
      return View(
        content: renderHubFrame(
          hub!,
          width: termWidth,
          height: viewportHeight,
          // Press 1 under the overlay (issue #830 review): the composer's
          // status row is covered, so the armed hint takes the hub's own
          // footer hint row until the window expires or input resets it.
          footerHint: ctrlCArmed ? kCtrlCExitHint : null,
        ),
        cursor: null,
        mouseMode: viewMouseMode,
      );
    }
    final b = StringBuffer();
    final plan = framePlanFor(termWidth, termHeight);
    final height = plan.history;
    // Every frame rebuilds the hit-region registry from the current
    // layout — a resize re-derives every rect before the next click can
    // land (issue #278, E2).
    hitRegions.clear();
    final stickyRows = writeStickyEcho(b, plan.sticky);

    // Output history, padded to a fixed height. Markdown is formatted and
    // ANSI-safely wrapped to physical rows (SGR-only output, escapes never
    // cut at wrap points) so streamed text gains styling as closing markers
    // arrive; the pass is memoized in the shared wrap cache, so a frame
    // triggered by scrolling reuses the rows computed on the last change.
    final wrapped = wrappedLines();
    // A following tail rides the CURRENT bottom (issue #496): when the
    // frame squeezes, the viewport shrinks without any history append —
    // only re-clamping here keeps the live edge (the sent echo) on screen
    // instead of stranding the window at a stale offset. Issue #1348: the
    // ride IS the live edge — the window pins to the bottom, so a fresh
    // prompt lands above the composer with prior history above it.
    final offset = followTail
        ? followOffset(wrapped)
        : clampScroll(scrollOffset, wrapped);
    final historyRows = writeHistoryRows(b, height, wrapped, offset);
    writeScrollIndicator(b, wrapped, offset);
    hitRegions.add(
      TuiHitRegion(
        x: 0,
        y: stickyRows,
        w: termWidth,
        h: historyRows + 1,
        kind: TuiRegionKind.scrollback,
      ),
    );
    // The held-mode jump chip (gh-1439) — registered AFTER the scrollback
    // rect so the chip wins the overlap.
    registerJumpLiveRegion(stickyRows, historyRows);

    // Menu above input.
    var row = stickyRows + historyRows + 1;
    row += writeMenu(b, row);

    row += writeBusyAndQueue(b, row, plan);

    // Prompt mode: the prompt zone replaces the entire input zone below it,
    // including the status line. The physical cursor stays HIDDEN the whole
    // time: text inputs render their own inline reverse-video caret
    // (_cursorInputRow), pickers and approvals need no caret at all — the
    // old "home to the bottom of the frame" behavior left a stray bar
    // sitting on the status line while the dialog had focus.
    if (prompt != null) return promptModeView(b);

    // Band composer (#806): the status line attaches as the composer's
    // TOP band (omp band.ts `statusAttachment: "top-band"`) and the
    // legacy bottom rule + dim status footer retire. Prompt mode keeps
    // the legacy layout — the prompt zone replaces the composer, and its
    // status footer is not composer chrome.
    final bandFrame = bandAttached && prompt == null;
    int cursorInputLine;
    int cursorScreenCol;
    if (bandFrame) {
      row += writeStatusBand(b);
      (cursorInputLine, cursorScreenCol) = writeInputLines(b, row, plan);
    } else {
      (cursorInputLine, cursorScreenCol) = writeInputLines(b, row, plan);
      b.writeln(faTuiDim('─' * termWidth));
      // The status line stays plain; the busy indicator lives above the input.
      b.write(statusRow());
    }

    // One snapshot serves both consumers: newline counting for the cursor
    // row math (O(n) scan, ZERO allocations — the old split('\n') built a
    // List<String> of every physical row on every frame just to take its
    // length) and the frame body itself.
    final body = cropToGlass(b.toString());
    // The first input row's screen row. Legacy: the tail is rule + input
    // + bottom rule + status (the last row unterminated), so two painted
    // rows sit below the input block. Band: the band sits ABOVE the
    // input and the input's last row ends the frame unterminated — the
    // first input row is the LAST `plan.input` rows of the body, nothing
    // paints between band and input (the off-by-one homed the caret one
    // row BELOW its text).
    final inputStartRow = bandFrame
        ? faTuiLineCount(body) - plan.input
        : faTuiLineCount(body) - 2 - plan.input;
    final cursorRow = inputStartRow + cursorInputLine;
    // Band mode: the caret aligns with the text AFTER the gutter's cells
    // (zero when the terminal is too narrow to afford the gutter).
    final cursorX = bandFrame
        ? cursorScreenCol + activeGutterWidth
        : cursorScreenCol;
    // Pickers (models, sessions, mode, approval, provider, settings, wizard
    // steps) never show the physical cursor: generic pickers ignore typing
    // entirely, and the models picker's type-to-filter echoes into the
    // picker title ([Select model: …]), not the input line — a caret in the
    // empty input zone would blink nowhere near the text it "edits". The
    // slash menu DOES edit the input line, so it keeps the cursor.
    final pickerOpen = menuOpen && menuModelMode;
    // The caret stays visible in the input zone while a run streams:
    // typing mid-stream is first-class. Visibility itself is ONE rule —
    // the View's cursor field: null hides the physical cursor via the
    // program's DECTCEM (?25l), non-null shows it and the renderer re-homes
    // it after every painting frame (forceHome on any written row/cell).
    // The old escape-smuggled-in-content scheme never reached the wire:
    // the cell renderer parses content into an SGR-only grid and dropped
    // the DECTCEM, leaving the caret stranded on the last painted cell of
    // every picker frame (#510).
    return View(
      content: body,
      cursor: pickerOpen
          ? null
          : Cursor(x: cursorX, y: cursorRow, shape: CursorShape.bar),
      mouseMode: viewMouseMode,
    );
  }

  /// The mouse mode every rendered [View] carries (mouse capture on =
  /// cell-motion tracking for the wheel/click routing).
  /// Internal: shared across the fa_tui facade files.
  @internal
  MouseMode get viewMouseMode =>
      mouseCapture ? MouseMode.cellMotion : MouseMode.none;

  /// Matches a code-fence opener/closer line exactly like the view-time
  /// markdown walk (ansi_markdown.dart `_fenceRe`): parity over the
  /// retained history must agree with what the renderer will compute.
  static final RegExp _fenceLineStart = RegExp(r'^\s*```');

  /// Appends [text] (split on `\n`; the first part merges into the last
  /// line) to [lines], and returns `(result, headCut)` — [headCut] is the
  /// number of lines every stored transcript index must shift by after
  /// the bounded-history trim dropped lines from the head (one less when
  /// the synthetic fence-repair line was prepended, since it occupies the
  /// first retained slot), 0 when no trim fired. Every append path must
  /// shift the anchored indices by it — the pinned sticky echo and the
  /// boot anchor today (issue #827 review; #1348 retired the turn start).
  static OutputAppend _appendOutput(
    List<String> lines,
    String text,
    bool newline,
  ) {
    if (text.isEmpty && !newline) return (lines, 0);
    final result = List.of(lines);
    final parts = text.split('\n');
    if (result.isEmpty) result.add('');
    result[result.length - 1] += parts.first;
    for (var i = 1; i < parts.length; i++) {
      result.add(parts[i]);
    }
    if (newline) result.add('');
    // A streamed paragraph with no trailing newline grows the last line
    // without bound: minutes-long thinking bursts produced HUNDRED-KB
    // lines, and TranscriptMarkdown's (throttled) tail passes re-format +
    // re-wrap the WHOLE line each pass — the event loop stalled in bursts
    // and typing froze. Cap the tail: hard-split an oversized last line
    // into bounded chunks. Soft wrap renders them identically (the text
    // continues at the same cell); only an inline span crossing the rare
    // split point loses its styling into the next chunk.
    const maxTailLineChars = 32 * 1024;
    const tailChunkChars = 16 * 1024;
    if (result.last.length > maxTailLineChars) {
      final tail = result.last;
      result
        ..removeLast()
        ..addAll([
          for (var i = 0; i < tail.length; i += tailChunkChars)
            tail.substring(i, (i + tailChunkChars).clamp(0, tail.length)),
        ]);
    }
    return _trimHistoryHead(result);
  }

  /// Keep the history bounded — but AMORTIZED. Trimming back to exactly
  /// maxLines on EVERY append drops the oldest line each flush, and a
  /// changed first line breaks TranscriptMarkdown's boundary identity, so
  /// once an answer crossed the cap every 50 ms streaming flush paid a
  /// full O(history) formatAll+wrap pass (~27 ms at 2000 lines — over half
  /// the flush budget): constant scroll/typing jank for long answers. A
  /// slack window lets ordinary appends stay on the incremental path; one
  /// batch rebuild per [trimSlack] dropped lines is imperceptible.
  static OutputAppend _trimHistoryHead(List<String> result) {
    const maxLines = 2000;
    const trimSlack = 400;
    if (result.length <= maxLines + trimSlack) return (result, 0);
    // A cut landing inside a fenced code block leaves the retained
    // history with an open fence: the block's closing ``` then toggles
    // the walk OPEN and every markdown line after it renders verbatim
    // (raw **/### walls after a long stream). Count fence lines in the
    // DROPPED head — the state the rebuilt walk starts in — and prepend
    // a synthetic closing fence when it is open. The same trick
    // tui_replay.dart uses for truncated replays.
    final cut = result.length - maxLines;
    var open = false;
    for (var i = 0; i < cut; i++) {
      if (_fenceLineStart.hasMatch(result[i])) open = !open;
    }
    final trimmed = result.sublist(cut);
    if (open) trimmed.insert(0, '```');
    // The synthetic fence line occupies index 0, so every RETAINED line
    // sits one slot lower than after a plain cut — the head shift for
    // stored transcript indices is cut - 1 when the repair fires.
    return (trimmed, open ? cut - 1 : cut);
  }
}

/// Thin wrapper around [Program] that lets [AgentCli] push output and refresh
/// the model picker without knowing dart_tui internals.
/// Reference-counted busy accounting for the TUI spinner: nested
/// acquire/release pairs (a submit bracket around the run's own bracket,
/// slash commands mid-stream) collapse into ONE 0→1 / 1→0 edge for the
/// model, so the elapsed timer and sticky echo survive re-entry, and an
/// unpaired release clamps at zero instead of poisoning the count.

final class BusyDepth {
  var _depth = 0;

  /// The current nesting depth (0 = idle).
  int get depth => _depth;

  /// Records an acquire ([busy] true) or release; returns whether the model
  /// needs a `BusyMsg` (only the 0→1 / 1→0 edge reaches it).
  bool record(bool busy) {
    final next = math.max(0, _depth + (busy ? 1 : -1));
    final edge = (next > 0) != (_depth > 0);
    _depth = next;
    return edge;
  }
}

final class FaTuiController {
  FaTuiController({
    required this.callbacks,
    required this.isExited,
    this.providerLivenessSeconds = 60,
    this.programHooks,
    this.mouseCapture = true,
    this.syncOutput,
    this.sttyRunner,
    SigintPolicy? sigintPolicy,
  }) : sigintPolicy = sigintPolicy ?? SigintPolicy();

  /// The provider-silence threshold for the live progress region's
  /// `waiting for provider… Ns` line (gh-2851 AC5): wired from
  /// `waiting.toolLivenessSeconds` by the host; 0 disables the line.
  final int providerLivenessSeconds;

  final FaTuiCallbacks callbacks;
  final bool Function() isExited;

  /// The double-press Ctrl+C window (issue #830) shared with the host's
  /// SIGINT handler; defaults to a fresh policy when the host does not
  /// pass one.
  final SigintPolicy sigintPolicy;

  /// Whether the TUI captures the mouse (wheel scrolling); when false the
  /// terminal keeps its native text selection. See
  /// [FaTuiModel.mouseCapture].
  final bool mouseCapture;

  /// DEC 2026 synchronized output tri-state: true forces BSU/ESU framing,
  /// false forces legacy writes, null = auto-detect via DECRQM
  /// (`FA_TUI_SYNC`, see [AgentCliConfig.tuiSyncOutput]).
  final bool? syncOutput;

  /// Headless test hooks (scripted key bytes, captured frames) — null in
  /// production, where the program reads stdin and renders to stdout.
  final TuiProgramHooks? programHooks;

  /// Injected `stty` runner for the boot-time input-flag sanitize — same
  /// seam as [sttySanitizeInput]'s runner. Tests model the tty with it
  /// (issue #735); null in production uses the real subprocess. When set,
  /// the no-tty gate is skipped: the injected runner IS the tty.
  final SttyRunner? sttyRunner;

  late final FaTuiModel _model = _buildBootModel();

  /// Builds the boot model and attaches the live-size hook (gh-1433 E8):
  /// the controller's width seam must track the program's WindowSizeMsg
  /// stream — hub cards and overlays render at the LIVE window width,
  /// and a mid-run resize applies to the next card without a restart.
  FaTuiModel _buildBootModel() {
    final model = FaTuiModel(
      callbacks: callbacks,
      isExited: isExited,
      mouseCapture: mouseCapture,
      forceSyncUpdates: syncOutput == true,
      providerLivenessSeconds: providerLivenessSeconds,
      sigintPolicy: sigintPolicy,
    );
    model.onResized = (width, height) {
      _liveTermWidth = width;
      _liveTermHeight = height;
    };
    return model;
  }

  late final Program _program = Program(
    options: [
      withAltScreen(),
      // Cursor visibility derives from View.cursor == null (one rule for
      // every picker/wizard/prompt surface, #510): the program emits the
      // DECTCEM hide/show OUT-OF-BAND — escapes inside frame content die
      // in the cell renderer's SGR-only grid and never reach the wire.
      withHideCursor(),
      // Mouse modes are VIEW-driven per frame (the view emits
      // cellMotion/none from mouseCapture) — never boot-static, so
      // /mouse off can actually disarm the terminal (issue #278, AC4).
      // Differential cell renderer (#274): cell-level diff + pure-scroll
      // ops + BSU/ESU framing — the line renderer repaints every shifted
      // row on scroll and has no atomic frames.
      withCellRenderer(),
      // FA_TUI_SYNC tri-state (issue #613): force-off drops the DEC 2026
      // capability report at the program's public message gate; force-on
      // is FaTuiModel.init's synthetic report; null = auto (DECRQM).
      // Both work identically against hosted dart_tui and the vendored
      // fork — no fork-only ProgramOptions. The same (single) filter slot
      // feeds the [TuiProgramHooks.onModel] live-model seam (gh-2851) —
      // a passthrough otherwise, so auto/null behave unchanged.
      if (syncOutput == false || programHooks?.onModel != null)
        withFilter((model, msg) {
          if (programHooks?.onModel != null) programHooks!.onModel!(model);
          return syncOutput == false && msg is ModeReportMsg && msg.mode == 2026
              ? null
              : msg;
        }),
      ..._programHookOptions(programHooks),
    ],
  );

  /// Messages sent before [run] starts (e.g. the banner printed while the
  /// controller is already wired into the IO but the program is not yet
  /// listening). dart_tui drops sends that arrive before the event loop, so
  /// they are replayed into the initial model at [run] time instead.
  final List<Msg> _pending = [];

  /// Internal: shared across the fa_tui facade files.
  @internal
  var running = false;

  /// Streaming text coalesces here and flushes on a short timer (or right
  /// before any non-output message, to preserve ordering). A fast token
  /// stream used to cost one model update — and one full markdown pass over
  /// the whole output history — PER DELTA, saturating the event loop so
  /// keystrokes queued up behind them (typing lag while a run streamed).
  /// Internal: shared across the fa_tui facade files.
  @internal
  final outputBuffer = StringBuffer();

  /// Whether [outputBuffer] currently ends mid-line — an unterminated
  /// streamed delta (a write() tail). The line-boundary rule (#2069) reads
  /// this: a newline-terminated write closes such a tail FIRST, so a
  /// notice never glues onto streamed answer text.
  /// Internal: shared across the fa_tui facade files.
  @internal
  bool outputTailOpen = false;

  /// Newlines handed to [sendOutput] so far — the transcript index the
  /// next write lands on. The boot replay anchor captures this at its
  /// call site; a model-side count would race the boot backlog drain.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int sentNewlines = 0;

  /// Internal: shared across the fa_tui facade files.
  @internal
  Timer? outputFlushTimer;
  // 16ms (~60 fps): frames are micro-cheap (traced p50 build 37µs on a
  // huge session), so flushing thrice as often just makes streamed text
  // — thinking included — appear smooth instead of in 50ms chunks.
  /// Internal: shared across the fa_tui facade files.
  @internal
  static const outputFlushInterval = Duration(milliseconds: 16);

  FaTuiModel get model => _model;

  /// The live terminal size, tracked from the program's WindowSizeMsg
  /// stream (gh-1433 E8). Before the first resize lands (pre-[run]),
  /// the boot model's pinned size is the fallback.
  int? _liveTermWidth;
  int? _liveTermHeight;

  /// The live terminal width (the hub driver's block/overlay rendering
  /// width; the picker table elision, #278). Mirrored by the web stub as
  /// a constant 80.
  int get termWidth => _liveTermWidth ?? _model.termWidth;

  /// The live terminal height, same seam as [termWidth].
  int get termHeight => _liveTermHeight ?? _model.termHeight;

  /// The live spinner tick frame (gh-1446 AC5): the brand-zone animation
  /// reads the SAME frame the busy ticker advances (100 ms chain); frozen
  /// while idle — the snapshot builder gates the blank cell on busy state.
  int get spinnerFrame => _model.spinnerFrame;

  /// The brand-zone ring glyph (gh-1446 AC5): [spinnerFrame] mapped through
  /// the preset's compile-time activity ring, resolved HERE at one seam —
  /// no renderer reads a frame list and model text can never become a frame.
  String get brandFrameGlyph {
    final ring = FaThemeController.instance.symbols.activitySpinner;
    if (ring.isEmpty) return ' ';
    return ring[_model.spinnerFrame % ring.length];
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  void send(Msg msg) {
    if (msg is! OutputMsg) flushOutput();
    if (running) {
      _program.send(msg);
    } else {
      _pending.add(msg);
    }
  }

  var _busyDepth = 0;

  /// Toggles the animated thinking indicator while a run streams.
  ///
  /// Reference-counted: a second submit during a running turn (slash
  /// commands work mid-stream) must NOT reset the elapsed timer + sticky
  /// echo on re-enter, and its finally-branch must NOT switch the spinner
  /// off while the first run is still streaming.
  void sendBusy(bool busy, {String source = 'run'}) {
    // Clamp at zero so an unpaired release cannot poison the count.
    final depth = math.max(0, _busyDepth + (busy ? 1 : -1));
    final wasBusy = _busyDepth > 0;
    _busyDepth = depth;
    // Only the 0→1 / 1→0 edges reach the model; a re-entrant submit
    // (slash command mid-stream) keeps the spinner and elapsed timer.
    if ((depth > 0) != wasBusy) send(BusyMsg(busy, source: source));
  }

  /// Relabels the busy row while a run streams (silent post-answer phases:
  /// auto-compaction, durable-memory extraction) WITHOUT restarting the
  /// spinner loop or resetting the elapsed window — the user sees WHAT is
  /// happening instead of a growing "Working… Ns" that reads like a hang.
  void setBusyPhase(String phase) {
    // Suppress post-run stragglers: at depth zero there is no live busy
    // stretch to relabel, and a raw BusyMsg(true) reaching an idle model
    // would resurrect the row (the model guards too — belt and braces for
    // a bug class that already burned a night at 100% CPU).
    if (_busyDepth <= 0) return;
    send(BusyMsg(true, phase: phase));
  }

  /// Pushes the pending scheduled follow-up count (`schedule_message`
  /// records) so the indicator row tracks the queue live (issue #115).
  void setScheduled(int count, int? nextDueMs) {
    send(ScheduledStatusMsg(count, nextDueMs));
  }

  /// Replaces the visible-waiting row state (issue #450) so an idle
  /// terminal shows WHAT the agent waits for: running background jobs,
  /// armed self-wake timers, and jobs a previous run lost.
  void setWaiting({
    required List<String> jobs,
    required List<WaitingTimer> timers,
    int lostJobs = 0,
    String? registryNotice,
  }) {
    send(
      WaitingStatusMsg(
        jobs: jobs,
        timers: timers,
        lostJobs: lostJobs,
        registryNotice: registryNotice,
      ),
    );
  }

  /// Pushes the run-liveness state (issue #514): `true` flips the busy row
  /// to `Stalled…` while the wedge watchdog sees a stale heartbeat. No
  /// busy guard — the model renders the label only while the row is up.
  void setRunStalled(bool stalled) {
    send(RunStalledMsg(stalled));
  }

  /// Pushes the background-job board's live region (issue #429): summary
  /// lines + live rows for the transient area above the busy row. An empty
  /// list hides the region (everything settled).
  void setJobBoard(List<String> lines) {
    send(JobBoardMsg(List.unmodifiable(lines)));
  }

  /// Pushes the TUI live progress region (gh-2851): the bounded Thinking
  /// preview block and the in-flight prepare rows, plus the thinking
  /// window's start stamp + char count for the model-side header. The host
  /// pre-renders and sanitizes every line (`tui_live_progress.dart` over
  /// `redactRendered`); pass a negative [thinkingStartedAtMs] to close the
  /// thinking zone (the collapsed `> Thought for Ns` row goes through the
  /// transcript as before — the region is a view, never persisted).
  void setLiveProgress({
    int thinkingStartedAtMs = -1,
    int thinkingChars = 0,
    List<String> thinkingLines = const [],
    List<String> preparingLines = const [],
  }) {
    send(
      TuiProgressMsg(
        thinkingStartedAtMs: thinkingStartedAtMs,
        thinkingChars: thinkingChars,
        thinkingLines: List.unmodifiable(thinkingLines),
        preparingLines: List.unmodifiable(preparingLines),
      ),
    );
  }

  /// Pushes the subagent status board's live region (gh-1415): one compact
  /// line per subagent (state, name, age, cost), pre-rendered by the
  /// host's TaskBoardRegion. An empty list hides the region (quiet zero).
  void setSubagentBoard(List<SubagentBoardRow> rows) {
    send(SubagentBoardMsg(List.unmodifiable(rows)));
  }

  /// Drains the queued messages (the model echoes them into the history) —
  /// the host runs them as separate turns after the current one settles.
  Future<List<String>> drainQueue() {
    // No attached program: the model never sees the drain request, so the
    // completer would park forever — nothing can be queued either.
    if (!running) return Future<List<String>>.value(const []);
    final completer = Completer<List<String>>();
    send(DrainQueueMsg(completer));
    return completer.future;
  }

  /// Clears the queued messages without running them (`/queue clear`,
  /// issue #275). The strip disappearing is the user's confirmation.
  void clearQueue() {
    send(const ClearQueueMsg());
  }

  /// SIGINT press 1 of the double-press contract (issue #830): the host
  /// aborted the in-flight run itself and stays alive — the model clears
  /// the idle composer and shows the dim `press ctrl+c again to exit`
  /// footer hint until the next keypress.
  void armInterruptHint() {
    send(const InterruptArmedMsg());
  }

  Future<void> run() async {
    var model = _model;
    // Pre-run output coalesces in the text buffer (issue #503); fold it
    // into the pending queue as ONE OutputMsg so the drain below pays a
    // single markdown+wrap pass for the whole boot transcript instead of
    // one per writeln.
    flushOutput();
    for (final msg in _pending) {
      final (next, _) = model.update(msg);
      model = next as FaTuiModel;
    }
    _pending.clear();
    final savedTermios = await _sanitizeTermiosInput();
    try {
      // Flip `running` only here — after every await, immediately before
      // `_program.run` sets the Program's own gate. Earlier, an output flush
      // landing during the termios probe went through `_program.send`, which
      // DROPS pre-start sends — boot-time plugin output vanished on slow
      // hosts (issue #538). Until here `send` parks in `_pending`; drain now.
      flushOutput();
      running = true;
      for (final msg in _pending) {
        final (next, _) = model.update(msg);
        model = next as FaTuiModel;
      }
      _pending.clear();
      await _program.run(model);
    } finally {
      // gh-1248: program ended (quit/kill/throw) — stop arming flush timers into its dead send queue.
      running = false;
      if (savedTermios != null) await _restoreTermios(savedTermios);
    }
  }

  /// dart_tui's raw mode flips only Dart's echo/line flags (termios
  /// ICANON/ECHO). Two input-processing flags stay on and corrupt raw
  /// keystrokes: IXON (software flow control — Ctrl+S is the tty driver's
  /// VSTOP byte: the keypress is swallowed and output suspends) and ICRNL
  /// (CR→LF input translation — a host delivering Shift+Enter as the legacy
  /// ESC CR wire, e.g. an IDE embedded terminal, gets it rewritten to
  /// ESC LF before fa reads it, killing the alt+enter decode). Clear both
  /// for the TUI's lifetime; returns the saved termios string for
  /// [_restoreTermios], or null when there is no tty to fix.
  Future<String?> _sanitizeTermiosInput() async {
    // An injected runner (issue #735 tests) models the tty — skip the
    // real-host gates; the runner is the terminal.
    final injected = sttyRunner;
    if (injected == null) {
      if (Platform.isWindows) return null;
      if (!stdin.hasTerminal) return null;
    }
    return sttySanitizeInput(
      sttyDeviceFlag(),
      runner: injected ?? ((args) => Process.run('stty', args)),
    );
  }

  /// The BSD/GNU device flag for `stty` (`-f` on macOS, `-F` elsewhere).
  static String sttyDeviceFlag() => Platform.isMacOS ? '-f' : '-F';

  /// Clears the TUI-hostile termios input flags (IXON/IXOFF flow control,
  /// ICRNL CR→LF translation) via `stty` and returns the saved termios
  /// string. [runner] is injected so tests can avoid real subprocesses.
  ///
  /// Public (package-visible) only for testing; do not call directly.
  static Future<String?> sttySanitizeInput(
    String deviceFlag, {
    required Future<ProcessResult> Function(List<String> args) runner,
  }) async {
    try {
      final saved = await runner([deviceFlag, '/dev/tty', '-g']);
      if (saved.exitCode != 0) return null;
      // The raw-mode input-flag family kept clean for fa's lifetime
      // (issue #735): shared with TermiosGuard so the boot sanitize and
      // the after-tool re-assert can never drift apart. Why `-ixany` and
      // the `discard ^-` unbind form: see kTermiosClearArgs.
      final cleared = await runner([
        deviceFlag,
        '/dev/tty',
        ...kTermiosClearArgs,
      ]);
      if (cleared.exitCode != 0) return null;
      return (saved.stdout as String).trim();
    } on ProcessException {
      return null; // no stty on PATH — leave the tty untouched
    }
  }

  static Future<void> _restoreTermios(String saved) async {
    final deviceFlag = Platform.isMacOS ? '-f' : '-F';
    try {
      await Process.run('stty', [deviceFlag, '/dev/tty', saved]);
    } on ProcessException {
      // Nothing sensible left to do — the next shell's own reset covers it.
    }
  }
}
