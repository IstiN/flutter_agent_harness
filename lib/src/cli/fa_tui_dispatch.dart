import 'dart:async';

import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'composer_overlay.dart';
import '../viewport/follow_mode.dart';

import 'fa_tui.dart';

extension FaTuiModelDispatch on FaTuiModel {
  /// Arms the one-shot minute-boundary repaint for the scheduled-follow-ups
  /// countdown (issue #213, fix option A): the ETA renders in whole minutes
  /// (`ScheduledMessageQueue.formatDelay`), so waking at the next wall-clock
  /// minute boundary is exact — no sub-minute waste, no timers while nothing
  /// is scheduled, and the "due now" flip appears within a minute.
  /// Internal: shared across the fa_tui facade files.
  @internal
  Cmd scheduleScheduledTick() {
    final nowMs = nowFn().millisecondsSinceEpoch;
    final delayMs = 60000 - (nowMs % 60000);
    return () async {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      return const ScheduledTickMsg();
    };
  }

  /// Scheduled/waiting dispatch group ([updateWithHeartbeat] prefix):
  /// host-pushed count/ETA updates, the minute-boundary tick, the job
  /// board and the waiting row. Returns `null` when [msg] belongs to a
  /// later group.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate? updateScheduled(Msg msg) {
    if (msg is ScheduledStatusMsg) return _handleScheduledStatus(msg);
    if (msg is ScheduledTickMsg) return _handleScheduledTick();
    if (msg is JobBoardMsg) return _handleJobBoard(msg);
    if (msg is SubagentBoardMsg) return handleSubagentBoard(msg);
    if (msg is TuiProgressMsg) return handleProgressMsg(msg);
    if (msg is WaitingStatusMsg) return handleWaitingStatus(msg);
    return null;
  }

  /// The scheduled follow-ups indicator is a host push for the count/ETA;
  /// while a countdown is showing the model also arms a one-shot
  /// minute-boundary tick (issue #213) so the idle "next in Nm" keeps
  /// ticking — [scheduledTickPending] caps the chain at one timer.
  UiUpdate _handleScheduledStatus(ScheduledStatusMsg msg) {
    final next = copyWith(
      scheduledCount: msg.count,
      scheduledNextDueMs: msg.nextDueMs ?? -1,
    );
    if (next.scheduledCount > 0 &&
        next.scheduledNextDueMs >= 0 &&
        !scheduledTickPending) {
      return (
        next.copyWith(scheduledTickPending: true),
        scheduleScheduledTick(),
      );
    }
    return (next, null);
  }

  /// The background-job board's live region (issue #429): the host pushes
  /// pre-rendered lines; an empty list hides the region.
  UiUpdate _handleJobBoard(JobBoardMsg msg) =>
      (copyWith(jobBoardLines: msg.lines), null);

  /// The live progress region (gh-2851): structured host push — thinking
  /// stamp/chars/tail plus the prepare rows. A negative stamp closes the
  /// thinking zone; the zone never renders while idle (the busy-off clear
  /// plus this gate keep a straggler push from resurrecting the region).
  /// The message itself counts as real stream activity: the update()
  /// heartbeat refreshes `busyLastEventMs` before dispatching here.
  UiUpdate handleProgressMsg(TuiProgressMsg msg) => (
    copyWith(
      progressThinkingStartedAtMs: msg.thinkingStartedAtMs,
      progressThinkingChars: msg.thinkingChars,
      progressThinkingLines: msg.thinkingLines,
      progressPreparingLines: msg.preparingLines,
    ),
    null,
  );

  /// True while any countdown is on screen (issue #115 scheduled row, and
  /// the waiting row's timer countdown — issue #450): the shared
  /// minute-boundary tick chain repaints both.
  bool get _hasCountdown =>
      (scheduledCount > 0 && scheduledNextDueMs >= 0) ||
      waitingTimers.isNotEmpty;

  /// The minute-boundary countdown tick fired (issue #213): the row
  /// recomputes from [nowFn] at render time, so the repaint alone refreshes
  /// the ETA; re-arm while there is still a countdown to show ([_hasCountdown]).
  UiUpdate _handleScheduledTick() {
    final next = copyWith(scheduledTickPending: false);
    if (!next._hasCountdown) {
      return (next, null);
    }
    return (next.copyWith(scheduledTickPending: true), scheduleScheduledTick());
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleDrainQueue(DrainQueueMsg msg) {
    // The host drains queued messages as separate turns after the run
    // settles; echo them into the history as they are handed out. Flush
    // order is queue order (AC2).
    final queued = queue;
    msg.completer.complete([for (final m in queued) m.text]);
    if (queued.isEmpty) return (this, null);
    var lines = outputLines;
    var echoCut = 0;
    for (final message in queued) {
      final (appended, cut) = echoAppend(lines, message.text);
      lines = appended;
      echoCut += cut;
    }
    final cleared = copyWith(
      queue: const [],
      outputLines: lines,
      // Echo-time head trims shift every anchored index (#827 review): the
      // sticky pin from the running turn survives the drain. The boot
      // anchor dissolves either way.
      stickyIndex: stickyShiftedBy(echoCut),
      bootAnchorLine: 0,
    );
    final next = cleared.copyWith(
      scrollOffset: cleared.followAnchor(cleared.wrappedLines()),
      follow: const FollowMode.live(),
      heldAnchorLine: -1,
    );
    return (next, null);
  }

  /// Picker dispatch: atomic open + the gh-1049 reveal hook (extracted so
  /// `updateAfterExitCheck` stays under the CRAP complexity threshold).
  UiUpdate? _handlePickerMsg(Msg msg) {
    if (msg is OpenPickerMsg) return _handleOpenPicker(msg);
    if (msg is RevealPickerRowsMsg) return _handleRevealPickerRows();
    return null;
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleClearQueue() {
    if (queue.isEmpty) return (this, null);
    return (copyWith(queue: const []), null);
  }

  /// Test seam: drives the composer prefill (`/skills` menu →
  /// `sendInputText`) into the model without a running program, so the
  /// message branch is exercisable headlessly.
  @visibleForTesting
  FaTuiModel setInputTextForTest(String text) {
    final (model, _) = update(SetInputTextMsg(text));
    return model as FaTuiModel;
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate updateAfterExitCheck(Msg msg) {
    if (msg is ModelsRefreshMsg) return _handleModelsRefresh();
    if (msg is ThemeChangedMsg) return _handleThemeChanged();
    if (msg is OpenModelMenuMsg) return _handleOpenModelMenu();
    if (_handlePickerMsg(msg) case final picker?) return picker;
    if (handleHostStateMsg(msg) case final host?) return host;
    if (msg is QuitRequestedMsg) return (this, () => quit());
    if (msg is ThemeSwappedMsg) return handleThemeSwapped();
    if (msg is PasteboardResultMsg) return handlePasteboardResult(msg);
    return _handleTerminalMsg(msg);
  }

  /// Terminal events: resizes, mouse wheel scrolling, pastes, keys.
  /// Mouse and pastes route through the double-press window too (issue
  /// #830 review): the contract says "any other key/input", and a paste
  /// between two presses must never turn press 2 into an exit.
  UiUpdate _handleTerminalMsg(Msg msg) {
    if (msg is WindowSizeMsg) return handleWindowSize(msg);
    if (msg is MouseClickMsg) {
      return withFreshCtrlCWindow(msg, () => handleMouseClick(msg));
    }
    if (msg is MouseMotionMsg) {
      return withFreshCtrlCWindow(msg, () => handleMouseMotion(msg));
    }
    if (msg is MouseReleaseMsg) {
      return withFreshCtrlCWindow(msg, () => handleMouseRelease(msg));
    }
    if (msg is MouseWheelMsg) {
      return withFreshCtrlCWindow(msg, () => handleMouseWheel(msg));
    }
    if (msg is PasteMsg) {
      return withFreshCtrlCWindow(msg, () => handlePaste(msg));
    }
    if (msg is PromptClipboardTextMsg) {
      return handlePromptClipboardText(msg);
    }
    return _handleKeyMsg(msg);
  }

  /// Key events: runes split, then every key through the mode-aware clusters.
  UiUpdate _handleKeyMsg(Msg msg) {
    // dart_tui's input decoder groups up to 4 ASCII bytes into a single rune,
    // and the cursor would advance by 1 instead of the inserted text length.
    // Split multi-character runes into individual key events so pasting plain
    // text (or fast typing) does not scramble the input.
    if (msg is KeyPressMsg &&
        msg.keyEvent.code == KeyCode.rune &&
        msg.keyEvent.text.length > 1) {
      return withFreshCtrlCWindow(msg, () => _handleMultiCharRunes(msg));
    }

    if (msg is KeyMsg) {
      return withFreshCtrlCWindow(
        msg,
        () => handleKey(msg),
        keepWindow: msg.key == 'ctrl+c',
      );
    }
    return (this, null);
  }

  UiUpdate _handleModelsRefresh() {
    // Only refresh while the model picker is actually open — the message
    // also arrives when the slash menu (or no menu) is up and must not
    // clobber its items.
    if (modelPickerOpen) return _refreshedModelMenu();
    return (this, null);
  }

  /// Theme switched (issue #279): drop rendered-color caches and repaint.
  /// The wrap cache holds text geometry only (colors apply at emit time),
  /// so invalidation is a cache reset plus a redraw on the next frame
  /// boundary — never a torn frame (E1).
  UiUpdate _handleThemeChanged() {
    final copy = copyWith(menuSelected: menuSelected);
    copy.wrapCache = WrapCache();
    // The sticky echo caches formatted rows keyed on width+content —
    // both unchanged by a theme switch — so drop it explicitly or the
    // pinned lines keep the old palette until the next submit.
    copy.stickyFmtSource = null;
    return (copy, null);
  }

  /// Rebuilds the open model picker's items, keeping the selection in
  /// bounds.
  UiUpdate _refreshedModelMenu() {
    final items = callbacks.buildModelMenu(modelFilter, termWidth);
    final selected = items.isEmpty
        ? 0
        : menuSelected.clamp(0, items.length - 1);
    return (copyWith(menuItems: items, menuSelected: selected), null);
  }

  UiUpdate _handleOpenModelMenu() {
    final items = callbacks.buildModelMenu('', termWidth);
    return (
      copyWith(
        menuOpen: true,
        menuModelMode: true,
        modelFilter: '',
        menuItems: items,
        // The models picker rebuilds via buildModelMenu — the generic
        // pickers' local-filter base does not apply here.
        menuAllItems: const [],
        menuSelected: 0,
        pickerId: 'models',
        pickerTitle: '',
      ),
      null,
    );
  }

  UiUpdate _handleOpenPicker(OpenPickerMsg msg) {
    final reveal = pickerRevealOpen(msg);
    if (reveal != null) return reveal;
    return (
      copyWith(
        menuOpen: true,
        menuModelMode: true,
        modelFilter: '',
        menuItems: msg.items,
        menuAllItems: msg.items,
        menuSelected: msg.initialIndex.clamp(
          0,
          msg.items.isEmpty ? 0 : msg.items.length - 1,
        ),
        pickerId: msg.pickerId,
        pickerTitle: msg.title,
      ),
      null,
    );
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  Cmd schedulePickerReveal(int delayMs) {
    return () async {
      await Future<void>.delayed(Duration(milliseconds: delayMs));
      return const RevealPickerRowsMsg();
    };
  }

  /// Reveals the next picker row; re-arms while rows remain. A close, a
  /// full reveal, or an ACTIVE TYPE-TO-FILTER stops the chain: the filter
  /// owns [menuItems] (the rows are the filtered set) and the leg must
  /// never clobber it with an unfiltered prefix (a reveal landing on a
  /// closed picker is a no-op — the menu keys rebuilt/cleared [menuItems]
  /// in between).
  UiUpdate _handleRevealPickerRows() {
    final all = menuAllItems;
    if (!menuOpen || modelFilter.isNotEmpty || menuItems.length >= all.length) {
      return (this, null);
    }
    final revealed = (menuItems.length + 1).clamp(0, all.length);
    final model = copyWith(menuItems: all.take(revealed).toList());
    // The row set is complete after this leg — nothing left to schedule.
    if (revealed >= all.length) return (model, null);
    return (model, pickerRevealNextCmd());
  }

  UiUpdate _handleMultiCharRunes(KeyPressMsg msg) {
    Model current = this;
    Cmd? lastCmd;
    for (final ch in msg.keyEvent.text.split('')) {
      final (next, cmd) = current.update(
        KeyPressMsg(TeaKey(code: KeyCode.rune, text: ch)),
      );
      current = next;
      if (cmd != null) lastCmd = cmd;
    }
    return (current, lastCmd);
  }

  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiModel updateMenuForEditedInput(FaTuiModel model) =>
      updateMenuForInput(model, callbacks);
}
