// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Pure line, sorting, and translation helpers for the memory shell.

/// Drops the empty element a trailing newline produces when splitting.
void dropTrailingEmpty(List<String> lines) {
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
}

/// The head/tail selection of [lines]: the first [count], or the last
/// [count] for tail (a count past the length keeps everything).
List<String> headTailLines(List<String> lines, int count, bool head) {
  if (head) return lines.take(count).toList();
  return lines.skip(lines.length > count ? lines.length - count : 0).toList();
}

/// Line-list output text: the joined lines plus their trailing newline;
/// empty stays empty.
String joinedLines(List<String> lines) {
  final out = lines.join('\n');
  return out.isEmpty ? '' : '$out\n';
}

/// Numeric-aware comparator: unparseable words sort as 0.
int numericCompare(String a, String b) {
  final na = num.tryParse(a.trim()) ?? 0;
  final nb = num.tryParse(b.trim()) ?? 0;
  return na.compareTo(nb);
}

/// Reverses [lines] in place.
void sortReverse(List<String> lines) {
  final reversed = lines.reversed.toList();
  lines
    ..clear()
    ..addAll(reversed);
}

/// Deduplicates [lines] in place, keeping first occurrences.
void sortUnique(List<String> lines) {
  final seen = <String>{};
  lines.retainWhere(seen.add);
}

/// Applies the -r/-u post-ordering: reversal then first-occurrence
/// deduplication, in place.
void sortPost(
  List<String> lines, {
  required bool reverse,
  required bool unique,
}) {
  if (reverse) sortReverse(lines);
  if (unique) sortUnique(lines);
}

/// Sorts [lines] in place: numeric-aware under [numeric], then -r/-u.
void sortLines(
  List<String> lines, {
  required bool reverse,
  required bool unique,
  required bool numeric,
}) {
  lines.sort(numeric ? numericCompare : null);
  sortPost(lines, reverse: reverse, unique: unique);
}

/// Deletes every character in [chars] from [input].
String trDelete(String input, Set<String> chars) =>
    input.split('').where((c) => !chars.contains(c)).join();

/// The per-character translate map: SET1[i] → SET2[i], the last SET2
/// character covering any excess.
Map<String, String> trMap(List<String> set1, List<String> set2) {
  final map = <String, String>{};
  for (var i = 0; i < set1.length; i++) {
    map[set1[i]] = i < set2.length ? set2[i] : set2.last;
  }
  return map;
}

/// Translates [input] through [map]; unmapped characters pass through.
String trTranslate(String input, Map<String, String> map) =>
    input.split('').map((c) => map.containsKey(c) ? map[c]! : c).join();

/// The tr output for stdin [input]: SET2-less deletion or translation.
String trOutput(
  String input,
  List<String> set1,
  List<String>? set2,
  bool delete,
) {
  if (delete) {
    return trDelete(input, set1.toSet());
  }
  return trTranslate(input, trMap(set1, set2!));
}

/// POSIX `tr` character classes, in match order.
const trClasses = <String, String>{
  '[:lower:]': 'abcdefghijklmnopqrstuvwxyz',
  '[:upper:]': 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
  '[:digit:]': '0123456789',
  '[:alnum:]': 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789',
  '[:space:]': ' \t\n\r\f\v',
};

/// The characters of the POSIX class starting at [i], or null.
String? trClassAt(String set, int i) {
  for (final entry in trClasses.entries) {
    if (set.startsWith(entry.key, i)) return entry.value;
  }
  return null;
}

/// Whether the `a-z` range form starts at [i].
bool trRangeStartsAt(String set, int i) =>
    i + 2 < set.length && set[i + 1] == '-';

/// Expands the `a-z` range at [i] into [result]; returns the next index.
int trRangeAt(String set, int i, List<String> result) {
  final start = set.codeUnitAt(i);
  final end = set.codeUnitAt(i + 2);
  for (var c = start; c <= end; c++) {
    result.add(String.fromCharCode(c));
  }
  return i + 3;
}

/// Expands the class or range form at [i] into [result]; null when [i]
/// starts neither (the caller emits the literal character).
int? trExpandedAt(String set, int i, List<String> result) {
  final chars = trClassAt(set, i);
  if (chars != null) {
    result.addAll(chars.split(''));
    return i + 9;
  }
  if (trRangeStartsAt(set, i)) {
    return trRangeAt(set, i, result);
  }
  return null;
}

/// The printf format escape carried by a `\` + letter (`\n`, `\t`,
/// `\r`), or null when the letter is not one.
String? printfLetterEscape(String ch) => switch (ch) {
  'n' => '\n',
  't' => '\t',
  'r' => '\r',
  _ => null,
};

/// The printf format escape carried by `\` + [ch], or null when printf
/// writes the pair literally.
String? printfEscape(String ch) {
  final letter = printfLetterEscape(ch);
  if (letter != null) return letter;
  if (ch == '0') return '\x00';
  if (ch == '\\') return '\\';
  return null;
}

/// Whether [i] opens a backslash escape pair in [input].
bool atEscapePair(String input, int i) =>
    input[i] == '\\' && i + 1 < input.length;

/// Interprets the backslash escapes printf understands in its format
/// string (`\n`, `\t`, `\r`, `\\`, `\0`).
String unescapePrintf(String input) {
  final buffer = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    if (atEscapePair(input, i)) {
      final escape = printfEscape(input[i + 1]);
      if (escape != null) {
        buffer.write(escape);
        i++;
        continue;
      }
    }
    buffer.write(input[i]);
  }
  return buffer.toString();
}

/// POSIX `echo -e` escape char → literal (the subset the sandbox
/// honors; issue #1713 data table).
const echoEscapes = {'n': '\n', 't': '\t', 'r': '\r', '\\': '\\', '0': '\x00'};

String interpretEchoEscapes(String input) {
  final buffer = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final escape = echoEscapeAt(input, i);
    if (escape == null) {
      buffer.write(input[i]);
      continue;
    }
    buffer.write(escape);
    i++;
  }
  return buffer.toString();
}

/// The escape sequence starting at [input] index [i], or `null`.
String? echoEscapeAt(String input, int i) {
  if (input[i] != '\\' || i + 1 >= input.length) return null;
  return echoEscapes[input[i + 1]];
}
