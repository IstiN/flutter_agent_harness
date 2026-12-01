/// The viewport scroll machinery (issues #827 + #1348) — the follow
/// anchor, pin-to-bottom tail tracking, and the shared wrap cache bridge —
/// split out of `fa_tui.dart` to keep it under the repo's 2800-line size
/// gate. A standalone library now, so the extension touches only
/// `@internal` model members; the render state (`wrapCache`) is declared
/// on [FaTuiModel] itself — extensions cannot add fields.
library;
import 'package:meta/meta.dart';

import 'ansi_markdown.dart';
import 'tui_hit_regions.dart';

import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import '../viewport/follow_mode.dart';
import 'fa_tui.dart';

/// Internal: shared across the fa_tui facade files.
extension TuiViewport on FaTuiModel {
  /// Resize (gh-1433 E8 + gh-1439 E2). Split out of fa_tui.dart to keep
  /// the model file under the repo's ≤2800-line gate — the scroll math
  /// lives here with the rest of the viewport machinery.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleWindowSize(WindowSizeMsg msg) {
    // Same-size report is a no-op (issue #1977 edge case): re-clamping an
    // unchanged layout plus the ClearScreenMsg below would burn a full
    // repaint for zero geometry change. The program already skips its
    // renderer invalidate on an unchanged size — match that here.
    if (msg.width == termWidth && msg.height == termHeight) {
      return (this, null);
    }
    // Live size tracking (gh-1433 E8): the controller's width seam
    // updates with every resize the program processes.
    onResized?.call(msg.width, msg.height);
    // Clamp the scroll offset to the new visible area so resizing cannot
    // leave it out of bounds (which showed >100% progress), then clear
    // the screen so no old frame artifacts survive the relayout. Wrapped
    // rows are recomputed at the NEW width.
    final resized = copyWith(termWidth: msg.width, termHeight: msg.height);
    final wrapped = resized.wrappedLines(msg.width);
    return (
      resized.copyWith(
        // Held (gh-1439 E2): the anchor is a transcript line — the new
        // wrap names the same logical position at the new size. Live:
        // plain clamp (the anchor recomputes on the next append).
        scrollOffset: resized._heldAnchorRow(wrapped),
      ),
      () async => ClearScreenMsg(),
    );
  }

  /// Mouse-wheel routing (issue #278 + gh-1439). Split out of fa_tui.dart
  /// to keep the model file under the repo's ≤2800-line gate — same
  /// library (`part of`), so the extension sees the model's privates.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleMouseWheel(MouseWheelMsg msg) {
    // Capture off: the hint says wheel is disabled — honor it even for
    // bytes a not-yet-disarmed terminal still sends (issue #278, AC4).
    if (!mouseCapture) return (this, null);
    // Hub overlay: the wheel belongs to the fleet tree.
    if (hub != null) return _wheelToHubSelection(msg);
    // Transcript: the wheel is a page gesture.
    return _wheelTranscript(msg);
  }

  /// The held-mode jump chip (gh-1439): when the rule row carries the
  /// `● N new` counter (held with unseen output), the row is the on-screen
  /// re-engage affordance — one full-width row, a click jumps live and
  /// flushes the count. Live — or held with nothing new, where the rule
  /// row is the fold hint — registers nothing.
  /// Internal: shared across the fa_tui facade files.
  @internal
  void registerJumpLiveRegion(int stickyRows, int historyRows) {
    if (follow.isLive || follow.unseen <= 0) return;
    hitRegions.add(
      TuiHitRegion(
        x: 0,
        y: stickyRows + historyRows,
        w: termWidth,
        h: 1,
        kind: TuiRegionKind.jumpLive,
      ),
    );
  }

  /// The hub overlay's wheel half: each notch steps the fleet-tree
  /// selection one visible row; the transcript scroll state and the
  /// follow contract stand still while the overlay is up.
  UiUpdate _wheelToHubSelection(MouseWheelMsg msg) {
    final delta = switch (msg.mouse.button) {
      MouseButton.wheelUp => -1,
      MouseButton.wheelDown => 1,
      _ => 0,
    };
    if (delta == 0) return (this, null);
    final (next, _) = hub!.handleKey(
      delta < 0 ? 'up' : 'down',
      viewport: viewportHeight - 3,
    );
    return (copyWith(hub: next), null);
  }

  /// The transcript's wheel half (gh-1439): the wheel is a page gesture —
  /// up disengages follow, down re-arms inside the shared near-bottom
  /// band; any other button is not a scroll gesture at all.
  UiUpdate _wheelTranscript(MouseWheelMsg msg) {
    switch (msg.mouse.button) {
      case MouseButton.wheelUp:
        return (scrolledTo(scrollOffset - 3, pageGesture: true), null);
      case MouseButton.wheelDown:
        return (scrolledTo(scrollOffset + 3, pageGesture: true), null);
      default:
        return (this, null);
    }
  }

  /// Applies a user scroll: moves the offset (clamped) and classifies the
  /// landing position through the shared [FollowMode] contract (gh-1439) —
  /// a park inside the near-bottom band re-arms live, beyond it holds.
  /// [pageGesture] arms the shared ~10%-of-viewport band; line steps
  /// (arrows) re-arm on the exact edge — the pinned arrow-key semantics
  /// (REG). Any user scroll dissolves the boot anchor: the park is the
  /// boot's, not the user's. Holding stores the transcript line at the
  /// window's top edge ([heldAnchorLine]) so trims/resizes re-anchor the
  /// same logical position (E1/E2).
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiModel scrolledTo(int offset, {bool pageGesture = false}) {
    final wrapped = wrappedLines();
    final bottom = scrollBottom(wrapped);
    final next = offset.clamp(0, _scrollTopMax(wrapped));
    final arm = pageGesture
        ? FollowMode.nearBottomArmExtent(viewportHeight)
        : 0;
    final followMode = follow.userScrolled(
      distanceFromLiveEdge: bottom - next,
      armExtent: arm,
    );
    return copyWith(
      scrollOffset: next,
      follow: followMode,
      heldAnchorLine: followMode.isHeld ? _anchorLineAtRow(next) : -1,
      bootAnchorLine: 0,
    );
  }

  /// The explicit re-engage (End key / jump-chip click): live at the
  /// bottom edge, count flushed, anchor cleared. Exactly one action.
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiModel jumpToLive() {
    final wrapped = wrappedLines();
    return copyWith(
      scrollOffset: scrollBottom(wrapped),
      follow: follow.jumpToLive(),
      heldAnchorLine: -1,
      bootAnchorLine: 0,
    );
  }

  /// The transcript line whose wrapped rows start at or before [row] —
  /// the logical anchor for a held window (binary search over
  /// [lineStartRows]; the sentinel tail entry is excluded).
  int _anchorLineAtRow(int row) {
    final starts = wrapCache.lineStartRows;
    if (starts.length <= 1) return 0;
    var lo = 0;
    var hi = starts.length - 2;
    var best = 0;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      if (starts[mid] <= row) {
        best = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return best;
  }

  /// The held anchor after an append that trimmed [cut] head lines
  /// (gh-1439 E1): the anchor shifts by the cut and the window's offset
  /// is the anchor's row minus the rows the dropped head consumed —
  /// derived from the PRE-trim wrap cache (read before any re-sync).
  /// Returns `(newAnchorLine, newOffset)`; an unheld or anchorless state
  /// passes through clamped unchanged.
  /// Internal: shared across the fa_tui facade files.
  @internal
  HeldAnchor heldAnchorShiftedByCut(int cut) {
    final bottom = scrollBottom(wrappedLines());
    if (!follow.isHeld || heldAnchorLine < 0) {
      return (heldAnchorLine, scrollOffset.clamp(0, bottom));
    }
    // gh-1439 E1 (re-review): the cache still holds the PRE-trim
    // line-starts — the caller has not re-synced it to the trimmed list
    // yet. A same-width trim only removes head rows from the unchanged
    // wrapped layout, so the reading position survives EXACTLY by
    // shifting the raw offset by the rows the dropped head consumed
    // (`starts[cut]`): re-deriving the row from the anchor line's start
    // (`starts[heldAnchorLine] - starts[cut]`) or — worse — indexing the
    // old cache at the shifted line (`starts[heldAnchorLine - cut]`)
    // snaps a window parked mid-line (a continuation row of a wrapped
    // line) or names a different line whenever wrapped heights are not
    // uniform. The anchor LINE still shifts for the resize contract
    // (E2). (When the fence-repair synthetic was prepended the shift is
    // the raw cut − 1, so the row can drift by one dropped line's height
    // in that rare shape.)
    final starts = wrapCache.lineStartRows;
    final shifted = (heldAnchorLine - cut).clamp(0, starts.length - 2);
    final droppedRows = starts[cut.clamp(0, starts.length - 1)];
    // The trim removes whole head rows from the same wrapped layout, so
    // the new bottom is the old one minus the dropped rows.
    final newBottom = (bottom - droppedRows).clamp(0, bottom);
    return (shifted, (scrollOffset - droppedRows).clamp(0, newBottom));
  }

  /// The held anchor's wrapped row after a re-wrap (gh-1439 E2): the
  /// anchor is a transcript line, so the NEW wrap's line-starts name the
  /// same logical position at any width. -1 anchors degrade to the clamped
  /// raw offset.
  int _heldAnchorRow(List<String> wrapped) {
    final bottom = scrollBottom(wrapped);
    if (!follow.isHeld || heldAnchorLine < 0) {
      return clampScroll(scrollOffset, wrapped);
    }
    final starts = wrapCache.lineStartRows;
    final anchor = heldAnchorLine.clamp(0, starts.length - 2);
    return starts[anchor].clamp(0, bottom);
  }

  /// The sticky-echo index after a transcript head-trim dropped [cut]
  /// lines (issue #827 review): the pinned echo is a transcript index —
  /// it shifts by the cut, and a trim that swallowed the pinned echo
  /// drops the pin (-1) instead of leaving it aimed at a foreign line.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int stickyShiftedBy(int cut) {
    if (cut == 0 || stickyIndex < 0) return stickyIndex;
    final shifted = stickyIndex - cut;
    return shifted < 0 ? -1 : shifted;
  }

  /// Host-driven state pushes: the hub overlay board and the composer
  /// text/history setters. Split out of [_updateAfterExitCheck] to keep
  /// the dispatcher's decision count under the CRAP ratchet.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate? handleHostStateMsg(Msg msg) {
    if (msg is HubStateMsg) return handleHubStateMsg(msg);
    if (msg is CloseHubMsg) return (copyWith(clearHub: true), null);
    if (msg is SetBootAnchorMsg) {
      // The count is captured at the CONTROLLER call site (issue #446
      // wave-14, CI round 2): the queued message is consumed only after
      // the boot backlog drained into the model, so reading
      // outputLines.length here named the transcript END and folded the
      // entire boot banner on every PTY boot ('[Model]' never reached the
      // glass). The carried count = '\n's written before the anchor call
      // = the exact row the next write (the reconciliation summary)
      // lands on — the trailing phantom slot.
      //
      // The anchor landing re-runs the follow contract ONCE (issue
      // #2172): every banner append happened BEFORE the anchor existed,
      // so each one followed at the live edge — and when the wrapped
      // banner alone overflows the viewport, that window sits past the
      // banner's head ('[Model]' born above the fold). Nothing appends
      // after the anchor on a fresh boot, so without this re-follow the
      // wrong window would be the LAST word. With post-anchor content
      // (a restored transcript) the replay's own appends re-follow
      // anyway — same end state, one extra bounded pass.
      final anchored = copyWith(bootAnchorLine: msg.line);
      if (!followTail) return (anchored, null);
      final wrapped = anchored.wrappedLines();
      return (
        anchored.copyWith(scrollOffset: anchored.followAnchor(wrapped)),
        null,
      );
    }

    if (msg is SetInputTextMsg) {
      return (
        copyWith(
          inputText: msg.text,
          cursor: msg.text.length,
          menuOpen: false,
          menuTokenStart: -1,
        ),
        null,
      );
    }
    if (msg is SetInputHistoryMsg) {
      return (
        copyWith(
          inputHistory: msg.history,
          historyIndex: -1,
          historyDraft: null,
        ),
        null,
      );
    }
    return null;
  }

  /// The follow anchor (issues #827 + #1348): the live edge — the window
  /// pins to the BOTTOM, so a submitted message lands above the composer
  /// with the prior history directly above it and streaming scrolls up
  /// line by line (standard terminal semantics). #1348 supersedes #827's
  /// short-turn park at the turn's first row: that anchor pinned the fresh
  /// echo to the TOP of the glass with a blank page reserved underneath.
  ///
  /// The resumed boot's replay anchor joins the bottom (issue #446
  /// wave-14) — but ONLY when the glass must fold something: banner
  /// chrome + restored transcript overflowing the viewport anchors at the
  /// transcript start (the banner rides the fold under the #827
  /// indicator, the tail's head stays on the glass); a transcript that
  /// fits alone keeps offset 0 — parking the window on the anchor row
  /// folded the whole boot banner on every healthy boot (CI round 2:
  /// '[Model]' never painted, every PTY suite timed out at waitForBoot).
  /// And when even the anchored region overflows, the tail outranks the
  /// boot region and the anchor degrades to the bottom.
  ///
  /// The park also needs CONTENT to park for (issue #2172): with an empty
  /// post-anchor region — a FRESH boot whose banner alone overflows the
  /// viewport (long temp-space workspace paths wrapping the [Context] and
  /// [Session] rows past the transcript height) — `boot > bottom` holds
  /// vacuously and the park showed a fully blank window while the whole
  /// banner, [Model] block included, rode the fold: nothing repaints it,
  /// so waitForBoot never saw the row. Parking is the replay tail's
  /// privilege; with nothing after the anchor the window pins to the
  /// banner's head instead, so the boot marker rows always paint.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int followAnchor(List<String> wrapped) {
    final bottom = scrollBottom(wrapped);
    final boot = _bootAnchorRow();
    if (boot != null && wrapped.length > viewportHeight) {
      final region = wrapped.length - boot;
      if (region > 1 && region <= viewportHeight && boot > bottom) {
        return boot;
      }
      if (region <= 1) {
        // Fresh boot — nothing but the banner and the anchor's trailing
        // phantom slot (issue #2172): pin the window to the banner's HEAD
        // so the [Model] block paints even when the wrapped banner
        // overflows the viewport (long temp-space workspace paths wrap
        // the [Context]/[Session] rows past the transcript height). The
        // live edge would pin to the bottom, and a head-born row like
        // '[Model]' would never reach the glass; the banner's tail rides
        // the fold instead. The pin dissolves on the first real
        // post-anchor append (region > 1 resumes the park/bottom
        // contract below).
        return 0;
      }
    }
    return bottom;
  }

  /// The boot anchor's wrapped row, or null when absent/foreign (0 = no
  /// anchor; an index past the transcript degrades the same way a stale
  /// turn start does).
  int? _bootAnchorRow() {
    if (bootAnchorLine <= 0 || bootAnchorLine >= outputLines.length) {
      return null;
    }
    wrappedLines(); // refresh the shared wrap cache when stale
    final starts = wrapCache.lineStartRows;
    if (bootAnchorLine >= starts.length) return null;
    return starts[bootAnchorLine];
  }

  /// The boot-anchor index after a transcript head-trim dropped [cut]
  /// lines: every transcript index shifts by the cut; a trim that
  /// swallowed the anchor drops it (0 — plain bottom follow).
  /// Internal: shared across the fa_tui facade files.
  @internal
  int bootAnchorShiftedBy(int cut) {
    if (cut == 0 || bootAnchorLine <= 0) return bootAnchorLine;
    final shifted = bootAnchorLine - cut;
    return shifted < 0 ? 0 : shifted;
  }

  /// The effective viewport offset while the follow latch holds: the
  /// anchor — the live edge, or the boot-resume park above it — unless the
  /// user's own offset already sits there. The park survives frames with
  /// no new output (spinner ticks, keys, resize); the next streamed append
  /// hands the window back to the stream, which re-anchors at
  /// [followAnchor] — [_handleOutputMsg] owns that decision ("the stream
  /// owns the window").
  /// Internal: shared across the fa_tui facade files.
  @internal
  int followOffset(List<String> wrapped) {
    if (scrollOffset > scrollBottom(wrapped)) return scrollOffset;
    return followAnchor(wrapped);
  }

  /// The highest offset a user scroll may store: the follow anchor while
  /// the latch holds (the boot-resume park), the plain bottom when
  /// detached. Same computation as [followAnchor] while latched: the
  /// stream re-anchor and the user-scroll ceiling must not drift.
  int _scrollTopMax(List<String> wrapped) =>
      followTail ? followAnchor(wrapped) : scrollBottom(wrapped);

  /// The output history formatted and wrapped to physical rows at [width]
  /// (default: the current terminal width). All scroll math happens in
  /// these rows — raw line counts lie once long lines wrap. Memoized in the
  /// shared [_WrapCache]: the O(transcript) markdown+wrap pass re-runs only
  /// when the source list or the width actually changes.
  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String> wrappedLines([int? width]) {
    final w = width ?? termWidth;
    final cache = wrapCache;
    if (identical(cache.source, outputLines) && cache.width == w) {
      return cache.rows; // pure hit: scroll math / key presses pay nothing
    }
    var tx = w == cache.width ? cache.tx : null;
    tx ??= TranscriptMarkdown(width: w);
    cache.tx = tx;
    tx.sync(outputLines); // O(delta) on appends; legacy pass only after a
    // resize/front-trim, where it is byte-identical to formatAll.
    cache
      ..source = outputLines
      ..width = w
      ..rows = tx.wrappedRows
      ..lineStartRows = tx.lineStartRows;
    return tx.wrappedRows;
  }

  /// The scroll offset that puts the last wrapped row at the bottom.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int scrollBottom(List<String> wrapped) =>
      (wrapped.length - viewportHeight).clamp(0, wrapped.length);

  /// Internal: shared across the fa_tui facade files.
  @internal
  int clampScroll(int offset, List<String> wrapped) =>
      offset.clamp(0, scrollBottom(wrapped));
}
