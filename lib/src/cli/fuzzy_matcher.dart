// Fuzzy substring scorer for the composer autocomplete overlay (issue #275).
//
// Score semantics (oh-my-pi autocomplete.ts style):
// - empty needle matches everything with score 0 (full-list browsing);
// - case-insensitive subsequence match; non-match returns null;
// - higher is better; ties break by shorter text, then lexicographic.
//
// ponytail: single scorer, no alphabet tables; swap in a bounds-pruned DFS
// only if a real dataset shows pathological scoring.
library;

import '../utils/list_equals.dart';

typedef ListIntPair = (List<int>, int);

/// One scored candidate: [score], the matched [indices] into the haystack
/// (ascending), and the haystack [text] itself.
class FuzzyMatch implements Comparable<FuzzyMatch> {
  final int score;
  final List<int> indices;
  final String text;

  const FuzzyMatch(this.score, this.indices, this.text);

  @override
  int compareTo(FuzzyMatch other) {
    final byScore = other.score.compareTo(score);
    if (byScore != 0) return byScore;
    final byLength = text.length.compareTo(other.text.length);
    if (byLength != 0) return byLength;
    return text.compareTo(other.text);
  }

  @override
  bool operator ==(Object other) =>
      other is FuzzyMatch &&
      other.score == score &&
      other.text == text &&
      listEquals(other.indices, indices);

  @override
  int get hashCode => Object.hash(score, text, Object.hashAll(indices));

  @override
  String toString() => 'FuzzyMatch($score, $text)';
}

/// Word-boundary separators: after these the next alphanumerics start a
/// camel/snake/kebab word.
final _upperCase = RegExp(r'[A-Z]');

bool _isBoundary(String prev, String ch) {
  if (prev.isEmpty) return true;
  final p = prev.codeUnitAt(0);
  final isSep = p == 0x5F || p == 0x2D || p == 0x20 || p == 0x2F || p == 0x3A;
  final prevLower = p >= 0x61 && p <= 0x7A;
  final chUpper = _upperCase.hasMatch(ch);
  // snake/kebab/space/path separators and camelCase humps are boundaries.
  return isSep || (prevLower && chUpper);
}

/// The greedy left-to-right subsequence walk over the case-folded
/// haystack: the matched indices plus the boundary-aware raw score, or
/// null when the folded needle is not a subsequence of the folded
/// haystack. [haystack] is the original-case string (boundary checks and
/// the carried prev-char read the real casing).
ListIntPair? _matchSubsequence(String haystack, String h, String n) {
  var hi = 0;
  final indices = <int>[];
  var score = 0;
  var run = 0;
  var prevCh = '';
  for (var ni = 0; ni < n.length; ni++) {
    final want = n[ni];
    final found = _indexOfFrom(h, want, hi);
    if (found < 0) return null;
    if (found > hi) prevCh = h[found - 1];
    // Scoring: first char anchor, boundary hits, contiguous-run bonus.
    if (ni == 0) score += 20;
    if (_isBoundary(prevCh, haystack[found])) score += 12;
    if (indices.isNotEmpty && found == indices.last + 1) {
      run += 1;
      score += 4 + run * 2;
    } else {
      run = 0;
    }
    if (found == 0) score += 8; // prefix bonus
    indices.add(found);
    prevCh = haystack[found];
    hi = found + 1;
  }
  return (indices, score);
}

/// Greedy left-to-right subsequence match with a boundary-aware score.
/// Returns null when [needle] does not fuzzy-match [haystack].
FuzzyMatch? scoreFuzzy(String haystack, String needle, {int maxIndices = 256}) {
  if (needle.isEmpty) return FuzzyMatch(0, const [], haystack);
  final h = haystack.toLowerCase();
  final n = needle.toLowerCase();
  if (n.length > h.length) return null;
  final walk = _matchSubsequence(haystack, h, n);
  if (walk == null) return null;
  final (indices, rawScore) = walk;
  // Prefer tight matches: penalize trailing haystack.
  final score = rawScore - (haystack.length - needle.length).clamp(0, 16);
  if (indices.length > maxIndices) {
    return FuzzyMatch(
      score,
      indices.sublist(indices.length - maxIndices),
      haystack,
    );
  }
  return FuzzyMatch(score, indices, haystack);
}

/// Case-folded scan for [want] from [start]; -1 when absent. Extracted so
/// the scorer stays under the CRAP ratchet's complexity ceiling.
int _indexOfFrom(String h, String want, int start) {
  for (var i = start; i < h.length; i++) {
    if (h[i] == want) return i;
  }
  return -1;
}

/// Scores every candidate, drops non-matches, sorts best-first, and caps the
/// result at [limit] so huge path listings stay O(matches) after scoring.
List<FuzzyMatch> rankFuzzy(
  Iterable<String> candidates,
  String needle, {
  int limit = 64,
}) {
  if (needle.isEmpty) {
    return candidates
        .take(limit)
        .map((t) => FuzzyMatch(0, const [], t))
        .toList();
  }
  final matches = <FuzzyMatch>[];
  for (final text in candidates) {
    final m = scoreFuzzy(text, needle);
    if (m != null) matches.add(m);
  }
  matches.sort();
  return matches.length > limit ? matches.sublist(0, limit) : matches;
}
