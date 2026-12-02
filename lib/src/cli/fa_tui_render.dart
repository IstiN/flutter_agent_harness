
import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'ansi_markdown.dart';
import 'tui_prompt.dart';


import 'fa_tui.dart';


extension FaTuiModelRender on FaTuiModel {
  /// Internal: shared across the fa_tui facade files.
  @internal
  List<String> formattedStickyRows(int width) {
    final src = stickyLines;
    final cached = stickyFmtRows;
    final cachedSrc = stickyFmtSource;
    if (stickyFmtWidth == width &&
        cachedSrc != null &&
        cachedSrc.length == src.length) {
      var same = true;
      for (var i = 0; i < src.length; i++) {
        if (cachedSrc[i] != src[i]) {
          same = false;
          break;
        }
      }
      if (same) return cached;
    }
    final md = AnsiMarkdown(width: width);
    final rows = [for (final line in src) md.formatLine(line)];
    stickyFmtSource = List.of(src);
    stickyFmtWidth = width;
    stickyFmtRows = rows;
    return rows;
  }

  /// Whether a turn echo is ARMED to pin: a run streams and an echo
  /// exists; whether it pins is the frame plan's call — [framePlanFor]
  /// dedupes the pin against the painted window (#917). No scroll math.
  /// Internal: shared across the fa_tui facade files.
  @internal
  bool get stickyArmed => busy && stickyLines.isNotEmpty && stickyIndex >= 0;

  /// The first wrapped row just past the pinned echo (rows are counted
  /// wrapped — earlier lines may wrap — and the echo counts as out of a
  /// window iff the window top is at or past this row). Served from the
  /// shared wrap cache, refreshed here when stale. Comparing against the
  /// RAW [stickyIndex] line instead once pinned a duplicate while the
  /// message was still visible in the chat.
  ///
  /// Returns -1 when the cache holds no row starts (no geometry to dedupe
  /// against) — callers keep the echo with the transcript then.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int echoEndRow() {
    wrappedLines();
    final starts = wrapCache.lineStartRows;
    if (starts.isEmpty) return -1;
    final echoEndLine = (stickyIndex + stickyEchoLineCount).clamp(
      0,
      starts.length - 1,
    );
    return starts[echoEndLine];
  }

  /// The visible window of menu items (start inclusive, end exclusive).
  /// Internal: shared across the fa_tui facade files.
  @internal
  MenuWindow menuWindow() {
    // Issue #706: the window must fit the glass. The classic fixed
    // 6-row window plus its title/hint/footer chrome could exceed a
    // short terminal; the frame then overran and the hard glass guard
    // cropped the menu's TOP — the title and first items became
    // selectable-but-invisible while the '↑ more' hint below stayed
    // painted (list top unreachable). The cap starts from the classic
    // reserve (progress indicator + frame rules + status = 4, one input
    // row, the menu title, both scroll hints, the models-picker footer)
    // and then shrinks until the rows the window will ACTUALLY render —
    // counted by the same [_menuLines] math [menuReservedLines] uses —
    // fit under the 5 fixed chrome rows: a fixed reserve cannot know
    // the group-header rows the slash menu interleaves (#275), and
    // ignoring them let grouped menus reopen the top-crop. Floor 1
    // keeps even a degenerate terminal functional (E3).
    var maxVisible = (termHeight - 9).clamp(1, 6);
    while (maxVisible > 1) {
      final (start, end) = _windowFor(maxVisible);
      if (5 + _menuLines(start, end) <= termHeight) break;
      maxVisible--;
    }
    return _windowFor(maxVisible);
  }

  /// The item window a [maxVisible]-row cap would show (the pure half
  /// of [menuWindow]; the cap loop re-evaluates it as it shrinks).
  MenuWindow _windowFor(int maxVisible) {
    var start = 0;
    if (menuItems.length > maxVisible) {
      start = (menuSelected - (maxVisible ~/ 2)).clamp(
        0,
        menuItems.length - maxVisible,
      );
    }
    final end = menuItems.length < start + maxVisible
        ? menuItems.length
        : start + maxVisible;
    return (start, end);
  }

  /// Exact number of lines the open menu occupies in the view (including
  /// the models-table footer hint row when a models-family picker is open).
  /// Internal: shared across the fa_tui facade files.
  @internal
  int get menuReservedLines {
    if (!menuOpen || menuItems.isEmpty) return 0;
    final (start, end) = menuWindow();
    return _menuLines(start, end);
  }

  /// Lines the window `[start, end)` renders: title + items + group
  /// headers + '↑/↓ more' hints + the models-picker footer. The cap in
  /// [menuWindow] and the frame-height budget both pay THIS number, so
  /// a window that fits the budget here cannot overrun the glass.
  int _menuLines(int start, int end) {
    var lines = 1 + (end - start); // title + items
    lines += _groupHeadersIn(start, end); // section headers
    if (start > 0) lines++; // '↑ more'
    if (end < menuItems.length) lines++; // '↓ more'
    if (modelPickerFamilyOpen) lines++; // footer hint
    return lines;
  }

  /// Group-header rows the visible window renders (one per group change,
  /// issue #275) — the height math and the renderer must agree.
  int _groupHeadersIn(int start, int end) {
    var count = 0;
    var last = '';
    for (var i = start; i < end; i++) {
      final group = menuItems[i].group;
      if (group.isNotEmpty && group != last) count++;
      last = group;
    }
    return count;
  }

  /// Prompt-mode frame tail: the prompt zone replaces the input zone and
  /// the status row owns the bottom; no physical cursor anywhere.
  /// Internal: shared across the fa_tui facade files.
  @internal
  View promptModeView(StringBuffer b) {
    for (final line in renderTuiPrompt(prompt!, termWidth)) {
      b.writeln(line);
    }
    b.writeln(); // spacer
    b.write(statusRow());
    return View(
      content: cropToGlass(b.toString()),
      cursor: null,
      mouseMode: viewMouseMode,
    );
  }

  /// Hard glass guard (#503): whatever the sections miscounted, the frame
  /// must NEVER exceed the terminal — in a shorter terminal the rows past
  /// the bottom clamp onto the last row and overwrite the status with
  /// blanks (owner: status gone at 100x10). Drops the overflow from the
  /// TOP (oldest history/padding — the most dispensable rows) so the
  /// bottom chrome always lands on the glass. Frame rows are complete
  /// self-contained lines by construction, so dropping leading lines is
  /// ANSI-safe. Caveat: hit-regions shift by the dropped count on this
  /// rare path; the next frame re-derives them.
  /// Internal: shared across the fa_tui facade files.
  @internal
  String cropToGlass(String body) {
    final paintedRows = faTuiLineCount(body);
    if (paintedRows <= termHeight || termHeight <= 0) return body;
    var idx = 0;
    for (var d = paintedRows - termHeight; d > 0; d--) {
      final nl = body.indexOf('\n', idx);
      if (nl < 0) break;
      idx = nl + 1;
    }
    return body.substring(idx);
  }

  /// The menu title row: '[Commands]' for the slash menu, otherwise the
  /// picker title with the active filter.
  String _menuTitle() {
    if (!menuModelMode) return '[Commands]';
    final title = pickerId == 'models' ? 'Select model' : pickerTitle;
    return modelFilter.isNotEmpty ? '[$title: $modelFilter]' : '[$title]';
  }

  /// The slash/model/picker menu block above the input zone. A picker whose
  /// filter matched nothing keeps its title row plus a dim '(no matches)'
  /// hint — vanishing entirely would hide the query being edited.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeMenu(StringBuffer b, int baseRow) {
    if (!menuOpen) return 0;
    if (menuItems.isEmpty) {
      if (menuModelMode) {
        b.writeln(faTuiAccent2(_menuTitle()));
        b.writeln(faTuiDim('  (no matches)'));
        return 2;
      }
      return 0;
    }
    b.writeln(faTuiAccent2(_menuTitle()));
    return 1 + writeMenuItems(b, baseRow + 1);
  }
}
