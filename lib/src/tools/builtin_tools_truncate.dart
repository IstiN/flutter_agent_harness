/// Truncation machinery for tool output (pi's `tools/truncate.ts`): the [Truncation] result, [truncateHead], and [truncateTail], shared by the `read`, `ls`, and `bash` tools. Split out of `builtin_tools.dart` to keep that file under the repo line gate; now a standalone library in the same facade family (cross-file privates promoted with `@internal`).
library;

import 'dart:convert';

import 'package:meta/meta.dart';

import 'builtin_tools.dart';

typedef KeptTruncatedBy = ({List<String> kept, TruncatedBy truncatedBy});

/// "Unbounded" line cap for truncation helpers: 2^62 as a literal because
/// dart2js shifts are 32-bit — `1 << 62` evaluates to 0 on web, which would
/// truncate everything (issue #1074).
///
/// Internal: shared across the builtin_tools facade files.
@internal
const unboundedMaxLines = 0x4000000000000000;

// ---------------------------------------------------------------------------
// Truncation (ported from pi's tools/truncate.ts)
// ---------------------------------------------------------------------------

/// Which limit truncated the output.
///
/// Internal: shared across the builtin_tools facade files.
@internal
enum TruncatedBy { lines, bytes }

/// Internal: shared across the builtin_tools facade files.
@internal
final class Truncation {
  const Truncation({
    required this.content,
    required this.truncated,
    required this.totalLines,
    required this.outputLines,
    this.truncatedBy,
    this.firstLineExceedsLimit = false,
  });
  final String content;
  final bool truncated;
  final int totalLines;
  final int outputLines;
  final TruncatedBy? truncatedBy;
  final bool firstLineExceedsLimit;
}

List<String> _splitLinesForCounting(String content) {
  if (content.isEmpty) return const [];
  final lines = content.split('\n');
  if (content.endsWith('\n')) lines.removeLast();
  return lines;
}

/// Internal: shared across the builtin_tools facade files.
@internal
int byteLength(String text) => utf8.encode(text).length;

/// Formats a byte count as a human-readable size (pi's `formatSize`) — moved
/// to `tool_format.dart` and re-exported here for compatibility.

/// Keeps the first [maxLines] lines / [maxBytes] bytes of [content],
/// never returning partial lines (pi's `truncateHead`).
///
/// Internal: shared across the builtin_tools facade files.
@internal
Truncation truncateHead(
  String content, {
  int maxLines = defaultToolMaxLines,
  int maxBytes = defaultToolMaxBytes,
}) {
  final lines = _splitLinesForCounting(content);
  final totalBytes = byteLength(content);
  if (lines.length <= maxLines && totalBytes <= maxBytes) {
    return Truncation(
      content: content,
      truncated: false,
      totalLines: lines.length,
      outputLines: lines.length,
    );
  }
  if (lines.isNotEmpty && byteLength(lines.first) > maxBytes) {
    return Truncation(
      content: '',
      truncated: true,
      totalLines: lines.length,
      outputLines: 0,
      truncatedBy: TruncatedBy.bytes,
      firstLineExceedsLimit: true,
    );
  }
  final (:kept, :truncatedBy) = _keptHeadLines(lines, maxLines, maxBytes);
  return Truncation(
    content: kept.join('\n'),
    truncated: true,
    totalLines: lines.length,
    outputLines: kept.length,
    truncatedBy: kept.length >= maxLines ? TruncatedBy.lines : truncatedBy,
  );
}

/// The keep-loop of [truncateHead]: walks [lines] in order, keeping whole
/// lines until [maxLines] or [maxBytes] is hit, and reports which limit
/// stopped the walk.
KeptTruncatedBy _keptHeadLines(List<String> lines, int maxLines, int maxBytes) {
  final kept = <String>[];
  var keptBytes = 0;
  var truncatedBy = TruncatedBy.lines;
  for (var i = 0; i < lines.length && i < maxLines; i++) {
    final lineBytes = byteLength(lines[i]) + (i > 0 ? 1 : 0);
    if (keptBytes + lineBytes > maxBytes) {
      truncatedBy = TruncatedBy.bytes;
      break;
    }
    kept.add(lines[i]);
    keptBytes += lineBytes;
  }
  return (kept: kept, truncatedBy: truncatedBy);
}

/// Keeps the last [maxLines] lines / [maxBytes] bytes of [content],
/// never returning partial lines (subset of pi's `truncateTail`).
///
/// Internal: shared across the builtin_tools facade files.
@internal
Truncation truncateTail(
  String content, {
  int maxLines = defaultToolMaxLines,
  int maxBytes = defaultToolMaxBytes,
}) {
  final lines = _splitLinesForCounting(content);
  final totalBytes = byteLength(content);
  if (lines.length <= maxLines && totalBytes <= maxBytes) {
    return Truncation(
      content: content,
      truncated: false,
      totalLines: lines.length,
      outputLines: lines.length,
    );
  }
  final kept = <String>[];
  var keptBytes = 0;
  var truncatedBy = TruncatedBy.lines;
  for (var i = lines.length - 1; i >= 0 && kept.length < maxLines; i--) {
    final lineBytes = byteLength(lines[i]) + (kept.isNotEmpty ? 1 : 0);
    if (keptBytes + lineBytes > maxBytes) {
      truncatedBy = TruncatedBy.bytes;
      break;
    }
    kept.insert(0, lines[i]);
    keptBytes += lineBytes;
  }
  return Truncation(
    content: kept.join('\n'),
    truncated: true,
    totalLines: lines.length,
    outputLines: kept.length,
    truncatedBy: kept.length >= maxLines ? TruncatedBy.lines : truncatedBy,
  );
}
