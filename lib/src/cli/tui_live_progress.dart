// Pure helpers behind the gh-2851 TUI live progress region: the bounded
// Thinking preview block, the Preparing-tool row grammar, and the escape
// sanitizer every region line passes through. No IO, no TUI imports beyond
// width math — everything here is deterministic and unit-pinned in
// test/cli/tui_live_progress_test.dart.
//
// Security shape (gh-2851 AC7): thinking deltas and streamed tool args are
// attacker-influenced model output. Every byte that reaches the region goes
// through [sanitizeLiveText] (terminal escape/control stripping) on top of
// the caller-side `redactRendered` pass (secret masking, live-mutable), so
// the region can never become a terminal-injection or secret-leak channel.
library;

import 'ansi_markdown.dart' show wrapAnsiLine;

/// Default visible tail lines of the Thinking preview (gh-2851 AC1: 3 by
/// default, owner open question 1 — "default 3 in v1"; the
/// `tui.thinkingPreviewLines` config key stays second tier).
const kTuiThinkingPreviewLines = 3;

/// The preview's clamp ceiling (gh-2851 AC1: configurable 1..5 when the
/// knob lands).
const kTuiThinkingPreviewMaxLines = 5;

/// Clamps a preview line count into the 1..5 window.
int clampPreviewLines(int requested) =>
    requested.clamp(1, kTuiThinkingPreviewMaxLines);

/// Strips terminal escape and control sequences from model output headed
/// for the live region: CSI/SGR, OSC (BEL- and ST-terminated), other ESC
/// pairs, and C0 controls — everything except printable text and newlines.
/// The region is plain pre-rendered text (the model clips per frame at the
/// live width, like the job board), so a crafted OSC 8 hyperlink or cursor
/// move inside a thinking delta or a tool-arg path must render as nothing
/// at all, never as terminal state change.
String sanitizeLiveText(String text) {
  if (!text.contains('\x1b')) return _stripControl(text);
  var out = _stripOsc(text);
  out = _stripCsi(out);
  out = _stripEscPairs(out);
  return _stripControl(out);
}

final RegExp _oscPattern = RegExp('\x1b\\][^\x07\x1b]*(\x07|\x1b\\\\)');
final RegExp _csiPattern = RegExp('\x1b\\[[0-9;?]*[A-Za-z]');
final RegExp _escPairPattern = RegExp('\x1b.[^\\[]');

String _stripOsc(String text) => text.replaceAll(_oscPattern, '');
String _stripCsi(String text) => text.replaceAll(_csiPattern, '');
String _stripEscPairs(String text) => text.replaceAll(_escPairPattern, '');

String _stripControl(String text) => text.split('').where((ch) {
  final code = ch.codeUnitAt(0);
  // C1 (U+0080–U+009F) is the 8-bit twin block of the C0 controls —
  // U+009B CSI, U+0090 DCS, U+0085 NEL, U+008D RI — and DEL carries no
  // payload; both blocks are stripped so the region can never drive the
  // terminal (AC7).
  return code == 0x0a || (code >= 0x20 && code < 0x7f) || code >= 0xa0;
}).join();

/// The Thinking preview block for one frame: the `Thinking Ns · X chars`
/// header plus the rolling tail of the current thinking block, word-wrapped
/// to the live terminal width, at most [maxLines] visible lines (clamped
/// 1..5). Whitespace-only thinking paints no block (E1: no phantom block,
/// the first non-whitespace line opens the preview). Returns PLAIN strings
/// — the host dims them with the region's style; [tailText] must already be
/// redacted (the caller renders the buffer through `redactRendered`).
List<String> thinkingPreviewLines({
  required String tailText,
  required int charCount,
  required int elapsedSeconds,
  required int width,
  int maxLines = kTuiThinkingPreviewLines,
  bool withHeader = true,
}) {
  final clean = sanitizeLiveText(tailText);
  final wrapWidth = width <= 0 ? 80 : width;
  final wrapped = <String>[
    for (final line in clean.split('\n')) ...wrapAnsiLine(line, wrapWidth),
  ];
  final lines = clampPreviewLines(maxLines);
  var tail = wrapped.length <= lines
      ? wrapped
      : wrapped.sublist(wrapped.length - lines);
  while (tail.isNotEmpty && tail.first.trim().isEmpty) {
    tail = tail.sublist(1);
  }
  if (tail.isEmpty) return const [];
  if (!withHeader) return tail;
  return [_thinkingHeader(elapsedSeconds, charCount), ...tail];
}

/// The preview header: honest elapsed (wall clock from the window start)
/// and an honest char count — chars, never a token claim (open question 5:
/// chars in v1, the meter's estimate stays out).
String _thinkingHeader(int elapsedSeconds, int charCount) =>
    'Thinking ${elapsedSeconds}s · ${formatCharCount(charCount)}';

/// `42 chars` under a kilobyte, `2.8k chars` past it (UC-1's shape).
String formatCharCount(int chars) {
  if (chars < 1000) return '$chars chars';
  final tenth = (chars / 100).round() / 10;
  return tenth <= 0 ? '$chars chars' : '${_trimTrailingZero(tenth)}k chars';
}

String _trimTrailingZero(double value) =>
    value == value.roundToDouble() ? value.toInt().toString() : '$value';

/// The Preparing-tool row (gh-2851 AC4): `Preparing write · path` when the
/// detail is derivable, the honest `Preparing write…` while the arguments
/// are still incomplete. The detail is sanitized here too — a path streamed
/// as tool args is model output.
String preparingToolRow(String toolName, String detail) {
  final clean = sanitizeLiveText(detail).trim();
  return clean.isEmpty
      ? 'Preparing $toolName…'
      : 'Preparing $toolName · $clean';
}
