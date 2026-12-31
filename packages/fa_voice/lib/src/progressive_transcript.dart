/// Fixed/active progressive STT partials.
///
/// A growing utterance is split into a frozen prefix ([fixedText], committed
/// sentences) and an active tail ([activeText]). The boundary only moves on a
/// sentence end that stayed stable for [stabilityWindow], so the UI never
/// rewrites text the user has already seen while the tail keeps tracking the
/// recognizer. The active window grows up to [maxWindow] (15 s) and then
/// slides forward on sentence — or, failing that, word — boundaries, never
/// mid-word.
library;

/// Splits a growing partial transcript into a frozen prefix and an active tail.
final class ProgressiveTranscript {
  /// Creates a transcript splitter.
  ProgressiveTranscript({
    this.stabilityWindow = const Duration(milliseconds: 400),
    this.maxWindow = const Duration(seconds: 15),
  });

  /// How long a sentence-ended tail must stay unchanged before it is frozen.
  final Duration stabilityWindow;

  /// Maximum span of the active tail before it slides forward.
  final Duration maxWindow;

  String _fixedText = '';
  String _activeText = '';
  Duration? _stableSince;
  Duration? _windowStart;

  /// Committed text: never shrinks and never changes once committed.
  String get fixedText => _fixedText;

  /// Active tail: may change arbitrarily (STT revisions, new words).
  String get activeText => _activeText;

  /// What the UI and the interim transcript show: [fixedText] + [activeText].
  ///
  /// The final prompt uses the STT final text only — the frozen prefix is a
  /// display device, so recognizer corrections survive in the final.
  String get text => '$_fixedText$_activeText';

  /// Whether any text has been seen.
  bool get isEmpty => _fixedText.isEmpty && _activeText.isEmpty;

  /// Drops all text and timers (a new utterance starts here).
  void reset() {
    _fixedText = '';
    _activeText = '';
    _stableSince = null;
    _windowStart = null;
  }

  /// Feeds a new full [partial] transcript observed at [timestamp].
  ///
  /// [partial] is the recognizer's whole utterance so far. Text that was
  /// already frozen is never rewritten: if the partial revises the frozen
  /// prefix, the prefix stays and only the tail after the common head is
  /// shown. Returns [text] (what the UI should display).
  String update(String partial, {required Duration timestamp}) {
    final next = _activeFrom(partial);
    if (next != _activeText) {
      _activeText = next;
      _stableSince = null;
      if (next.isEmpty) {
        _windowStart = null;
      } else {
        _windowStart ??= timestamp;
      }
    }
    if (_activeText.isEmpty) {
      _stableSince = null;
      return text;
    }
    if (_endsSentence(_activeText)) {
      _stableSince ??= timestamp;
    } else {
      _stableSince = null;
    }
    final stableSince = _stableSince;
    if (stableSince != null && timestamp - stableSince >= stabilityWindow) {
      _commitSentence(timestamp);
      _stableSince = null;
    }
    final windowStart = _windowStart;
    if (windowStart != null &&
        timestamp - windowStart >= maxWindow &&
        _activeText.isNotEmpty) {
      _slideWindow(timestamp);
    }
    return text;
  }

  /// The not-yet-frozen tail of [partial] relative to the frozen prefix.
  ///
  /// The separator between the frozen prefix and the tail is kept verbatim, so
  /// `fixedText + activeText` reads exactly like the recognizer's partial.
  String _activeFrom(String partial) {
    final fixed = _fixedText;
    if (fixed.isEmpty) return partial;
    if (partial.startsWith(fixed)) {
      return partial.substring(fixed.length);
    }
    // The recognizer revised already frozen text (model correction): the
    // frozen prefix stays, and only what follows the common head is shown.
    final common = _commonPrefixLength(partial, fixed);
    return partial.substring(common);
  }

  void _commitSentence(Duration timestamp) {
    final end = _lastSentenceEnd(_activeText);
    if (end <= 0) return;
    _fixedText += _activeText.substring(0, end);
    _activeText = _activeText.substring(end);
    _windowStart = _activeText.isEmpty ? null : timestamp;
  }

  /// Slides the 15 s window forward: whole sentences first, then words.
  void _slideWindow(Duration timestamp) {
    final end = _lastSentenceEnd(_activeText);
    if (end > 0) {
      _commitSentence(timestamp);
      return;
    }
    final space = _activeText.lastIndexOf(RegExp(r'\s'));
    if (space <= 0) {
      // A single word longer than the window stays whole — never mid-word.
      _windowStart = timestamp;
      return;
    }
    _fixedText += _activeText.substring(0, space + 1);
    _activeText = _activeText.substring(space + 1);
    _windowStart = _activeText.isEmpty ? null : timestamp;
  }
}

final RegExp _sentenceEnd = RegExp(r'''[.!?…。！？]["'»)\]]*''');
final RegExp _space = RegExp(r'\s');

bool _endsSentence(String text) {
  final trimmed = text.trimRight();
  if (trimmed.isEmpty) return false;
  return _lastSentenceEnd(trimmed) == trimmed.length;
}

/// Index right after the last sentence end in [text], including trailing
/// whitespace, or -1 when there is none.
int _lastSentenceEnd(String text) {
  var last = -1;
  for (final match in _sentenceEnd.allMatches(text)) {
    final end = match.end;
    // "1.5" is not a sentence end: punctuation must be followed by a boundary.
    if (end < text.length) {
      if (!_space.hasMatch(text[end])) continue;
    } else if (_decimalTail(text, match)) {
      // A trailing "версия 1." may still grow into "1.5" — keep it active.
      continue;
    }
    last = end;
  }
  if (last < 0) return -1;
  while (last < text.length && _space.hasMatch(text[last])) {
    last++;
  }
  return last;
}

/// Whether [match] is a "." directly after a digit at the end of [text].
bool _decimalTail(String text, RegExpMatch match) {
  if (match.start >= 1 && text[match.start] == '.') {
    final before = text.codeUnitAt(match.start - 1);
    if (before >= 0x30 && before <= 0x39) return true;
  }
  return false;
}

int _commonPrefixLength(String a, String b) {
  final limit = a.length < b.length ? a.length : b.length;
  var i = 0;
  while (i < limit && a.codeUnitAt(i) == b.codeUnitAt(i)) {
    i++;
  }
  return i;
}
