/// Splits streaming assistant text into speakable sentence chunks.
library;

/// Sentence-oriented chunker for streaming TTS.
final class SentenceChunker {
  /// Creates a chunker with a maximum [maxChunkChars] safety bound.
  ///
  /// Long sentences are also split at natural clause punctuation
  /// (`,` `;` `:` `—`) once they reach [softChunkChars], so a long first
  /// sentence does not hold TTS until its full 220-character hard bound.
  SentenceChunker({this.maxChunkChars = 220, this.softChunkChars = 95})
    : assert(maxChunkChars > 0),
      assert(softChunkChars > 0);

  /// Maximum characters in one emitted chunk before a hard split.
  final int maxChunkChars;

  /// Minimum sentence length at which a clause boundary may emit a chunk.
  final int softChunkChars;

  String _buffer = '';

  /// Pending text not yet emitted.
  String get pending => _buffer;

  /// Adds a streamed [delta] and returns complete sentences ready for TTS.
  List<String> add(String delta) {
    if (delta.isEmpty) return const [];
    _buffer += delta;
    final out = <String>[];
    while (true) {
      final end = _sentenceEnd(_buffer);
      if (end < 0) {
        final clause = _clauseEnd(_buffer, _buffer.length);
        if (clause >= 0) {
          out.add(_emit(_buffer.substring(0, clause)));
          _buffer = _buffer.substring(clause);
          continue;
        }
        if (_buffer.length > maxChunkChars) {
          final hard = _buffer.lastIndexOf(RegExp(r'\s'), maxChunkChars);
          final cut = hard > 0 ? hard : maxChunkChars;
          out.add(_emit(_buffer.substring(0, cut)));
          _buffer = _buffer.substring(cut);
          continue;
        }
        break;
      }
      if (end + 1 > softChunkChars) {
        // A complete-but-long sentence arrives in one delta: emit its first
        // clause now instead of synthesizing all `soft`+ characters at once.
        final clause = _clauseEnd(_buffer, end + 1);
        if (clause >= 0) {
          out.add(_emit(_buffer.substring(0, clause)));
          _buffer = _buffer.substring(clause);
          continue;
        }
      }
      final chunk = _emit(_buffer.substring(0, end + 1));
      _buffer = _buffer.substring(end + 1);
      if (chunk.isNotEmpty) out.add(chunk);
    }
    return out;
  }

  /// Drops buffered text (barge-in / cancel).
  void clear() {
    _buffer = '';
  }

  /// Flushes any remaining buffered text (including a final fragment).
  String? flush() {
    final rest = _emit(_buffer);
    _buffer = '';
    return rest.isEmpty ? null : rest;
  }

  /// Strips stray citation/memory markers (e.g. `m78 `) the model sometimes
  /// prepends to streamed text; they must never be spoken aloud.
  static final _leadingMarker = RegExp(
    r'^\s*(?:[\[【<]\s*[mM]\d+\s*[\]】>]|m\d{2})\s+',
  );

  String _emit(String raw) => raw.replaceFirst(_leadingMarker, '').trim();

  static final _sentenceChars = RegExp(r'[.\n?!。？！]');
  static final _clauseChars = RegExp(r'[,;:—–](?=\s)');

  /// First clause boundary at or after [softChunkChars], including the
  /// punctuation but not the following whitespace. -1 when none.
  int _clauseEnd(String text, int limit) {
    if (text.length < softChunkChars) return -1;
    final scan = text.length < limit ? text : text.substring(0, limit);
    for (final match in _clauseChars.allMatches(scan)) {
      final end = match.start + 1;
      if (end >= softChunkChars) return end;
    }
    return -1;
  }

  int _sentenceEnd(String text) {
    for (final match in _sentenceChars.allMatches(text)) {
      final i = match.start;
      if (text.codeUnitAt(i) == 0x2E && _isProtectedPeriod(text, i)) {
        continue;
      }
      return i;
    }
    return -1;
  }

  /// A period is not a sentence end in `3.14` or an initial like `J. Smith`.
  bool _isProtectedPeriod(String text, int i) {
    if (i == 0 || i + 1 >= text.length) return false;
    final prev = text.codeUnitAt(i - 1);
    final next = text.codeUnitAt(i + 1);
    if (_isDigit(prev) && _isDigit(next)) return true;
    if (_isLetter(prev) && _isLetter(next)) return true;
    if (!_isLetter(prev) || !_isWhitespace(next)) return false;
    return i - 1 == 0 || _isWhitespace(text.codeUnitAt(i - 2));
  }

  bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
  bool _isLetter(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      (c >= 0x410 && c <= 0x44F) ||
      (c >= 0x401 && c <= 0x451);

  bool _isWhitespace(int c) => c == 0x20 || c == 0x09 || c == 0x0A;
}
