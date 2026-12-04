
import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'tui_editor.dart';
import 'tui_prompt.dart';


import 'fa_tui.dart';


extension FaTuiModelKeys on FaTuiModel {
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleKey(KeyMsg msg) {
    // Hub overlay: a full-screen modal owns every key while open (before
    // prompt/menu so the overlay is not shortcut through those zones).
    if (hub != null) return handleHubKey(msg);

    // Prompt mode: route keys to the interactive prompt zone.
    if (prompt != null) return _handlePromptKey(msg);

    // Picker mode: arrows navigate, enter/tab select, esc closes.
    if (menuOpen && menuModelMode) return handlePickerKey(msg);

    // Slash/menu mode: arrows navigate, enter/tab accept, esc closes, and
    // typing keeps editing so `/models` can be typed in full. Path
    // overlays (@token / !word) are passive — Tab accepts, Enter keeps
    // submitting (issue #275 review).
    if (menuOpen) {
      if (menuTokenStart > 0) {
        final pathKey = handlePathMenuKey(msg);
        if (pathKey != null) return pathKey;
      } else {
        return handleSlashMenuKey(msg);
      }
    }

    // Normal input editing.
    return _handleControlKey(msg) ??
        _handleJumpLiveKey(msg) ??
        _handleScrollKey(msg) ??
        _handleCursorNavKey(msg) ??
        _handleEditKey(msg);
  }

  /// Normal-mode control keys (submit/steer/newline/interrupt/abort); null
  /// when the key belongs to another cluster.
  UiUpdate? _handleControlKey(KeyMsg msg) {
    return handlePasteImageKey(msg) ??
        _handleSubmitKeys(msg) ??
        _handleQueueKeys(msg) ??
        handleInterruptKeys(msg);
  }

  /// Normal-mode submit keys (enter/ctrl+s) and the newline-insertion
  /// fallbacks (ctrl+o/ctrl+j); null when the key belongs to another cluster.
  UiUpdate? _handleSubmitKeys(KeyMsg msg) {
    switch (msg.key) {
      case 'enter':
        return _handleEnterKey();
      case 'ctrl+s':
        if (busy) {
          // Marks the pending input as a steering row (AC2 badge has a
          // production producer), then steers the whole queue — the
          // steered payload is unchanged.
          final pending = inputText.trim();
          var model = this;
          if (pending.isNotEmpty) {
            final (enqueued, _) = model.enqueue(pending, steer: true);
            model = enqueued;
          }
          return model.steerAll(includePending: false);
        }
        // Ctrl+S always submits, regardless of terminal Shift+Enter support.
        final text = inputText.trim();
        if (text.isEmpty) return (this, null);
        return submit(text);
      case 'ctrl+o':
      case 'ctrl+j':
      case 'shift+enter':
      case 'alt+enter':
        // Fallback newline insertion (modifyOtherKeys Shift+Enter is mapped
        // to Ctrl+O by the input preprocessor on supporting terminals;
        // kitty-protocol terminals deliver Shift+Enter as a literal
        // 'shift+enter' keystroke — it used to fall through and die as a
        // no-op; legacy terminals without kitty/modifyOtherKeys send the
        // ESC CR encoding, which decodes as 'alt+enter').
        return _insertNewlineAtCursor();
      default:
        return null;
    }
  }

  /// Queue-row keys while a run streams: ctrl+x deletes the last queued
  /// row (issue #275 AC2). Idle ctrl+x is NOT handled here — it stays an
  /// unhandled combo that must never insert its letter.
  UiUpdate? _handleQueueKeys(KeyMsg msg) {
    if (msg.key != 'ctrl+x') return null;
    if (!busy || queue.isEmpty) return (this, null);
    return (copyWith(queue: queue.sublist(0, queue.length - 1)), null);
  }

  /// Normal-mode Enter: submit, queue while busy, or Shift+Enter newline.
  UiUpdate _handleEnterKey() {
    // Enter submits; Shift+Enter inserts a newline. Terminals that do not
    // distinguish Shift+Enter in the input stream use the host modifier
    // check (Core Graphics on macOS, session-gated — issue #355).
    if (callbacks.isShiftPressed?.call() ?? false) {
      return _insertNewlineAtCursor();
    }
    final line = inputText.trim();
    // Empty submits are NOT dropped: guided flows (custom provider
    // setup) use "empty = keep the default" answers, and the host's
    // line handler ignores stray empties outside a pending prompt.
    if (busy &&
        line.isNotEmpty &&
        !line.startsWith('/') &&
        !line.startsWith('!')) {
      // While a run streams, plain messages queue up (kimi-cli); slash
      // and bang commands execute immediately via the normal path.
      return enqueue(line);
    }
    return submit(line);
  }

  /// Normal-mode history scroll keys; null when the key belongs to another
  /// cluster.
  UiUpdate? _handleScrollKey(KeyMsg msg) {
    return _handleArrowScrollKey(msg) ?? _handlePageScrollKey(msg);
  }

  /// The ↑ arm of the arrow scroll cluster. Browsing: step to the older
  /// entry (stop at the oldest). With an empty input ↑ first pops the
  /// message queue, then browses the submitted-message history, else
  /// nudges the viewport up one row.
  UiUpdate _handleArrowScrollUp() {
    if (historyIndex != -1) {
      if (historyIndex > 0) {
        final index = historyIndex - 1;
        final entry = inputHistory[index];
        return (
          copyWith(historyIndex: index, inputText: entry, cursor: entry.length),
          null,
        );
      }
      return (this, null);
    }
    if (inputText.isEmpty) {
      // With a non-empty queue, ↑ pops the last queued message back into
      // the input for editing (kimi-cli).
      if (queue.isNotEmpty) {
        final popped = queue.last;
        return (
          copyWith(
            queue: queue.sublist(0, queue.length - 1),
            inputText: popped.text,
            cursor: popped.text.length,
          ),
          null,
        );
      }
      // Then the submitted-message history.
      if (inputHistory.isNotEmpty) {
        final index = inputHistory.length - 1;
        final entry = inputHistory[index];
        return (
          copyWith(
            historyIndex: index,
            historyDraft: '',
            inputText: entry,
            cursor: entry.length,
          ),
          null,
        );
      }
      return (scrolledTo(scrollOffset - 1), null);
    }
    return (this, null);
  }

  /// Normal-mode arrow scroll keys (↑/↓); null when the key belongs to
  /// another cluster. With an empty input ↑ first pops the message queue,
  /// then browses the submitted-message history; ↓ walks it back.
  /// Viewport scrolling lives on PgUp/PgDn (and the wheel when captured).
  UiUpdate? _handleArrowScrollKey(KeyMsg msg) {
    switch (msg.key) {
      case 'up':
        return _handleArrowScrollUp();
      case 'down':
        // Browsing: step to the newer entry; past the newest restores the
        // (empty) draft.
        if (historyIndex != -1) {
          if (historyIndex < inputHistory.length - 1) {
            final index = historyIndex + 1;
            final entry = inputHistory[index];
            return (
              copyWith(
                historyIndex: index,
                inputText: entry,
                cursor: entry.length,
              ),
              null,
            );
          }
          final draft = historyDraft ?? '';
          return (
            copyWith(
              historyIndex: -1,
              historyDraft: null,
              inputText: draft,
              cursor: draft.length,
            ),
            null,
          );
        }
        if (inputText.isEmpty) {
          return (scrolledTo(scrollOffset + 1), null);
        }
        return (this, null);
      default:
        return null;
    }
  }

  /// Normal-mode page scroll keys (pgup/pgdown); null when the key belongs
  /// to another cluster. gh-1439: PgUp parks beyond the near-bottom band
  /// (disengages); PgDn re-engages when it lands inside the band (past
  /// the newest content).
  UiUpdate? _handlePageScrollKey(KeyMsg msg) {
    switch (msg.key) {
      case 'pgup':
        return (
          scrolledTo(scrollOffset - viewportHeight, pageGesture: true),
          null,
        );
      case 'pgdown':
        return (
          scrolledTo(scrollOffset + viewportHeight, pageGesture: true),
          null,
        );
      default:
        return null;
    }
  }

  /// gh-1439 re-engage key: End jumps to live when the composer is empty
  /// (one action, count flushed). With composer text End stays the caret
  /// key — the cluster below owns it.
  UiUpdate? _handleJumpLiveKey(KeyMsg msg) {
    if (msg.key != 'end' || inputText.isNotEmpty) return null;
    return (jumpToLive(), null);
  }

  /// Normal-mode cursor motion keys; null when the key belongs to another
  /// cluster.
  UiUpdate? _handleCursorNavKey(KeyMsg msg) {
    final result =
        _handleLeftRightKey(msg) ??
        _handleWordNavKey(msg) ??
        _handleHomeEndKey(msg);
    if (result == null) return null;
    // The completion token is cursor-anchored: motion re-evaluates the
    // overlay (issue #275) — moving off a token closes it, moving onto
    // one opens it.
    final (navModel, navCmd) = result;
    return (updateMenuForEditedInput(navModel as FaTuiModel), navCmd);
  }

  /// Normal-mode left/right arrow keys; null when the key belongs to
  /// another cluster.
  UiUpdate? _handleLeftRightKey(KeyMsg msg) {
    switch (msg.key) {
      case 'left':
        return (copyWith(cursor: cursor > 0 ? cursor - 1 : 0), null);
      case 'right':
        return (
          copyWith(cursor: cursor < inputText.length ? cursor + 1 : cursor),
          null,
        );
      default:
        return null;
    }
  }

  /// Normal-mode word-motion keys; null when the key belongs to another
  /// cluster. Word motion like pi's editor: alt+left/right jump by words.
  UiUpdate? _handleWordNavKey(KeyMsg msg) {
    switch (msg.key) {
      case 'alt+left':
        return (copyWith(cursor: wordStartBefore(inputText, cursor)), null);
      case 'alt+right':
        return (copyWith(cursor: wordEndAfter(inputText, cursor)), null);
      default:
        return null;
    }
  }

  /// Normal-mode home/end keys; null when the key belongs to another
  /// cluster.
  UiUpdate? _handleHomeEndKey(KeyMsg msg) {
    switch (msg.key) {
      case 'home':
      case 'ctrl+a': // readline — also what macOS Cmd+Left sends (^A)
        return (copyWith(cursor: 0), null);
      case 'end':
      case 'ctrl+e': // readline — macOS Cmd+Right (^E)
        return (copyWith(cursor: inputText.length), null);
      default:
        return null;
    }
  }

  /// Normal-mode text-editing keys (deletion and character insert); catches
  /// every key the other clusters did not claim.
  UiUpdate _handleEditKey(KeyMsg msg) {
    final result =
        _handleBackspaceKey(msg) ??
        _handleKillKey(msg) ??
        _handleReadlineKey(msg) ??
        _handleDeleteKey(msg) ??
        handleCharInsertKey(msg);
    // Any real edit exits history browsing (the recalled entry becomes the
    // new draft).
    if (historyIndex == -1) return result;
    final (model, cmd) = result;
    return (
      (model as FaTuiModel).copyWith(historyIndex: -1, historyDraft: null),
      cmd,
    );
  }

  /// Normal-mode backspace; null when the key belongs to another cluster.
  UiUpdate? _handleBackspaceKey(KeyMsg msg) {
    switch (msg.key) {
      case 'backspace':
        if (cursor == 0 || inputText.isEmpty) return (this, null);
        return (
          updateMenuForEditedInput(copyWith(editor: editor.backspace())),
          null,
        );
      default:
        return null;
    }
  }

  /// Normal-mode kill keys on the editor's kill-ring (issue #275): ctrl+u
  /// kills back to the line start, ctrl+w the word before the cursor.
  /// Null when the key belongs to another cluster.
  UiUpdate? _handleKillKey(KeyMsg msg) {
    switch (msg.key) {
      case 'ctrl+u':
        // Kill from the cursor back to the start of the line (readline's
        // unix-line-discard — also what most terminals send for Cmd+Backspace).
        if (cursor == 0) return (this, null);
        return (
          updateMenuForEditedInput(copyWith(editor: editor.killToLineStart())),
          null,
        );
      case 'ctrl+w':
        if (cursor == 0) return (this, null);
        return (
          updateMenuForEditedInput(copyWith(editor: editor.killWordBefore())),
          null,
        );
      default:
        return null;
    }
  }

  /// Readline single-key editing beyond kills (issue #275): ctrl+k kill to
  /// line end, ctrl+y yank (consecutive ctrl+y walks the ring older),
  /// ctrl+t transpose, ctrl+z grouped undo. Null when unclaimed.
  UiUpdate? _handleReadlineKey(KeyMsg msg) {
    final TuiLineEditor edited;
    switch (msg.key) {
      case 'ctrl+k':
        if (cursor >= inputText.length) return (this, null);
        edited = editor.killToLineEnd();
      case 'ctrl+y':
        if (!editor.canYank) return (this, null);
        edited = editor.lastActionWasYank ? editor.yankOlder() : editor.yank();
      case 'ctrl+t':
        edited = editor.transpose();
        if (identical(edited, editor)) return (this, null);
      case 'ctrl+z':
        if (!editor.canUndo) return (this, null);
        edited = editor.undo();
      default:
        return null;
    }
    return (updateMenuForEditedInput(copyWith(editor: edited)), null);
  }

  /// Normal-mode forward delete; null when the key belongs to another
  /// cluster.
  UiUpdate? _handleDeleteKey(KeyMsg msg) {
    switch (msg.key) {
      case 'delete':
        if (cursor >= inputText.length) return (this, null);
        return (
          updateMenuForEditedInput(copyWith(editor: editor.deleteForward())),
          null,
        );
      default:
        return null;
    }
  }

  /// Prompt-mode key routing: forwards the key to [handleTuiPromptKey] and
  /// resolves the host completer when it produces an answer (closing the
  /// prompt zone and handing control back to normal input).
  UiUpdate _handlePromptKey(KeyMsg msg) {
    // Ctrl+V inside a prompt sheet (provider key, secret, ask): the sheet owns
    // typed input, so the terminal's paste gesture never reaches the composer's
    // bracketed-paste path — and this key used to be a silent no-op, which read
    // as "the token cannot be pasted here". Read the clipboard's TEXT and feed
    // the sheet the same PromptPaste a terminal paste produces (masked in a
    // secret field, CRLF-normalised). Without a wired reader the old no-op is
    // preserved, so web/headless hosts keep behaving exactly as before.
    if (msg.key == 'ctrl+v') {
      final reader = callbacks.readClipboardText;
      if (reader == null || prompt == null) return (this, null);
      // The terminal's bracketed paste of this same gesture already landed (or
      // the clipboard read is still in flight): one gesture, one insertion.
      if (pasteboardProbeInFlight()) return (this, null);
      final armed = copyWith();
      final gestureMs = nowFn().millisecondsSinceEpoch;
      armed.pasteboardProbeFiredAtMs = gestureMs;
      return (
        armed,
        () async => PromptClipboardTextMsg(await reader(), gestureMs),
      );
    }
    final key = _promptKeyFromMsg(msg);
    if (key == null) return (this, null);
    final (state: next, resolved: answer) = handleTuiPromptKey(prompt!, key);
    if (answer != null) {
      promptCompleter?.complete(answer);
      promptCompleter = null;
      return (copyWith(clearPrompt: true), null);
    }
    return (copyWith(prompt: next), null);
  }

  /// Re-shapes a dart_tui [KeyMsg] into a transport-neutral [PromptKey] for
  /// the pure-Dart prompt handler.
  PromptKey? _promptKeyFromMsg(KeyMsg msg) {
    return switch (msg.key) {
      // dart_tui maps CR to 'enter' and LF to 'ctrl+j' — both mean Enter.
      // A kitty-protocol Shift+Enter arrives as 'shift+enter' and still
      // means confirm inside a prompt. ctrl+c is NOT mapped here: it stays
      // the global interrupt/quit key.
      'enter' ||
      'ctrl+j' ||
      'shift+enter' ||
      'alt+enter' => const PromptEnter(),
      'ctrl+r' => const PromptCtrlR(),
      'ctrl+u' => const PromptCtrlU(),
      'esc' => const PromptEscape(),
      'tab' => const PromptTab(),
      'backspace' => const PromptBackspace(),
      _ => _promptNavKey(msg) ?? promptChar(msg),
    };
  }

  /// The arrow-key subset of the prompt keys.
  PromptKey? _promptNavKey(KeyMsg msg) => switch (msg.key) {
    'up' => const PromptArrowUp(),
    'down' => const PromptArrowDown(),
    'left' => const PromptArrowLeft(),
    'right' => const PromptArrowRight(),
    _ => null,
  };

  FaTuiUpdate _insertNewlineAtCursor() {
    return (copyWith(editor: editor.insert('\n')), null);
  }
}
