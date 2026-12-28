/// Pure-Dart serializable Markdown AST prepared inside the background runtime
/// (Phase 3, android_xcore principle).
///
/// Parsing and formatting happen off the Flutter UI thread — in the Dart
/// isolate on Android/iOS/Windows/macOS/Linux or the compiled Dart Web Worker
/// on Web. [IncrementalMarkdownParser] caches completed leading blocks during
/// token streaming so only the trailing active block is re-parsed on each
/// chunk.
///
/// Pure Dart: no Flutter imports.
library;

/// Inline span kind inside a prepared Markdown block.
enum PreparedMarkdownInlineKind {
  text,
  bold,
  italic,
  boldItalic,
  code,
  link,
  strikethrough,
}

PreparedMarkdownInlineKind _inlineKindFromName(Object? name) =>
    PreparedMarkdownInlineKind.values.firstWhere(
      (k) => k.name == name,
      orElse: () => PreparedMarkdownInlineKind.text,
    );

/// One inline span inside a prepared Markdown block.
final class PreparedMarkdownInline {
  const PreparedMarkdownInline({
    required this.kind,
    required this.text,
    this.href,
  });

  final PreparedMarkdownInlineKind kind;
  final String text;
  final String? href;

  Map<String, Object?> toMap() => {
    'k': kind.name,
    't': text,
    if (href != null) 'h': href,
  };

  factory PreparedMarkdownInline.fromMap(Map<String, Object?> map) =>
      PreparedMarkdownInline(
        kind: _inlineKindFromName(map['k']),
        text: map['t'] as String? ?? '',
        href: map['h'] as String?,
      );

  @override
  bool operator ==(Object other) =>
      other is PreparedMarkdownInline &&
      other.kind == kind &&
      other.text == text &&
      other.href == href;

  @override
  int get hashCode => Object.hash(kind, text, href);
}

/// Block kind inside a prepared Markdown document.
enum PreparedMarkdownBlockKind {
  paragraph,
  heading,
  codeBlock,
  bulletList,
  orderedList,
  blockquote,
  table,
  thematicBreak,
}

PreparedMarkdownBlockKind _blockKindFromName(Object? name) =>
    PreparedMarkdownBlockKind.values.firstWhere(
      (k) => k.name == name,
      orElse: () => PreparedMarkdownBlockKind.paragraph,
    );

/// One prepared Markdown block ready for direct UI rendering.
final class PreparedMarkdownBlock {
  const PreparedMarkdownBlock({
    required this.kind,
    this.inlines = const [],
    this.level,
    this.code,
    this.language,
    this.items = const [],
    this.headers = const [],
    this.rows = const [],
  });

  final PreparedMarkdownBlockKind kind;
  final List<PreparedMarkdownInline> inlines;
  final int? level;
  final String? code;
  final String? language;
  final List<List<PreparedMarkdownInline>> items;
  final List<List<PreparedMarkdownInline>> headers;
  final List<List<List<PreparedMarkdownInline>>> rows;

  Map<String, Object?> toMap() => {
    'k': kind.name,
    if (inlines.isNotEmpty) 'in': [for (final s in inlines) s.toMap()],
    if (level != null) 'lv': level,
    if (code != null) 'c': code,
    if (language != null && language!.isNotEmpty) 'lg': language,
    if (items.isNotEmpty)
      'it': [
        for (final item in items) [for (final s in item) s.toMap()],
      ],
    if (headers.isNotEmpty)
      'hd': [
        for (final cell in headers) [for (final s in cell) s.toMap()],
      ],
    if (rows.isNotEmpty)
      'rw': [
        for (final row in rows)
          [
            for (final cell in row) [for (final s in cell) s.toMap()],
          ],
      ],
  };

  factory PreparedMarkdownBlock.fromMap(
    Map<String, Object?> map,
  ) => PreparedMarkdownBlock(
    kind: _blockKindFromName(map['k']),
    inlines: _decodeInlines(map['in']),
    level: (map['lv'] as num?)?.toInt(),
    code: map['c'] as String?,
    language: map['lg'] as String?,
    items: [
      for (final item in (map['it'] as List?) ?? const []) _decodeInlines(item),
    ],
    headers: [
      for (final cell in (map['hd'] as List?) ?? const []) _decodeInlines(cell),
    ],
    rows: [
      for (final row in (map['rw'] as List?) ?? const [])
        [for (final cell in (row as List?) ?? const []) _decodeInlines(cell)],
    ],
  );

  static List<PreparedMarkdownInline> _decodeInlines(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final entry in raw)
        if (entry is Map)
          PreparedMarkdownInline.fromMap(entry.cast<String, Object?>()),
    ];
  }
}

/// Complete prepared Markdown document for one chat message.
final class PreparedMarkdownDocument {
  const PreparedMarkdownDocument({
    required this.blocks,
    this.hasImages = false,
  });

  final List<PreparedMarkdownBlock> blocks;

  /// True when the source contains Markdown image syntax (`![alt](url)`),
  /// letting widgets that support sandbox image previews fall back to the
  /// image-aware renderer.
  final bool hasImages;

  bool get isEmpty => blocks.isEmpty;

  Map<String, Object?> toMap() => {
    'b': [for (final block in blocks) block.toMap()],
    if (hasImages) 'img': true,
  };

  factory PreparedMarkdownDocument.fromMap(Map<String, Object?> map) =>
      PreparedMarkdownDocument(
        blocks: [
          for (final entry in (map['b'] as List?) ?? const [])
            if (entry is Map)
              PreparedMarkdownBlock.fromMap(entry.cast<String, Object?>()),
        ],
        hasImages: map['img'] == true,
      );
}

final _imagePattern = RegExp(r'!\[[^\]]*\]\([^)]+\)');
final _headingPattern = RegExp(r'^(#{1,6})\s+(.*)$');
final _fencePattern = RegExp(r'^(`{3,}|~{3,})\s*([a-zA-Z0-9_+.#-]*)\s*$');
final _bulletPattern = RegExp(r'^\s*[-*+]\s+(.*)$');
final _orderedPattern = RegExp(r'^\s*\d+[.)]\s+(.*)$');
final _rulePattern = RegExp(
  r'^\s*(?:(?:\*\s*){3,}|(?:-\s*){3,}|(?:_\s*){3,})$',
);
final _tableSepPattern = RegExp(
  r'^\s*\|?\s*:?-{3,}:?\s*(?:\|\s*:?-{3,}:?\s*)+\|?\s*$',
);

/// Parses [source] into a [PreparedMarkdownDocument].
PreparedMarkdownDocument parsePreparedMarkdown(String source) {
  if (source.trim().isEmpty) {
    return const PreparedMarkdownDocument(blocks: []);
  }
  final normalized = source.replaceAll('\r\n', '\n');
  final hasImages = _imagePattern.hasMatch(normalized);
  final blocks = _parseBlocks(normalized.split('\n'));
  return PreparedMarkdownDocument(blocks: blocks, hasImages: hasImages);
}

/// Incremental, block-level caching parser for streaming chat messages.
///
/// While tokens arrive at the tail of a message, completed leading blocks
/// (separated by blank lines outside open fenced code blocks) are reused
/// without re-parsing; only the trailing active segment is parsed.
final class IncrementalMarkdownParser {
  String _lastSource = '';
  int _cachedPrefixEnd = 0;
  List<PreparedMarkdownBlock> _cachedPrefixBlocks = const [];
  PreparedMarkdownDocument _lastDoc = const PreparedMarkdownDocument(
    blocks: [],
  );

  /// Diagnostic counter: how many times the incremental prefix cache was hit.
  int incrementalHits = 0;

  /// Diagnostic counter: how many full parses ran.
  int fullParses = 0;

  PreparedMarkdownDocument parse(String source) {
    if (source == _lastSource) return _lastDoc;
    if (source.trim().isEmpty) {
      _lastSource = source;
      _cachedPrefixEnd = 0;
      _cachedPrefixBlocks = const [];
      _lastDoc = const PreparedMarkdownDocument(blocks: []);
      return _lastDoc;
    }

    final normalized = source.replaceAll('\r\n', '\n');
    final hasImages = _imagePattern.hasMatch(normalized);

    if (_cachedPrefixEnd > 0 &&
        normalized.length >= _cachedPrefixEnd &&
        _lastSource.length >= _cachedPrefixEnd &&
        normalized.startsWith(_lastSource.substring(0, _cachedPrefixEnd))) {
      incrementalHits++;
      final tail = normalized.substring(_cachedPrefixEnd);
      final tailBlocks = _parseBlocks(tail.split('\n'));
      final combined = <PreparedMarkdownBlock>[
        ..._cachedPrefixBlocks,
        ...tailBlocks,
      ];
      _advanceCache(normalized, combined);
      _lastSource = normalized;
      _lastDoc = PreparedMarkdownDocument(
        blocks: combined,
        hasImages: hasImages,
      );
      return _lastDoc;
    }

    fullParses++;
    final blocks = _parseBlocks(normalized.split('\n'));
    _advanceCache(normalized, blocks);
    _lastSource = normalized;
    _lastDoc = PreparedMarkdownDocument(blocks: blocks, hasImages: hasImages);
    return _lastDoc;
  }

  void _advanceCache(String normalized, List<PreparedMarkdownBlock> blocks) {
    // Find the last safe double-newline boundary outside fenced code blocks.
    final safeBoundary = _findLastSafeBlockBoundary(normalized);
    if (safeBoundary > _cachedPrefixEnd && safeBoundary < normalized.length) {
      final prefix = normalized.substring(0, safeBoundary);
      _cachedPrefixBlocks = _parseBlocks(prefix.split('\n'));
      _cachedPrefixEnd = safeBoundary;
    } else if (safeBoundary <= 0) {
      _cachedPrefixBlocks = const [];
      _cachedPrefixEnd = 0;
    }
  }

  /// A blank line outside a fence that follows a non-blank line and is not
  /// the final line ends a completed block.
  static bool _isSafeBoundaryLine({
    required bool inFence,
    required bool isBlank,
    required bool prevBlank,
    required bool isLast,
  }) {
    if (inFence || !isBlank || prevBlank) return false;
    return !isLast;
  }

  static int _findLastSafeBlockBoundary(String text) {
    var inFence = false;
    var fenceChar = '';
    var fenceLen = 0;
    var offset = 0;
    var lastSafe = 0;
    var prevBlank = false;
    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final trimmed = line.trim();
      final fenceMatch = _fencePattern.firstMatch(trimmed);
      if (!inFence && fenceMatch != null) {
        inFence = true;
        final marker = fenceMatch.group(1)!;
        fenceChar = marker[0];
        fenceLen = marker.length;
      } else if (inFence && _isClosingFence(trimmed, fenceChar, fenceLen)) {
        inFence = false;
      }
      final isBlank = trimmed.isEmpty;
      if (_isSafeBoundaryLine(
        inFence: inFence,
        isBlank: isBlank,
        prevBlank: prevBlank,
        isLast: i == lines.length - 1,
      )) {
        lastSafe = offset + line.length + 1;
      }
      prevBlank = isBlank;
      offset += line.length + 1;
    }
    return lastSafe;
  }
}

/// True when [trimmed] closes a fence opened with [fenceLen] copies of
/// [fenceChar] (a closing fence is a run of only that character, at least
/// as long as the opener).
bool _isClosingFence(String trimmed, String fenceChar, int fenceLen) =>
    trimmed.isNotEmpty &&
    trimmed[0] == fenceChar &&
    trimmed.length >= fenceLen &&
    trimmed.split('').every((c) => c == fenceChar);

List<PreparedMarkdownBlock> _parseBlocks(List<String> lines) {
  final blocks = <PreparedMarkdownBlock>[];
  var i = 0;

  while (i < lines.length) {
    final line = lines[i];
    final trimmed = line.trim();

    if (trimmed.isEmpty) {
      i++;
      continue;
    }
    final next = _matchBlock(lines, i, line, trimmed, blocks);
    i = next ?? _parseParagraphBlock(lines, i, line, blocks);
  }

  return blocks;
}

/// Tries each block kind in priority order; null when the line starts a
/// paragraph.
int? _matchBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  var next = _tryFenceBlock(lines, i, line, trimmed, blocks);
  next ??= _tryHeadingBlock(lines, i, line, trimmed, blocks);
  next ??= _tryRuleBlock(lines, i, line, trimmed, blocks);
  next ??= _tryTableBlock(lines, i, line, trimmed, blocks);
  next ??= _tryQuoteBlock(lines, i, line, trimmed, blocks);
  next ??= _tryBulletBlock(lines, i, line, trimmed, blocks);
  next ??= _tryOrderedBlock(lines, i, line, trimmed, blocks);
  return next;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryFenceBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  final fence = _fencePattern.firstMatch(trimmed);
  if (fence != null) {
    final marker = fence.group(1)!;
    final lang = fence.group(2) ?? '';
    final fenceChar = marker[0];
    final fenceLen = marker.length;
    final codeLines = <String>[];
    i++;
    while (i < lines.length) {
      final closeTrim = lines[i].trim();
      if (_isClosingFence(closeTrim, fenceChar, fenceLen)) {
        i++;
        break;
      }
      codeLines.add(lines[i]);
      i++;
    }
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.codeBlock,
        code: codeLines.join('\n'),
        language: lang.isEmpty ? null : lang,
      ),
    );
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryHeadingBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  final heading = _headingPattern.firstMatch(trimmed);
  if (heading != null) {
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.heading,
        level: heading.group(1)!.length,
        inlines: parsePreparedInlines(heading.group(2)!.trim()),
      ),
    );
    i++;
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryRuleBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  if (_rulePattern.hasMatch(trimmed)) {
    blocks.add(
      const PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.thematicBreak,
      ),
    );
    i++;
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryTableBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  if (i + 1 < lines.length &&
      line.contains('|') &&
      _tableSepPattern.hasMatch(lines[i + 1])) {
    final headers = _splitTableRow(line).map(parsePreparedInlines).toList();
    i += 2;
    final rows = <List<List<PreparedMarkdownInline>>>[];
    while (i < lines.length &&
        lines[i].trim().isNotEmpty &&
        lines[i].contains('|')) {
      rows.add(_splitTableRow(lines[i]).map(parsePreparedInlines).toList());
      i++;
    }
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.table,
        headers: headers,
        rows: rows,
      ),
    );
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryQuoteBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  if (trimmed.startsWith('>')) {
    final quoteLines = <String>[];
    while (i < lines.length && lines[i].trim().startsWith('>')) {
      quoteLines.add(lines[i].trim().replaceFirst(RegExp(r'^>\s?'), ''));
      i++;
    }
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.blockquote,
        inlines: parsePreparedInlines(quoteLines.join('\n')),
      ),
    );
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryBulletBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  if (_bulletPattern.hasMatch(line)) {
    final items = <List<PreparedMarkdownInline>>[];
    while (i < lines.length) {
      final match = _bulletPattern.firstMatch(lines[i]);
      if (match == null) break;
      items.add(parsePreparedInlines(match.group(1)!.trim()));
      i++;
    }
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.bulletList,
        items: items,
      ),
    );
    return i;
  }
  return null;
}

/// Returns the index after the block starting at [i] when it matches, or
/// null when this block kind does not start here.
int? _tryOrderedBlock(
  List<String> lines,
  int i,
  String line,
  String trimmed,
  List<PreparedMarkdownBlock> blocks,
) {
  if (_orderedPattern.hasMatch(line)) {
    final items = <List<PreparedMarkdownInline>>[];
    while (i < lines.length) {
      final match = _orderedPattern.firstMatch(lines[i]);
      if (match == null) break;
      items.add(parsePreparedInlines(match.group(1)!.trim()));
      i++;
    }
    blocks.add(
      PreparedMarkdownBlock(
        kind: PreparedMarkdownBlockKind.orderedList,
        items: items,
      ),
    );
    return i;
  }
  return null;
}

/// True when line [i] begins a non-paragraph block (blank line, fence,
/// heading, thematic break, blockquote, list or table), ending a paragraph.
bool _startsNewBlock(List<String> lines, int i) {
  final next = lines[i];
  final nextTrim = next.trim();
  if (nextTrim.isEmpty) return true;
  if (_fencePattern.hasMatch(nextTrim)) return true;
  if (_headingPattern.hasMatch(nextTrim)) return true;
  if (_rulePattern.hasMatch(nextTrim)) return true;
  if (nextTrim.startsWith('>')) return true;
  if (_bulletPattern.hasMatch(next)) return true;
  if (_orderedPattern.hasMatch(next)) return true;
  return _startsTable(lines, i);
}

bool _startsTable(List<String> lines, int i) {
  if (i + 1 >= lines.length) return false;
  if (!lines[i].contains('|')) return false;
  return _tableSepPattern.hasMatch(lines[i + 1]);
}

/// Paragraph: coalesces consecutive non-block lines. Returns the next index.
int _parseParagraphBlock(
  List<String> lines,
  int i,
  String line,
  List<PreparedMarkdownBlock> blocks,
) {
  final paraLines = <String>[line];
  i++;
  while (i < lines.length) {
    final next = lines[i];
    if (_startsNewBlock(lines, i)) break;
    paraLines.add(next);
    i++;
  }
  blocks.add(
    PreparedMarkdownBlock(
      kind: PreparedMarkdownBlockKind.paragraph,
      inlines: parsePreparedInlines(paraLines.join('\n')),
    ),
  );
  return i;
}

List<String> _splitTableRow(String line) {
  var trimmed = line.trim();
  if (trimmed.startsWith('|')) trimmed = trimmed.substring(1);
  if (trimmed.endsWith('|')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  return trimmed.split('|').map((c) => c.trim()).toList();
}

final _inlineTokenPattern = RegExp(
  r'`([^`]+)`'
  r'|\[([^\]]+)\]\(([^)\s]+)\)'
  r'|\*\*\*([^*]+)\*\*\*'
  r'|\*\*([^*]+)\*\*'
  r'|__([^_]+)__'
  r'|~~([^~]+)~~'
  r'|\*([^*\n]+)\*'
  r'|(?<!\w)_([^_\n]+)_(?!\w)',
);

/// Parses inline Markdown spans (bold, italic, boldItalic, code, link,
/// strikethrough, plain text).
/// Classifies one inline token match (code, link, boldItalic, bold,
/// strikethrough, italic) by which capture group matched.
PreparedMarkdownInline _inlineFromMatch(RegExpMatch match) {
  final code = match.group(1);
  if (code != null) {
    return PreparedMarkdownInline(
      kind: PreparedMarkdownInlineKind.code,
      text: code,
    );
  }
  final link = _linkInline(match);
  if (link != null) return link;
  return _emphasisInline(match);
}

PreparedMarkdownInline? _linkInline(RegExpMatch match) {
  final label = match.group(2);
  final href = match.group(3);
  if (label == null || href == null) return null;
  return PreparedMarkdownInline(
    kind: PreparedMarkdownInlineKind.link,
    text: label,
    href: href,
  );
}

PreparedMarkdownInline _emphasisInline(RegExpMatch match) {
  final boldItalic = match.group(4);
  if (boldItalic != null) {
    return PreparedMarkdownInline(
      kind: PreparedMarkdownInlineKind.boldItalic,
      text: boldItalic,
    );
  }
  final bold = match.group(5) ?? match.group(6);
  if (bold != null) {
    return PreparedMarkdownInline(
      kind: PreparedMarkdownInlineKind.bold,
      text: bold,
    );
  }
  final strike = match.group(7);
  if (strike != null) {
    return PreparedMarkdownInline(
      kind: PreparedMarkdownInlineKind.strikethrough,
      text: strike,
    );
  }
  return PreparedMarkdownInline(
    kind: PreparedMarkdownInlineKind.italic,
    text: (match.group(8) ?? match.group(9))!,
  );
}

List<PreparedMarkdownInline> parsePreparedInlines(String text) {
  if (text.isEmpty) return const [];
  final spans = <PreparedMarkdownInline>[];
  var cursor = 0;

  for (final match in _inlineTokenPattern.allMatches(text)) {
    if (match.start > cursor) {
      spans.add(
        PreparedMarkdownInline(
          kind: PreparedMarkdownInlineKind.text,
          text: text.substring(cursor, match.start),
        ),
      );
    }
    spans.add(_inlineFromMatch(match));
    cursor = match.end;
  }

  if (cursor < text.length) {
    spans.add(
      PreparedMarkdownInline(
        kind: PreparedMarkdownInlineKind.text,
        text: text.substring(cursor),
      ),
    );
  }
  return spans;
}
