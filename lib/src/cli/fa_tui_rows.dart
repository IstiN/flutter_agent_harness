// Frame row renderers for the FA TUI: the inline menu (item window with
// scroll hints + footer hint), the busy/queue block, and the scheduled
// follow-ups indicator.
//
// Standalone library split out to keep fa_tui.dart under the line gate (same
// pattern as composer_overlay.dart / fa_tui_mouse.dart); the render state
// (`hitRegions`, model fields) is declared on [FaTuiModel] itself —
// extensions cannot add fields.

import 'package:meta/meta.dart';

import 'tui_hit_regions.dart';
import 'tui_theme.dart';
import 'model_picker_table.dart' show modelPickerFooterHint;
import 'tui_repl.dart' show MenuItem, stripAnsi;
import 'tui_text_width.dart' show tuiFitWidth, tuiPadRight, tuiTextWidth;
import 'tui_live_progress.dart' show formatCharCount;
import '../messaging/scheduled_messages.dart' show ScheduledMessageQueue;
import 'tui_key_hints.dart';

import 'fa_tui.dart';

/// Busy-row fixed cells (issue #365): the row used to reflow on every
/// power-of-ten second (digit growth) and on the 180 s quiet-threshold
/// crossing, so everything right of the timer jumped horizontally each
/// tick. Overlong labels (long MCP tool names, compaction tails running
/// counters) ellipsize inside the zone instead of pushing the timer.
const _busyLabelCells = 24;

/// The elapsed field always fits six cells: `0s`…`3599s`, then
/// `1h00m`…`99h59m`, then the `99h+` cap — the layout never reflows.
const _busyElapsedCells = 6;

/// Formats busy-row elapsed seconds as a fixed-cell field: the value
/// never exceeds [_busyElapsedCells] cells (the caller right-aligns it).
String _formatBusyElapsed(int seconds) {
  if (seconds < 1) return '0s';
  if (seconds < 3600) return '${seconds}s';
  final hours = seconds ~/ 3600;
  // ponytail: stable cells beat honest digits past 99 h — a four-day
  // watch freezes the field instead of reflowing it once more.
  if (hours > 99) return '99h+';
  final minutes = (seconds % 3600) ~/ 60;
  return '${hours}h${minutes.toString().padLeft(2, '0')}m';
}

/// Internal: shared across the fa_tui facade files.
@internal
extension TuiRowRenderers on FaTuiModel {
  /// The visible window of menu items, with the scroll-more hint rows when
  /// the list overflows above or below. Every item row registers a
  /// [TuiRegionKind.menuRow] hit-region carrying the item's ORIGINAL
  /// index ([menuSelected] addresses the unwindowed list); a models-family
  /// picker adds the one-line footer hint under the table.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeMenuItems(StringBuffer b, int baseRow) {
    final (start, end) = menuWindow();
    var row = baseRow;
    var lastGroup = '';
    if (start > 0) {
      b.writeln(faTuiDim('  ↑ more'));
      row++;
    }
    for (var i = start; i < end; i++) {
      final group = menuItems[i].group;
      if (group.isNotEmpty && group != lastGroup) {
        b.writeln(faTuiDim('  ── $group ──'));
        lastGroup = group;
      }
      b.writeln(_menuItemRow(menuItems[i], i == menuSelected));
      hitRegions.add(
        TuiHitRegion(
          x: 0,
          y: row,
          w: termWidth,
          h: 1,
          kind: TuiRegionKind.menuRow,
          index: i,
        ),
      );
      row++;
    }
    if (end < menuItems.length) {
      b.writeln(faTuiDim('  ↓ more'));
      row++;
    }
    if (modelPickerFamilyOpen) {
      b.writeln(faTuiDim(' $modelPickerFooterHint'));
      row++;
    }
    return row - baseRow;
  }

  /// True while the models picker (or its two-step provider page) is open —
  /// the only pickers that carry the footer hint row.
  /// Internal: shared across the fa_tui facade files.
  @internal
  bool get modelPickerFamilyOpen =>
      menuOpen &&
      menuModelMode &&
      (pickerId == 'models' || pickerId == 'modelProvider');

  /// One menu row (label + dim description, truncated to the width).
  String _menuItemRow(MenuItem item, bool selected) {
    final desc = item.description.isNotEmpty ? ' ${item.description}' : '';
    final full = '${item.label}$desc';
    // Highlighted labels embed SGR runs; widths are VISIBLE cells (the
    // renderer measures stripped rows — vendor viewport.dart measures
    // `textWidth(stripAnsi(line))`), so measure and fit the stripped text:
    // counting the escape bytes as cells over-measured every fuzzy-matched
    // row ~3× and elided it to a few visible chars (issue #595).
    final plain = stripAnsi(full);
    final prefix = selected ? '${faTuiAccent('▸')} ' : '  ';
    if (tuiTextWidth(plain) <= termWidth - 2) {
      if (selected) {
        return '$prefix${_rearmSelection(item.label)}${faTuiDim(desc)}';
      }
      return '$prefix${item.label}${faTuiDim(desc)}';
    }
    // Truncated rows render stripped: fitting the styled string cut
    // mid-escape, leaking SGR into the rest of the line. The fitted text is
    // plain SGR-free, so wrap it in the selection accent first (gh-671) —
    // a long selected label keeps the selection cue too.
    final fitted = fitWidth(plain, termWidth - 2);
    if (selected) return '$prefix${_rearmSelection(fitted)}';
    return '$prefix$fitted';
  }

  /// A fuzzy-highlighted label embeds per-match `accent2Soft …\x1b[0m`
  /// runs; the vendor's full reset strips the wrapping selection accent
  /// from every later cell — the "letters of different colors" overlay
  /// tear (issue #519, 97_fuzzy_overlay.png). Re-opens the selection
  /// accent after each embedded reset so the selected row keeps one base
  /// role: matched cells accent2Soft, everything else the selection
  /// accent.
  ///
  /// A label with NO embedded styling (generic pickers — themes, sessions,
  /// settings) is wrapped in the accent directly: the old path returned it
  /// untouched, so the selected row was indicated by the one-cell `▸`
  /// glyph alone and the label itself rendered in the terminal default —
  /// invisible in low-contrast palettes (gh-671 "/theme can't see what is
  /// selected").
  String _rearmSelection(String label) {
    final theme = FaThemeController.instance;
    final open = theme.accentSgr();
    if (open.isEmpty) return label;
    if (!label.contains('\x1b[0m')) return '$open$label\x1b[0m';
    return label.replaceAll('\x1b[0m', '\x1b[0m$open');
  }

  /// The [height]-row window of the wrapped output history at [offset].
  /// Always paints exactly [height] rows — [height] is the frame plan's
  /// [history] (issue #496: the sticky echo's rows left the budget, so
  /// window + echo + chrome sums to the physical height exactly).
  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeHistoryRows(
    StringBuffer b,
    int height,
    List<String> wrapped,
    int offset,
  ) {
    for (var i = 0; i < height; i++) {
      final row = offset + i;
      b.writeln(row < wrapped.length ? wrapped[row] : '');
    }
    return height;
  }

  /// The hidden-rows accounting both scroll indicators read (issue #827):
  /// [above] counts wrapped rows over the window's top edge (the
  /// tail-follow hint names these), [below] the wrapped rows under its
  /// bottom edge (the detached percent rule). ONE computation for both
  /// directions — the two indicators can never drift apart.
  FoldAccount _foldAccount(List<String> wrapped, int offset) {
    final bottom = scrollBottom(wrapped);
    return (
      offset.clamp(0, wrapped.length),
      (bottom - offset).clamp(0, wrapped.length),
    );
  }

  /// Scroll progress indicator — only while the user scrolled away from
  /// the live edge (a "you are here" hint); while following, the row stays
  /// blank so the layout never shifts. Issue #827 reserved the row and
  /// named the hidden rows (`──── ^ N lines above fold - PgUp ────`);
  /// gh-1446 retracts the streaming state's TEXT (owner directive: «не
  /// надо — просто горизонтальная линия») — the row renders as a plain
  /// dim RULE while the tail latch holds and wrapped rows hide above the
  /// window. The row reservation, the single [_foldAccount] computation
  /// and the detached `── NN% ──` percent all stay.
  ///
  /// Every state embeds into the dim RULE row (the detached percent reads
  /// `── NN% ──`): a transcript region is a row stream, and a standalone
  /// hint row reads as CONTENT to every screen consumer — the wave-14 PTY
  /// resume-equivalence diff treated the padded hint as a transcript row,
  /// shifting its tail slice by one (issue #827 wave-14). A textless rule
  /// is chrome (`────…`) to every grammar that already strips the
  /// separator — and cannot leak counts to shoulder-surfers.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeScrollIndicator(StringBuffer b, List<String> wrapped, int offset) {
    final (above, below) = _foldAccount(wrapped, offset);
    if (followTail && above > 0 && offset < wrapped.length) {
      // A window that shows no rows (zero-height history) announces
      // nothing — the budget rule yields the row, never the prompt row.
      b.writeln(faTuiDim('─' * termWidth));
    } else if (!followTail && below > 0) {
      final bottom = scrollBottom(wrapped);
      final scrollPercent = bottom == 0
          ? 100
          : ((offset / bottom) * 100).round().clamp(0, 100);
      final progressText = ' $scrollPercent% ';
      // gh-1439: while held with counted arrivals the rule row GROWS the
      // live `● N new` counter plus the one-action re-engage hint (the
      // row itself is a click target — the on-screen jump chip). The
      // position rule stays: the counter extends it, never replaces it.
      // One stripped-width count covers both — the emitted runs carry SGR.
      final counterText = follow.unseen > 0
          ? '· ● ${follow.unseen} new · End = live '
          : '';
      // gh-1439 re-review: one width measure for the combined run — the
      // emission below is ONE styled string, so its width is measured as
      // one string; mixing tuiTextWidth with .length silently relied on
      // every counter char being width-1.
      final progressWidth = tuiTextWidth('$progressText$counterText');
      final leftWidth = (termWidth - progressWidth) ~/ 2;
      final rightWidth = termWidth - progressWidth - leftWidth;
      b.writeln(
        faTuiDim('─' * (leftWidth < 0 ? 0 : leftWidth)) +
            faTuiAccent2Plain('$progressText$counterText') +
            faTuiDim('─' * (rightWidth < 0 ? 0 : rightWidth)),
      );
    } else {
      // The row is always reserved (progressH): skipping the blank row
      // while following shifted every later row on scroll.
      b.writeln();
    }
    return 1;
  }

  /// The live progress region (gh-2851): the run's semantic progress as
  /// model-rendered rows — the `Thinking Ns · X chars` header (elapsed
  /// from the window stamp AT RENDER TIME, so it advances during a
  /// provider silence with no host push), the rolling tail lines, the
  /// prepare rows, and the `waiting for provider… Ns` liveness line after
  /// [providerLivenessSeconds] of no real message (busyLastEventMs stale;
  /// 0 disables). Run-scoped: an idle model renders nothing even if a
  /// straggler push landed (E15). Host-side sanitization (`sanitizeLiveText`
  /// + `redactRendered`) already applied to every line; only the dim style
  /// is added here — model output can never carry escape bytes into the
  /// frame through this region.
  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String> progressRegionLines() {
    if (!busy) return const [];
    final nowMs = nowFn().millisecondsSinceEpoch;
    final rows = <String>[];
    final startedAt = progressThinkingStartedAtMs;
    if (startedAt >= 0) {
      final elapsed = ((nowMs - startedAt) / 1000).floor().clamp(0, 1 << 30);
      rows.add(
        faTuiDim(
          'Thinking ${elapsed}s · ${formatCharCount(progressThinkingChars)}',
        ),
      );
      for (final line in progressThinkingLines) {
        rows.add(faTuiDim(line));
      }
    }
    for (final line in progressPreparingLines) {
      rows.add(faTuiDim(line));
    }
    if (providerLivenessSeconds > 0 && busyLastEventMs >= 0) {
      final silence = ((nowMs - busyLastEventMs) / 1000).floor();
      if (silence >= providerLivenessSeconds) {
        rows.add(faTuiDim('waiting for provider… ${silence}s'));
      }
    }
    return rows;
  }

  /// The busy indicator line (one row): plain-text label + honesty
  /// suffixes in FIXED cells (issue #365). gh-1446 strips ALL motion from
  /// the row — the kaomoji face (#1374) and the spinner glyph retire, the
  /// label starts at column 0 (owner directive: «Working… пусть будет
  /// просто текст») and the activity ring lives in the status-line brand
  /// zone (AC5). What stays is the #365 no-reflow property: the label
  /// zone and the elapsed field hold constant cell counts, so digit
  /// growth at a power-of-ten second, the 180 s quiet-threshold crossing
  /// and a mid-run phase swap never reflow the row — nothing right of a
  /// changing cell moves. The suffixes render provenance-first (a zone
  /// that appears or grows must never sit left of a stable one), and the
  /// row is fitted AND padded to the terminal width like the status row:
  /// stale tails are overwritten and the cursor parks at a stable column.
  String _busyRowLine() {
    if (menuOpen && menuModelMode) {
      // An interactive host picker is open: the run is blocked on the
      // user's choice, not working.
      return faTuiDim(tuiPadRight('waiting for your selection…', termWidth));
    }
    final elapsedSeconds = busyStartedAtMs < 0
        ? 0
        : ((DateTime.now().millisecondsSinceEpoch - busyStartedAtMs) / 1000)
              .floor();
    final label = runStalled
        ? 'Stalled…'
        : (prompt != null
              ? 'Waiting for input…'
              : (busyPhase.isEmpty ? 'Working…' : busyPhase));
    final quietSeconds = busyLastEventMs < 0
        ? 0
        : ((DateTime.now().millisecondsSinceEpoch - busyLastEventMs) / 1000)
              .floor();
    final suffix = [
      if (busySource.isNotEmpty) '· $busySource',
      if (quietSeconds >= 180) '· quiet ${quietSeconds ~/ 60}m',
    ].join(' ');
    final labelCell = tuiPadRight(
      tuiFitWidth(label, _busyLabelCells),
      _busyLabelCells,
    );
    final elapsedCell = _formatBusyElapsed(
      elapsedSeconds,
    ).padLeft(_busyElapsedCells);
    final plain = '$labelCell $elapsedCell${suffix.isEmpty ? '' : ' $suffix'}';
    return faTuiDim(tuiPadRight(tuiFitWidth(plain, termWidth), termWidth));
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeBusyAndQueue(StringBuffer b, int baseRow, FramePlan plan) {
    var row = baseRow;
    // Scheduled follow-ups sit ON TOP of the working row (issue #115) and
    // stay visible while idle — a pending reminder is exactly what the user
    // needs to see when nothing else is happening.
    if (plan.scheduled > 0) {
      b.writeln(_scheduledRowLine());
      row++;
    }
    row = _writeJobBoard(b, row, plan);
    row = _writeWaitingRows(b, row, plan);
    row = writeSubagentBoard(b, row, plan);
    row = _writeProgressRegion(b, row, plan);
    row = _writeBusyRow(b, row);
    row = _writeQueueRows(b, row, plan);
    row = _writeAttachmentChips(b, row, plan);
    // Band composer (#806): the top rule retires with the legacy chrome —
    // the status band IS the composer's frame (omp verticalChrome: 1, the
    // rule + gap collapse into the band's own row). The gate is the FRAME
    // SHAPE, not the bare config flag: prompt frames replace the composer
    // with the legacy prompt zone (whose budget still charges the rule),
    // so only a band COMPOSER frame retires it. Classic keeps it
    // byte-identically.
    if (!(bandAttached && prompt == null)) {
      b.writeln(faTuiDim('─' * termWidth));
      row++;
    }
    return row - baseRow;
  }

  /// The background-job board's live region (issue #429): dim summary +
  /// live rows, clipped per frame at the live width (resize-safe). Paints
  /// only the plan's visible rows (issue #496 yield order: the board is
  /// the most dispensable section).
  int _writeJobBoard(StringBuffer b, int row, FramePlan plan) {
    for (final line in _visibleBoardLines(plan)) {
      b.writeln(faTuiDim(clipToWidth(line)));
      row++;
    }
    return row;
  }

  /// The live progress region's rows (gh-2851): exactly [plan.progress]
  /// of them — the count the budget paid for (single-source with
  /// `framePlanFor`). When the plan clips a non-empty region (a squeezed
  /// frame), the tail rows keep the region and one explicit `… +N more`
  /// row reports the hidden count — never a silent drop.
  int _writeProgressRegion(StringBuffer b, int row, FramePlan plan) {
    final lines = progressRegionLines();
    if (plan.progress >= lines.length) {
      for (final line in lines) {
        b.writeln(clipToWidth(line));
        row++;
      }
      return row;
    }
    if (plan.progress <= 0) return row;
    final visible = plan.progress - 1;
    for (final line in lines.sublist(lines.length - visible)) {
      b.writeln(clipToWidth(line));
      row++;
    }
    b.writeln(faTuiDim(clipToWidth('… +${lines.length - visible} more')));
    return row + 1;
  }

  /// The board rows one frame paints — exactly [plan.board] of them, the
  /// count the budget paid for (single-source with `framePlanFor`). When
  /// the plan clips a non-empty board (issue #479 AC5) the summary line
  /// and the NEWEST live rows keep the region and one explicit
  /// `… +N more` tail row reports the hidden count — never a silent drop.
  List<String> _visibleBoardLines(FramePlan plan) {
    final lines = jobBoardLines;
    if (plan.board >= lines.length) return lines;
    if (plan.board <= 0) return const [];
    if (plan.board == 1) return [lines.first];
    return [
      lines.first,
      ...lines.sublist(lines.length - plan.board + 2),
      '… +${lines.length - plan.board + 1} more',
    ];
  }

  /// The visible-waiting row (issue #450): WHAT the agent waits for,
  /// while idle. The busy row owns the screen while working — the waiting
  /// row yields to it (E3) and re-renders on the next waiter change.
  int _writeWaitingRows(StringBuffer b, int row, FramePlan plan) {
    for (final line in modelWaitingRowLines().take(plan.waiting)) {
      b.writeln(faTuiDim(clipToWidth(line)));
      row++;
    }
    return row;
  }

  /// The working indicator: the busy row owns the screen while a turn runs.
  int _writeBusyRow(StringBuffer b, int row) {
    if (busy) {
      b.writeln(_busyRowLine());
      row++;
    }
    return row;
  }

  /// Queued submissions with their per-row hit regions: the count badge is
  /// the "your typing is not lost" contract (AC2). Under a squeezed frame
  /// (issue #496) the block yields progressively — the hint row first,
  /// then the OLDEST queued rows; the header + newest rows stay.
  int _writeQueueRows(StringBuffer b, int row, FramePlan plan) {
    if (!plan.queueHeader) return row;
    b.writeln(faTuiDim('⏵ queued (${queue.length})'));
    row++;
    final first = queue.length - plan.queue;
    for (var q = first < 0 ? 0 : first; q < queue.length; q++) {
      final flat = queue[q].text.replaceAll('\n', ' ');
      b.writeln(faTuiDim(clipToWidth('${_queueBadge(queue[q].steer)}$flat')));
      hitRegions.add(
        TuiHitRegion(
          x: 0,
          y: row,
          w: termWidth,
          h: 1,
          kind: TuiRegionKind.queueRow,
          index: q,
        ),
      );
      row++;
    }
    if (plan.queueHint) {
      // keyHint grammar (issue #809): chords come from the registry, the
      // theme emitter (tuiDim) owns styling + NO_COLOR.
      b.writeln(
        faTuiDim(
          tuiKeyHintRow([
            hintAction('queue.pop', 'edit'),
            hintAction('queue.delete', 'delete'),
            hintAction('queue.steer', 'send immediately'),
          ]),
        ),
      );
    }
    return row;
  }

  /// Attachment chips send with the user's next message.
  int _writeAttachmentChips(StringBuffer b, int row, FramePlan plan) {
    if (plan.chips <= 0) return row;
    for (final attachment in attachments.take(plan.chips)) {
      b.writeln(faTuiAccent2Plain(attachment.chip));
      row++;
    }
    if (plan.chips > attachments.length) {
      b.writeln(faTuiDim('chips send with your next message'));
    }
    return row;
  }

  /// The `steer` badge on a queued submission: steering entries read
  /// differently from plain queued sends.
  static String _queueBadge(bool steer) => steer ? '⤳ [steer] ' : '❯ ';

  /// Clips a live row to the frame width, ellipsising the tail
  /// (resize-safe). CELL-aware (issue #479 AC6): [tuiFitWidth] measures
  /// grapheme clusters — the old UTF-16 count let a CJK line render past
  /// the width and soft-wrap the chrome out of the row grid.
  /// Internal: shared across the fa_tui facade files.
  @internal
  String clipToWidth(String line) => tuiFitWidth(line, termWidth - 2);

  /// The scheduled follow-ups indicator line (one dim row): count + the
  /// nearest ETA, styled after the busy row so it reads as one family.
  String _scheduledRowLine() {
    final now = nowFn().millisecondsSinceEpoch;
    final eta = scheduledNextDueMs < 0
        ? ''
        : scheduledNextDueMs <= now
        ? ' · due now'
        : ' · next in '
              '${ScheduledMessageQueue.formatDelay(Duration(milliseconds: scheduledNextDueMs - now))}';
    return faTuiDim('⏰ $scheduledCount scheduled$eta');
  }

  /// The visible-waiting rows (issue #450): headline row
  /// (`<pending-glyph> waiting · purpose · next wake in 4m (timer)` — the
  /// glyph resolves through the symbol table, gh-1446 AC8) plus capped
  /// detail rows and the restart-honesty note; empty while busy or with
  /// no waiters. The pure builder `waitingRowLines` holds the logic.
  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String> modelWaitingRowLines() => waitingRowLines(
    busy: busy,
    waitingJobs: waitingJobs,
    waitingTimers: waitingTimers,
    waitingLostJobs: waitingLostJobs,
    waitingRegistryNotice: waitingRegistryNotice,
    nowMs: nowFn().millisecondsSinceEpoch,
  );

  /// The visible-waiting push (issue #450): replaces the waiter aggregate;
  /// while a timer countdown is on screen, arms the shared minute-boundary
  /// tick (one chain — [scheduledTickPending] guards it).
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleWaitingStatus(WaitingStatusMsg msg) {
    final next = copyWith(
      waitingJobs: msg.jobs,
      waitingTimers: msg.timers,
      waitingLostJobs: msg.lostJobs,
      waitingRegistryNotice: msg.registryNotice,
    );
    if (next.waitingTimers.isNotEmpty && !scheduledTickPending) {
      return (
        next.copyWith(scheduledTickPending: true),
        scheduleScheduledTick(),
      );
    }
    return (next, null);
  }
}

/// Pure row builder for the visible-waiting block (issue #450) — top-level
/// so tests hit it directly and sibling lanes (#446 row builders) can share
/// the one implementation. Split into per-piece helpers to keep each CRAP
/// score under the repo's ≤12 gate.
List<String> waitingRowLines({
  required bool busy,
  required List<String> waitingJobs,
  required List<WaitingTimer> waitingTimers,
  required int waitingLostJobs,
  String? waitingRegistryNotice,
  required int nowMs,
}) {
  if (busy) return const [];
  if (waitingJobs.isEmpty && waitingTimers.isEmpty) return const [];
  String etaOf(int dueMs) => dueMs <= nowMs
      ? 'due now'
      : ScheduledMessageQueue.formatDelay(
          Duration(milliseconds: dueMs - nowMs),
        );
  final lines = <String>[
    _waitingHeadLine(waitingJobs, waitingTimers, etaOf),
    ..._waitingDetailLines(waitingJobs, waitingTimers, etaOf),
    if (waitingLostJobs > 0) _waitingLostLine(waitingLostJobs),
    if (waitingRegistryNotice != null)
      _waitingNoticeLine(waitingRegistryNotice),
  ];
  return lines;
}

/// The `waiting` headline (gh-1446 AC8): the pending glyph resolves
/// through the symbol table (`status.pending` = `○`, no hardcoded `⏳`);
/// job purpose and/or the nearest timer wake follow.
String _waitingHeadLine(
  List<String> jobs,
  List<WaitingTimer> timers,
  String Function(int) etaOf,
) {
  final head = StringBuffer(
    '${FaThemeController.instance.sym('status.pending')} waiting',
  );
  if (jobs.length == 1) {
    final singleJob = jobs.single.replaceAll(RegExp(r'\s+'), ' ').trim();
    head.write(' · $singleJob');
  } else if (jobs.length > 1) {
    head.write(' · ${jobs.length} jobs');
  }
  if (timers.isNotEmpty) {
    final nearest = timers.map((t) => t.dueMs).reduce((a, b) => a < b ? a : b);
    final eta = etaOf(nearest);
    head.write(
      timers.length == 1
          ? ' · next wake in $eta (timer)'
          : ' · ${timers.length} timers · next wake in $eta',
    );
  }
  return faTuiDim(head.toString());
}

/// Detail rows exist only when a count hides something (>1 of a kind);
/// the job board above already lists every job live. Capped at two rows.
List<String> _waitingDetailLines(
  List<String> jobs,
  List<WaitingTimer> timers,
  String Function(int) etaOf,
) {
  final details = <String>[
    if (jobs.length > 1)
      ...jobs.map((j) => j.replaceAll(RegExp(r'\s+'), ' ').trim()),
    if (timers.length > 1)
      ...timers.map(
        (t) =>
            '${t.preview.replaceAll(RegExp(r'\s+'), ' ').trim()} · due in ${etaOf(t.dueMs)}',
      ),
  ];
  return [for (final detail in details.take(2)) faTuiDim('  $detail')];
}

/// The restart-honesty note: waiters lost to the previous run's exit.
String _waitingLostLine(int lost) {
  final noun = 'background job${lost == 1 ? '' : 's'}';
  final verb = lost == 1 ? 'was' : 'were';
  return faTuiDim('$lost $noun from the previous run $verb lost');
}

/// The surfaced registry-lock failure (issue #2266 AC2): a manifest
/// mutation skipped at the queued-wait bound is never silent — the named
/// text rides the row until the next successful mutation clears it.
String _waitingNoticeLine(String notice) => faTuiDim('⚠ $notice');
