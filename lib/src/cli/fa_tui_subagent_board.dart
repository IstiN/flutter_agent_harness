// The subagent status board's live region (gh-1415): message dispatch +
// the frame painter. One compact line per subagent — glyph, state verb,
// name, age, cost — pre-rendered by the host's TaskBoardRegion
// (subagent_board.dart); the model only stores and paints them.
//
// Lives in its own library to keep fa_tui.dart under the repo's
// 2800-line gate (same pattern as fa_tui_rows.dart).


import 'package:meta/meta.dart';

import 'subagent_board.dart';

import 'fa_tui.dart';

/// Internal: shared across the fa_tui facade files.
extension TuiSubagentBoard on FaTuiModel {
  /// The board's push (gh-1415): the host replaces the whole row set; an
  /// empty list hides the region (quiet zero — AC4).
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleSubagentBoard(SubagentBoardMsg msg) =>
      (copyWith(subagentBoardRows: msg.rows), null);

  /// The subagent rows one frame paints — exactly [plan.subagents] of
  /// them, the count the budget paid for (single-source with
  /// [framePlanFor]). Under a squeezed frame the ranking keeps LIVE rows
  /// ahead of settled summaries (a long-lived child that spawned before
  /// later, already-settled siblings is never dropped while dim
  /// one-liners persist — review thread 4), each block newest-first: the
  /// job-board precedent the squeeze test pins (the newest rows keep the
  /// region), with settled summaries yielding oldest-first. Unsqueezed,
  /// the full set keeps its spawn order (AC2).
  List<SubagentBoardRow> _visibleSubagentRows(FramePlan plan) {
    final rows = subagentBoardRows;
    if (plan.subagents >= rows.length) return rows;
    if (plan.subagents <= 0) return const [];
    final ranked = [
      ...rows.where((r) => r.bright).toList().reversed, // live, newest first
      ...rows.where((r) => !r.bright).toList().reversed, // settled, newest 1st
    ];
    return ranked.take(plan.subagents).toList();
  }

  /// Paints the region directly above the busy row: bright rows paint
  /// plain (the live set + the settle flash), settled summaries dim. Every
  /// row clips cell-aware at the live width (resize-safe, E4) — the
  /// renderer's own narrow-width ladder already dropped the preview first
  /// (E1); this belt only fires on a resize race.
  /// Internal: shared across the fa_tui facade files.
  @internal
  int writeSubagentBoard(StringBuffer b, int row, FramePlan plan) {
    for (final boardRow in _visibleSubagentRows(plan)) {
      final text = clipToWidth(boardRow.text);
      b.writeln(boardRow.bright ? text : faTuiDim(text));
      row++;
    }
    return row;
  }
}
