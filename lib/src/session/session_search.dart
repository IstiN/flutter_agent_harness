/// Session-wide archive search (issue #1380, capability A2; the
/// sidecar-index fast path is issue #2508).
///
/// `session_search` answers archive-scale questions — "what did we decide
/// about the WASM size three weeks ago?" — over the WHOLE session file,
/// including regions the current context hides or has checkpointed. It is
/// a scan of the session JSONL: results are pointers, never content — id,
/// kind, timestamp and a clipped preview; the agent then `compact_expand`s
/// what matters (budget discipline unchanged). `mode: map` is the meta
/// layer the agent otherwise improvises with ad-hoc python: record-kind
/// counts, hidden/compacted totals and the checkpoint tree with nesting
/// depth — structure only, never content.
///
/// Cost (E4), two paths behind one accumulator so hit semantics cannot
/// drift: when every segment of the chain has a valid sidecar index
/// (`<segment>.idx`, see `session_search_index.dart`) the scan walks the
/// index — record metadata, tree facts and text prefixes — and touches
/// segment bytes only to verify a text match that the bounded prefix
/// cannot settle (~1000× less IO on a multi-GiB ledger). The index
/// itself is a cache built/tail-extended by one decode pass (issue
/// #2508); without a complete index (or on file systems without ranged
/// reads) the scan streams file CONTENT in fixed blocks — content memory
/// stays flat regardless of file size — exactly the pre-#2508 behavior.
/// The accumulator retains only IDs and structure: the id→parent map the
/// branch resolution walks (one entry per record — this is the scan's
/// one honest linear cost: record IDS, never record content) plus the
/// checkpoint span table in map mode (bounded by the referenced ids).
/// Both tree facts and spans resolve on a cheap structure-only census
/// pass, so branch scope caps TRUE branch hits (never abandoned-fork
/// hits) and map mode's span table stays bounded. E5 bounds the work: a
/// query is length-capped, nested-quantifier regexes are REJECTED at
/// parse time (the classic catastrophic-backtracking shape), per-record
/// regex input is capped, and a wall-clock budget stops the scan between
/// records with an honest `truncated` report instead of a hang. Preview
/// text passes to the model as an ordinary tool result, so the redaction
/// pipeline masks it exactly like every other tool output.
library;

import 'dart:convert' as json_conv;
import 'dart:typed_data';

import '../compaction/structured/projection.dart' show recordPreviewSource;
import '../env/execution_env.dart';
import '../session/record_quarantine.dart' show parseRecordTimestamp;
import 'session_record.dart';
import 'session_search_index.dart';
import 'session_storage.dart' show listSessionSegmentPaths;

typedef FirstIdLastIdCoversCount = ({
  String firstId,
  String lastId,
  int coversCount,
});
typedef EntriesMaxDepth = ({List<CheckpointMapEntry> entries, int maxDepth});
typedef CarryCarryStart = ({List<int> carry, int carryStart});
typedef RecordTimestampIso = ({SessionRecord record, String timestampIso});
typedef TextPrefixMatch = (String, bool);
typedef IntStringStringIntStringQuint = (int, String?, String?, int, String?);
typedef OrdinalWantedBranchIds = ({
  Set<String> ordinalWanted,
  Set<String> branchIds,
});

/// Which part of the session tree a search covers.
enum SessionSearchScope {
  /// The active branch only (default): from the active leaf to the root.
  branch,

  /// The whole tree, forks included — an abandoned branch still happened.
  tree;

  /// Tolerant parse: null/unknown falls back to [branch].
  static SessionSearchScope fromName(Object? name) =>
      name == 'tree' ? tree : branch;
}

/// What a call asks the archive for.
enum SessionSearchMode {
  /// Keyword/regex search; returns hits with previews.
  search,

  /// Archive structure: counts, hidden totals, checkpoint tree.
  map;

  /// Tolerant parse: null/unknown falls back to [search].
  static SessionSearchMode fromName(Object? name) =>
      name == 'map' ? map : search;
}

/// Block size of the streamed file scan (the custom-record scanner's
/// measured value — see `JsonlSessionRepo.debugCustomRecordScanBlockBytes`).
const int sessionSearchScanBlockBytes = 8 << 20;

/// Hits returned per search call before the agent is told to narrow with
/// `kinds`/`before`/`after` or continue with the token. Capped hard: a
/// 1 GB session (E4) must not flood the context with pointers either.
const int defaultSessionSearchMaxHits = 40;

/// The hard ceiling for an explicit `maxHits` argument.
const int maxSessionSearchMaxHits = 200;

/// Characters one preview may carry (AC4: never full content).
const int sessionSearchPreviewChars = 160;

/// Maximum query length (E5): a 10 KB "query" is a paste, not a search.
const int maxSessionSearchQueryChars = 512;

/// Characters of one record's text a REGEX may run over (E5 DoS bound: a
/// catastrophic backtracking pattern must not own the loop forever; the
/// wall-clock budget below is the second guard).
///
/// Honest scoping: a length cap is NOT a time bound on a backtracking
/// engine. The hard guarantee is layered — nested-quantifier patterns
/// (the classic catastrophic shape) are rejected at query parse time,
/// and this cap bounds any single match attempt. The wall-clock budget
/// is checked BETWEEN records, so one unscreened pathological match
/// (ambiguous-alternation shapes like `(a|aa)+` are deliberately not
/// screened) on a capped record can still exceed the budget; that
/// residual is scoped, documented, and preferable to reimplementing a
/// regex engine.
const int sessionSearchRegexTextCapChars = 128 * 1024;

/// Default wall-clock budget of one file scan. Checked BETWEEN records —
/// see [sessionSearchRegexTextCapChars] for the honest per-match scoping.
const Duration sessionSearchTimeBudget = Duration(seconds: 10);

/// A validated, defaulted `session_search` argument set. Build with
/// [SessionSearchQuery.fromArgs] — it throws [FormatException] with a
/// model-readable message for every invalid input (E5: structured error,
/// never a hang and never a bare stack trace).
final class SessionSearchQuery {
  const SessionSearchQuery({
    required this.mode,
    required this.scope,
    this.query = '',
    this.kinds = const {},
    this.before,
    this.after,
    this.regex = false,
    this.maxHits = defaultSessionSearchMaxHits,
    this.continuation = 0,
  });

  /// Parses the tool arguments; throws [FormatException] with a one-line
  /// model-readable reason when a value is invalid.
  factory SessionSearchQuery.fromArgs(Map<Object?, Object?> args) {
    final mode = SessionSearchMode.fromName(args['mode']);
    final scope = SessionSearchScope.fromName(args['scope']);
    final rawQuery = args['query'];
    final query = rawQuery is String ? rawQuery.trim() : '';
    if (mode == SessionSearchMode.search && query.isEmpty) {
      throw const FormatException(
        'query is required (or pass mode: "map" for the archive structure)',
      );
    }
    if (query.length > maxSessionSearchQueryChars) {
      throw FormatException(
        'query is too long (${query.length} chars — max '
        '$maxSessionSearchQueryChars); search for a narrower phrase',
      );
    }
    final regex = args['regex'] == true;
    if (regex && query.isNotEmpty) {
      try {
        RegExp(query);
      } on FormatException catch (error) {
        throw FormatException('invalid regex: ${error.message}');
      }
      if (_hasNestedQuantifier(query)) {
        throw const FormatException(
          'regex has a nested quantifier (a "(a+)+"-shape) — catastrophic '
          'backtracking risk; rephrase the pattern without a quantifier '
          'directly on a quantified group',
        );
      }
    }
    var kinds = const <String>{};
    final rawKinds = args['kinds'];
    if (rawKinds is List) {
      kinds = {
        for (final kind in rawKinds)
          if (kind is String && kind.trim().isNotEmpty) kind.trim(),
      };
    }
    DateTime? parseStamp(String label, Object? value) {
      if (value == null) return null;
      final text = value is String ? value.trim() : '$value';
      if (text.isEmpty) return null;
      final parsed = DateTime.tryParse(text);
      if (parsed == null) {
        throw FormatException(
          '$label must be an ISO-8601 timestamp, got: $text',
        );
      }
      return parsed;
    }

    final maxHitsRaw = args['maxHits'];
    var maxHits = defaultSessionSearchMaxHits;
    if (maxHitsRaw is int && maxHitsRaw > 0) {
      maxHits = maxHitsRaw.clamp(1, maxSessionSearchMaxHits);
    }
    final continuationRaw = args['continuation'];
    final continuation = continuationRaw is int && continuationRaw > 0
        ? continuationRaw
        : 0;
    return SessionSearchQuery(
      mode: mode,
      scope: scope,
      query: query,
      kinds: kinds,
      before: parseStamp('before', args['before']),
      after: parseStamp('after', args['after']),
      regex: regex,
      maxHits: maxHits,
      continuation: continuation,
    );
  }

  /// The search phrase (search mode).
  final String query;

  final SessionSearchMode mode;

  final SessionSearchScope scope;

  /// Record types to keep (`message`, `compaction`, `compact_checkpoint`,
  /// `hidden_range`, `custom`, … — the session file's `type` values).
  /// Empty keeps every kind.
  final Set<String> kinds;

  /// Keep records strictly older / newer than these instants.
  final DateTime? before;
  final DateTime? after;

  /// Match [query] as a case-insensitive regular expression instead of a
  /// literal keyword.
  final bool regex;

  final int maxHits;

  /// Records already examined by earlier calls (the continuation token) —
  /// the scan skips them, so a giant session pages deterministically.
  final int continuation;

  /// The compiled matcher, or null in map mode.
  RegExp? get pattern {
    if (mode == SessionSearchMode.map || query.isEmpty) return null;
    return regex
        ? RegExp(query, caseSensitive: false)
        : RegExp(RegExp.escape(query), caseSensitive: false);
  }
}

/// Whether [pattern] applies a quantifier to a group whose body contains
/// a quantified atom — `(a+)+`, `(a?)*`, `(?:\w+){2,}` — the classic
/// catastrophic-backtracking shape (E5). Escapes and character classes
/// are respected; non-capturing/lookaround group syntax is not mistaken
/// for a quantifier. Ambiguous-alternation shapes such as `(a|aa)+` are
/// deliberately NOT screened (see the honesty note on
/// [sessionSearchRegexTextCapChars]).
bool _hasNestedQuantifier(String pattern) =>
    _NestedQuantifierScanner(pattern).scan();

/// One-pass scanner behind [_hasNestedQuantifier], split so every helper
/// stays far below the repo's CRAP ratchet (crap4dart, thresholds only
/// down): the loop dispatches, the per-shape helpers each decide one
/// regex construct. State is the exact field set the original local
/// variables held — behavior-identical by construction.
final class _NestedQuantifierScanner {
  _NestedQuantifierScanner(this._pattern);

  final String _pattern;

  /// Per open group: the body contains a quantified atom.
  final _groupHasQuantified = <bool>[];
  var _inClass = false;
  var _escaped = false;
  var _lastAtomQuantified = false;
  var _lastAtomWasGroup = false;
  var _lastGroupHasQuantified = false;

  bool scan() {
    for (_i = 0; _i < _pattern.length; _i++) {
      if (_step()) return true;
    }
    return false;
  }

  var _i = 0;

  /// Consumes one character; true when it finds a nested quantifier.
  bool _step() {
    final ch = _pattern[_i];
    if (_consumeEscapeOrClassChar(ch)) return false;
    switch (ch) {
      case r'\':
        _escaped = true;
      case '[':
        _inClass = true;
      case '(':
        _openGroup();
      case ')':
        _closeGroup();
      case '+' || '*':
        return _applyQuantifier();
      case '?':
        return _applyOptional();
      case '{':
        return _applyBounded();
      default:
        _resetAtom();
    }
    return false;
  }

  /// Handles the escaped-character and character-class contexts; true
  /// when the character was consumed inside one of them.
  bool _consumeEscapeOrClassChar(String ch) {
    if (_escaped) {
      _escaped = false;
      _resetAtom();
      return true;
    }
    if (!_inClass) return false;
    if (ch == r'\') {
      _escaped = true;
    } else if (ch == ']') {
      _inClass = false;
      _resetAtom();
    }
    return true;
  }

  void _openGroup() {
    _groupHasQuantified.add(false);
    // `(?:`, `(?=`, `(?!` — group syntax, never a quantifier on the
    // empty atom before the body.
    if (_i + 1 < _pattern.length && _pattern[_i + 1] == '?') _i++;
    _resetAtom();
  }

  void _closeGroup() {
    if (_groupHasQuantified.isNotEmpty) {
      _lastGroupHasQuantified = _groupHasQuantified.removeLast();
      _lastAtomWasGroup = true;
      _lastAtomQuantified = false;
    }
  }

  /// A quantifier on the last atom: catastrophic iff the atom was a
  /// group whose body quantifies.
  bool _applyQuantifier() {
    if (_lastAtomWasGroup && _lastGroupHasQuantified) return true;
    _lastAtomQuantified = true;
    _markEnclosingGroupQuantified();
    return false;
  }

  bool _applyOptional() {
    if (_lastAtomQuantified) {
      // Lazy/possessive modifier riding the previous quantifier.
      _lastAtomQuantified = false;
      return false;
    }
    // `?` never nests catastrophically (the group applies once).
    _lastAtomQuantified = true;
    _markEnclosingGroupQuantified();
    return false;
  }

  bool _applyBounded() {
    if (!_boundedQuantifierAt(_pattern, _i)) {
      _resetAtom();
      return false;
    }
    return _applyQuantifier();
  }

  void _markEnclosingGroupQuantified() {
    if (_groupHasQuantified.isNotEmpty) _groupHasQuantified.last = true;
  }

  void _resetAtom() {
    _lastAtomQuantified = false;
    _lastAtomWasGroup = false;
  }
}

/// Whether [pattern] has a `{n}`, `{n,}` or `{n,m}` quantifier at [at]
/// (a lone `{` is a literal in Dart regexes).
bool _boundedQuantifierAt(String pattern, int at) {
  var i = at + 1;
  if (i >= pattern.length || !_isDigit(pattern.codeUnitAt(i))) return false;
  while (i < pattern.length && _isDigit(pattern.codeUnitAt(i))) {
    i++;
  }
  if (i < pattern.length && pattern[i] == ',') {
    i++;
    while (i < pattern.length && _isDigit(pattern.codeUnitAt(i))) {
      i++;
    }
  }
  return i < pattern.length && pattern[i] == '}';
}

bool _isDigit(int codeUnit) => codeUnit >= 0x30 && codeUnit <= 0x39;

/// One search hit — a POINTER into the archive, never its content.
final class SessionSearchHit {
  const SessionSearchHit({
    required this.id,
    required this.kind,
    required this.timestamp,
    required this.preview,
  });

  final String id;

  /// The record's `type` (`message`, `compact_checkpoint`, …).
  final String kind;

  final DateTime timestamp;

  /// The clipped, single-line first look at the content.
  final String preview;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'timestamp': timestamp.toIso8601String(),
    'preview': preview,
  };
}

/// One checkpoint in the archive map: span pointers and nesting depth.
final class CheckpointMapEntry {
  const CheckpointMapEntry({
    required this.id,
    required this.firstRecordId,
    required this.lastRecordId,
    required this.coversCount,
    required this.depth,
  });

  final String id;
  final String firstRecordId;
  final String lastRecordId;

  /// How many record ids the checkpoint's `coversRecordIds` carries.
  final int coversCount;

  /// Nesting depth: 1 for a top-level checkpoint, +1 per containing
  /// checkpoint span.
  final int depth;
}

/// The archive structure `mode: map` reports — counts and spans only,
/// never content (safe by construction).
final class SessionArchiveMap {
  const SessionArchiveMap({
    required this.recordCount,
    required this.kindCounts,
    required this.hiddenRangeCount,
    required this.hiddenRecordIdCount,
    required this.checkpoints,
    required this.maxCheckpointDepth,
    required this.branchRecordCount,
    required this.leafId,
  });

  final int recordCount;
  final Map<String, int> kindCounts;

  /// Hidden/compacted totals: how many `hidden_range` fold records exist
  /// and how many record ids they cover in sum (a record under several
  /// ranges counts per range — this is a raw census, not the projection).
  final int hiddenRangeCount;
  final int hiddenRecordIdCount;

  final List<CheckpointMapEntry> checkpoints;
  final int maxCheckpointDepth;

  /// Records on the active branch (tree-wide [recordCount] minus forks).
  final int branchRecordCount;

  /// The active leaf's record id, when the scan saw one.
  final String? leafId;
}

/// The outcome of one archive search call.
final class SessionSearchOutcome {
  const SessionSearchOutcome({
    required this.hits,
    required this.recordsExamined,
    required this.recordsTotal,
    required this.truncated,
    this.nextContinuation,
    this.map,
    this.truncationReason = '',
    this.unavailableReason = '',
    this.sizeNote = '',
  });

  final List<SessionSearchHit> hits;

  /// Records this call actually looked at (after the continuation skip).
  final int recordsExamined;

  /// Records the whole file chain holds.
  final int recordsTotal;

  /// True when the call stopped early — hit cap, time budget, or a scan
  /// error — and more archive remains.
  final bool truncated;

  /// The continuation token for the next call (records already examined),
  /// set whenever [truncated] is true and the stop was clean (result cap
  /// or time budget — both resume deterministically; a scan ERROR may
  /// have stopped mid-segment, so no token is offered there).
  final int? nextContinuation;

  /// Set in map mode.
  final SessionArchiveMap? map;

  /// Why the scan stopped early (`result cap`, `time budget`, …) — empty
  /// when it ran to the end.
  final String truncationReason;

  /// Set when the archive could not be searched AT ALL (e.g. no session
  /// file backs the host) — the formatter prints it verbatim instead of
  /// rendering a completed-but-empty scan, which would dishonestly claim
  /// the archive was searched and holds nothing.
  final String unavailableReason;

  /// Issue #1882 AC3: one-line heavy-file guard (exact size + the
  /// hygiene escapes) set by the host when the session file is over the
  /// 500 MB warn bound — the scan itself stays streamed/budgeted, the
  /// note makes the cost visible. Empty when the file is small.
  final String sizeNote;
}

/// The clipped single-line preview a hit carries (AC4: never full
/// content; newlines flatten so one hit is one line).
String sessionSearchPreview(String text) {
  final flat = text.replaceAll('\n', ' ').trim();
  if (flat.length <= sessionSearchPreviewChars) return flat;
  return '${flat.substring(0, sessionSearchPreviewChars - 1)}…';
}

/// The searchable text of [record] — the same flat content the context
/// projection previews draw from, plus `custom` payloads serialized (the
/// obligations ledger is a `custom` record; its entries must be
/// searchable). Image blocks collapse to kind-named placeholders, so a
/// preview never carries base64.
String sessionSearchText(SessionRecord record) {
  final base = recordPreviewSource(record);
  if (base.isNotEmpty || record is! CustomRecord) return base;
  try {
    return json_conv.jsonEncode(record.data);
  } on Object {
    return '';
  }
}

/// Whether [item] passes the query's kind/time filters.
bool _passesFilters(_SearchItem item, SessionSearchQuery query) {
  if (query.kinds.isNotEmpty && !query.kinds.contains(item.kind)) {
    return false;
  }
  if (query.before != null && !item.timestamp.isBefore(query.before!)) {
    return false;
  }
  if (query.after != null && !item.timestamp.isAfter(query.after!)) {
    return false;
  }
  return true;
}

/// Whether the record's text matches the query (literal keyword or
/// case-insensitive regex — the compiled [pattern]).
bool _matches(_SearchItem item, RegExp pattern) {
  final text = item.text;
  if (text.isEmpty) return false;
  final capped = text.length > sessionSearchRegexTextCapChars
      ? text.substring(0, sessionSearchRegexTextCapChars)
      : text;
  return pattern.hasMatch(capped);
}

/// The per-record view one scan feeds [_ScanAccumulator]: the live
/// record wrapped for the pure/line paths, or the sidecar-index view
/// for the indexed walk (issue #2508). The surface is exactly what
/// matching, filters, the tree bookkeeping and the map fold read —
/// payload bytes stay behind it (the index view exposes only the stored
/// text prefix; the indexed walker resolves the full text first whenever
/// the prefix cannot settle a match or a preview).
abstract interface class _SearchItem {
  String get id;

  String? get parentId;

  DateTime get timestamp;

  /// The record's `type`.
  String get kind;

  /// The full searchable text ([sessionSearchText] shape).
  String get text;

  /// `hidden_range`: covered record-id count; 0 otherwise.
  int get hiddenIdCount;

  /// `compact_checkpoint`: span plus coverage; null otherwise.
  FirstIdLastIdCoversCount? get checkpointSpan;

  /// `leaf`: the non-empty id the leaf pointer moves to; null otherwise.
  String? get leafTarget;
}

/// Live-record view — what the pure core and the raw line scan feed.
final class _RecordItem implements _SearchItem {
  _RecordItem(this.record);

  final SessionRecord record;

  @override
  String get id => record.id;

  @override
  String? get parentId => record.parentId;

  @override
  DateTime get timestamp => record.timestamp;

  @override
  String get kind => record.type;

  @override
  String get text => sessionSearchText(record);

  @override
  int get hiddenIdCount => switch (record) {
    HiddenRangeRecord(:final recordIds) => recordIds.length,
    _ => 0,
  };

  @override
  FirstIdLastIdCoversCount? get checkpointSpan => switch (record) {
    CompactCheckpointRecord(
      :final firstRecordId,
      :final lastRecordId,
      :final coversRecordIds,
    ) =>
      (
        firstId: firstRecordId,
        lastId: lastRecordId,
        coversCount: coversRecordIds.length,
      ),
    _ => null,
  };

  @override
  String? get leafTarget => switch (record) {
    LeafRecord(:final targetId?) when targetId.isNotEmpty => targetId,
    _ => null,
  };
}

/// Sidecar-index view ([SessionSearchIndexEntry]) — what the indexed
/// walk feeds. [timestamp] re-parses the verbatim stored string through
/// the same strict-first decode the record path uses, so degraded
/// placeholders and hit timestamps are reproduced bit-for-bit.
final class _IndexItem implements _SearchItem {
  _IndexItem(this.entry);

  final SessionSearchIndexEntry entry;

  @override
  String get id => entry.id;

  @override
  String? get parentId => entry.parentId;

  @override
  late final DateTime timestamp = parseRecordTimestamp(
    entry.timestampIso,
  ).value;

  @override
  String get kind => entry.kind;

  @override
  String get text => entry.textPrefix;

  @override
  int get hiddenIdCount => entry.hiddenIdCount;

  @override
  FirstIdLastIdCoversCount? get checkpointSpan =>
      entry.checkpointFirstId == null || entry.checkpointLastId == null
      ? null
      : (
          firstId: entry.checkpointFirstId!,
          lastId: entry.checkpointLastId!,
          coversCount: entry.checkpointCoversCount,
        );

  @override
  String? get leafTarget => entry.leafTarget;
}

/// The accumulator one scan feeds: filters, collects, and tracks the
/// continuation state. One instance per search call — NOT reusable.
///
/// Retention (the E4 honesty note): `_parentOf` keeps one id→parentId
/// pair per record seen — record IDS only, never record content — and
/// grows with the archive's record count, not its bytes. Map mode keeps
/// ordinals ONLY for the ids checkpoints reference (seeded by a cheap
/// census pass), so the span table stays bounded by checkpoint coverage.
final class _ScanAccumulator implements _LineSink {
  _ScanAccumulator(
    this.query, {
    DateTime? deadline,
    this.censusOnly = false,
    Set<String> ordinalWanted = const {},
    Set<String> branchIds = const {},
    // A private NAMED initializing formal is not part of the parameter
    // list, so the lint is suppressed at the parameter list instead.
    // ignore: prefer_initializing_formals
  }) : _deadline = deadline,
       _pattern = query.pattern,
       _ordinalWanted = Set<String>.of(ordinalWanted),
       _branchIds = Set<String>.of(branchIds);

  final SessionSearchQuery query;
  final DateTime? _deadline;
  final RegExp? _pattern;

  /// Census mode: a cheap first pass that collects ONLY structure — the
  /// parent/leaf tree (always), plus the checkpoint records and the ids
  /// they reference (map mode). Its product seeds the real pass: the
  /// FINAL active branch set (branch scope — so the result cap counts
  /// branch hits with full knowledge, not leaf-so-far guesses) and the
  /// wanted-ordinal table (map mode). Never feeds hits.
  final bool censusOnly;

  final _hits = <SessionSearchHit>[];
  final _parentOf = <String, String?>{};
  final _kindCounts = <String, int>{};
  final _checkpointItems = <_SearchItem>[];
  var _hiddenRangeCount = 0;
  var _hiddenRecordIdCount = 0;

  /// Map mode only: the ids whose file-order ordinals the checkpoint
  /// depth fold needs. The census pass FILLS this set; the real pass is
  /// seeded with it and records ordinals for these ids only.
  final Set<String> _ordinalWanted;
  final _ordinalOf = <String, int>{};

  /// Branch scope only: the FINAL active branch (tip-to-root chain of
  /// the archive's true active leaf), computed by the census pass and
  /// seeded here — a hit off this set never reaches the cap. Empty when
  /// no census ran (tree scope, or a census stopped by the deadline).
  final Set<String> _branchIds;
  var recordsExamined = 0;
  var recordsTotal = 0;
  var _skipped = 0;
  var _stopped = false;
  var _stopReason = '';
  String _activeLeaf = '';

  /// True once the scan should stop feeding records.
  @override
  bool get stopped => _stopped;

  void _stop(String reason) {
    _stopped = true;
    _stopReason = reason;
  }

  @override
  void checkDeadline() {
    if (_stopped) return;
    final deadline = _deadline;
    if (deadline != null && DateTime.now().isAfter(deadline)) {
      _stop('time budget');
    }
  }

  /// Feeds one decoded record, in file order.
  void seeItem(_SearchItem item) {
    if (_stopped) return;
    recordsTotal++;
    if (censusOnly) {
      _seeCensusItem(item);
      return;
    }
    if (_skipForContinuation(item)) return;
    _examineItem(item);
    if (query.mode != SessionSearchMode.map) _tryHit(item);
  }

  /// The census pass: structure only — tree facts plus the checkpoint /
  /// ordinal seeding the real pass's map fold and branch cap rely on.
  void _seeCensusItem(_SearchItem item) {
    _trackTree(item);
    final span = item.checkpointSpan;
    if (span != null) {
      _checkpointItems.add(item);
      _ordinalWanted
        ..add(span.firstId)
        ..add(span.lastId);
    }
  }

  /// Continuation replay: records before the token are re-counted but
  /// never re-examined. True when [item] was skipped.
  bool _skipForContinuation(_SearchItem item) {
    if (_skipped < query.continuation) {
      _skipped++;
      // Continued scans still need tree facts (leaf/parents) to stay
      // correct — bookkeeping runs even for skipped records.
      _trackTree(item);
      return true;
    }
    return false;
  }

  /// Post-skip bookkeeping: census counters and per-kind tallies for
  /// every record the scan actually examines.
  void _examineItem(_SearchItem item) {
    recordsExamined++;
    _trackTree(item);
    _kindCounts.update(item.kind, (n) => n + 1, ifAbsent: () => 1);
    final span = item.checkpointSpan;
    if (span != null) {
      _checkpointItems.add(item);
    }
    if (item.kind == 'hidden_range') {
      _hiddenRangeCount++;
      _hiddenRecordIdCount += item.hiddenIdCount;
    }
  }

  /// Match + cap + append, search mode only.
  void _tryHit(_SearchItem item) {
    final pattern = _pattern;
    if (pattern == null) return;
    if (!_passesFilters(item, query)) return;
    if (!_matches(item, pattern)) return;
    if (_isOffBranch(item)) return;
    if (_hits.length >= query.maxHits) {
      // Cap reached BEFORE this record — stop here; the continuation
      // token re-enters AT this record (recordsTotal counts it), so a
      // capped scan never silently drops the boundary hit.
      _stop('result cap');
      return;
    }
    _hits.add(
      SessionSearchHit(
        id: item.id,
        kind: item.kind,
        timestamp: item.timestamp,
        preview: sessionSearchPreview(item.text),
      ),
    );
  }

  /// An abandoned-fork hit, known OFF the archive's FINAL active branch
  /// (the census pass resolved the true leaf): finish() would drop it,
  /// so it must not consume the result cap — the default scope has to
  /// deliver full branch pages, not page fork records (the
  /// under-delivery + O(n²)-paging bug).
  bool _isOffBranch(_SearchItem item) {
    return query.scope == SessionSearchScope.branch &&
        _branchIds.isNotEmpty &&
        !_branchIds.contains(item.id);
  }

  void _trackTree(_SearchItem item) {
    // Leaf semantics match the storage's own (`leafIdAfterSessionRecord`):
    // every appended record becomes the active tip unless an explicit
    // LeafRecord moves the pointer (a leaf with an empty target leaves
    // the tip unchanged). The tip must track the WHOLE scan —
    // pinning it to the first record would walk the branch set from a
    // stale root and silently drop every branch hit but the root's.
    final leafTarget = item.leafTarget;
    if (leafTarget != null) {
      _activeLeaf = leafTarget;
    } else if (item.kind != 'leaf') {
      _activeLeaf = item.id;
    }
    _parentOf[item.id] = item.parentId;
    if (query.mode == SessionSearchMode.map &&
        _ordinalWanted.contains(item.id)) {
      _ordinalOf[item.id] = recordsTotal - 1;
    }
  }

  /// The leaf→root chain of [fromId] (tip included), cycle-safe.
  Set<String> _walkChain(String fromId) {
    final chain = <String>{};
    var cursor = fromId;
    while (cursor.isNotEmpty && chain.add(cursor)) {
      cursor = _parentOf[cursor] ?? '';
    }
    return chain;
  }

  /// Decodes one JSONL line and feeds it. Malformed lines (crash-torn
  /// tails) are skipped, never fatal. The byte extents are ignored —
  /// only the index builder tracks them.
  @override
  void seeLine(String line, int start, int end) {
    if (_stopped || line.isEmpty) return;
    final Object? json;
    try {
      json = json_conv.jsonDecode(line);
    } on Object {
      return; // torn tail line from a crash — skip.
    }
    if (json is! Map) return;
    final SessionRecord record;
    try {
      record = SessionRecord.fromJson(json.cast<String, dynamic>());
    } on Object {
      return; // unknown/future record shape (E6) — skip.
    }
    seeItem(_RecordItem(record));
  }

  /// Folds the collected state into the call outcome.
  SessionSearchOutcome finish() {
    final inMapMode = query.mode == SessionSearchMode.map;
    final checkpointMap = _checkpointMap(inMapMode);
    // Branch scope, search mode: the census-seeded FINAL branch set is
    // the truth (hits were already capped against it at collection);
    // without a census (tree scope, map mode) the walk from the leaf
    // decides, exactly as before.
    final branchIds = _branchIds.isNotEmpty
        ? _branchIds
        : _walkChain(_activeLeaf);
    return SessionSearchOutcome(
      hits: _visibleHits(branchIds),
      recordsExamined: recordsExamined,
      recordsTotal: recordsTotal,
      truncated: _stopped,
      nextContinuation: _continuationToken(),
      map: inMapMode
          ? _archiveMap(
              checkpointMap.entries,
              checkpointMap.maxDepth,
              branchIds,
            )
          : null,
      truncationReason: _stopReason,
    );
  }

  /// The checkpoint map fold: nesting depth over file-order record
  /// spans, plus one entry per checkpoint. Empty (depth 0) outside map
  /// mode or when the scan saw no checkpoints.
  EntriesMaxDepth _checkpointMap(bool inMapMode) {
    if (!inMapMode || _checkpointItems.isEmpty) {
      return (entries: const <CheckpointMapEntry>[], maxDepth: 0);
    }
    var maxDepth = 0;
    final entries = <CheckpointMapEntry>[];
    for (var i = 0; i < _checkpointItems.length; i++) {
      final checkpoint = _checkpointItems[i];
      final span = checkpoint.checkpointSpan!;
      final start = _spanStartOf(checkpoint, i);
      final end = _spanEndOf(checkpoint, i);
      final depth = _nestingDepth(i, start, end);
      maxDepth = depth > maxDepth ? depth : maxDepth;
      entries.add(
        CheckpointMapEntry(
          id: checkpoint.id,
          firstRecordId: span.firstId,
          lastRecordId: span.lastId,
          coversCount: span.coversCount,
          depth: depth,
        ),
      );
    }
    return (entries: entries, maxDepth: maxDepth);
  }

  /// A checkpoint's span runs from its first to its last covered
  /// record; ids the scan never saw (off-chain references) degrade to
  /// the checkpoint's own position — depth stays computable, never
  /// fatal.
  int _spanStartOf(_SearchItem checkpoint, int fallback) =>
      _ordinalOf[checkpoint.checkpointSpan!.firstId] ?? fallback;

  int _spanEndOf(_SearchItem checkpoint, int fallback) =>
      _ordinalOf[checkpoint.checkpointSpan!.lastId] ?? fallback;

  /// How many sibling checkpoints strictly contain checkpoint [at]'s
  /// span ([start], [end]), plus one for the checkpoint itself. A
  /// checkpoint NESTS another when its span is a strict superset.
  int _nestingDepth(int at, int start, int end) {
    var depth = 1;
    for (var j = 0; j < _checkpointItems.length; j++) {
      if (j == at) continue;
      final otherStart = _spanStartOf(_checkpointItems[j], j);
      final otherEnd = _spanEndOf(_checkpointItems[j], j);
      final strictlyContains =
          (otherStart < start && otherEnd >= end) ||
          (otherStart <= start && otherEnd > end);
      if (strictlyContains) depth++;
    }
    return depth;
  }

  /// Branch scope keeps only hits on the resolved branch set; the
  /// default scope delivers every collected hit.
  List<SessionSearchHit> _visibleHits(Set<String> branchIds) {
    return query.scope == SessionSearchScope.branch
        ? [
            for (final hit in _hits)
              if (branchIds.contains(hit.id)) hit,
          ]
        : _hits;
  }

  /// The continuation token only when the scan stopped on a RESUMABLE
  /// budget (cap or clock) — any other stop shape ends the scan.
  int? _continuationToken() {
    return _stopped &&
            (_stopReason == 'result cap' || _stopReason == 'time budget')
        ? recordsTotal - 1
        : null;
  }

  /// The map-mode [SessionArchiveMap] payload.
  SessionArchiveMap _archiveMap(
    List<CheckpointMapEntry> checkpointEntries,
    int maxDepth,
    Set<String> branchIds,
  ) {
    return SessionArchiveMap(
      recordCount: recordsTotal,
      kindCounts: _kindCounts,
      hiddenRangeCount: _hiddenRangeCount,
      hiddenRecordIdCount: _hiddenRecordIdCount,
      checkpoints: checkpointEntries,
      maxCheckpointDepth: maxDepth,
      branchRecordCount: branchIds.length,
      leafId: _activeLeaf.isEmpty ? null : _activeLeaf,
    );
  }
}

/// Searches an in-memory record list — the pure core the file scan feeds
/// (and the unit tests drive directly). Records must be in file order.
/// Map mode and branch scope run a cheap census pass first: map mode
/// seeds the ordinal table the checkpoint-depth fold needs (bounded by
/// checkpoint-referenced ids), branch scope resolves the archive's FINAL
/// active branch so the result cap counts true branch hits at
/// collection time (the E4 retention note covers the census's cost).
SessionSearchOutcome searchRecords(
  List<SessionRecord> records,
  SessionSearchQuery query,
) {
  final needsCensus =
      query.mode == SessionSearchMode.map ||
      (query.mode == SessionSearchMode.search &&
          query.scope == SessionSearchScope.branch);
  var ordinalWanted = const <String>{};
  var branchIds = const <String>{};
  if (needsCensus) {
    final census = _ScanAccumulator(query, censusOnly: true);
    for (final record in records) {
      census.seeItem(_RecordItem(record));
    }
    ordinalWanted = census._ordinalWanted;
    branchIds = census._walkChain(census._activeLeaf);
  }
  final accumulator = _ScanAccumulator(
    query,
    ordinalWanted: ordinalWanted,
    branchIds: branchIds,
  );
  for (final record in records) {
    accumulator.seeItem(_RecordItem(record));
    if (accumulator.stopped) break;
  }
  return accumulator.finish();
}

/// The per-line sink a streamed scan feeds: the raw scan's accumulator
/// or the sidecar-index builder. [seeLine] carries the line's absolute
/// byte extents (newline excluded; a final unterminated line ends at
/// EOF) — only the index builder consumes them.
abstract interface class _LineSink {
  void seeLine(String line, int start, int end);

  bool get stopped;

  void checkDeadline();
}

/// Streams one session segment, feeding every decoded record to
/// [accumulator]. Blocks stream through a bounded carry buffer (a line
/// may span blocks — the custom-record scanner's technique), so file
/// CONTENT memory stays flat regardless of file size (E4); the
/// accumulator's per-record ID bookkeeping is the documented linear cost
/// (see [_ScanAccumulator]). Malformed lines (crash-torn tails) are
/// skipped, never fatal. Library-private: an implementation detail of
/// [searchSessionFile], not public API.
Future<void> _scanSessionSegment(
  FileSystem fs,
  String path,
  _ScanAccumulator accumulator, {
  int blockBytes = sessionSearchScanBlockBytes,
}) async {
  // The Object bridge is the repo's flow-analysis workaround (the same
  // trick as session_repair's _repairIoSurface): promoting a
  // FileSystem-typed variable to the RangedReadFileSystem SUBTYPE inside
  // a ternary does not stick, so upcast first and probe that.
  final Object maybeRanged = fs;
  final ranged = maybeRanged is RangedReadFileSystem ? maybeRanged : null;
  if (ranged != null) {
    await _scanRanged(fs, ranged, path, accumulator, blockBytes);
    return;
  }
  await _scanWholeFile(fs, path, accumulator);
}

/// The whole-file fallback for file systems without ranged reads.
Future<void> _scanWholeFile(
  FileSystem fs,
  String path,
  _ScanAccumulator accumulator,
) async {
  final read = await fs.readTextLines(path);
  if (read.isErr) return;
  for (final line in read.valueOrNull ?? const <String>[]) {
    accumulator.seeLine(line, 0, 0);
    if (accumulator.stopped) return;
    accumulator.checkDeadline();
  }
}

/// The ranged-read path: stat first (a missing path or a directory is
/// an empty scan), then stream blocks. `fileInfo` lives on the full
/// [FileSystem] surface — [RangedReadFileSystem] only carries
/// `readRange` (the same dual-surface shape as the session repo's
/// `_readCustomRecordsStreamed`).
Future<void> _scanRanged(
  FileSystem fs,
  RangedReadFileSystem ranged,
  String path,
  _ScanAccumulator accumulator,
  int blockBytes,
) async {
  final info = await fs.fileInfo(path);
  if (info.isErr) return;
  final meta = info.valueOrNull;
  if (meta == null || meta.kind != FileKind.file) return;
  // The raw scan ignores the EOF flag: a failed block read leaves a
  // partial scan (the accumulator's stop state decides the outcome),
  // exactly the pre-#2508 behavior.
  await _streamSegmentLines(
    ranged,
    path,
    0,
    meta.size,
    accumulator,
    blockBytes,
  );
}

/// The bounded block stream from byte [start] to [size]: whole lines go
/// to [sink] as they complete; a partial tail carries into the next
/// block (or drains once at EOF). Returns true when the stream reached
/// EOF (the sink saw every byte); false on a failed block read or a
/// sink stop — the caller cannot claim coverage then. Shared by the raw
/// scan and the index build (issue #2508) — one line-seam behavior, two
/// sinks.
Future<bool> _streamSegmentLines(
  RangedReadFileSystem fs,
  String path,
  int start,
  int size,
  _LineSink sink,
  int blockBytes,
) async {
  var offset = start;
  // Partial line carried as raw BYTES (the session_chunk_reader
  // technique): a UTF-8 multibyte sequence split at a block boundary
  // stays intact because lines are decoded only once they are complete.
  var carry = <int>[];
  var carryStart = start;
  while (offset < size) {
    final end = (offset + blockBytes).clamp(0, size);
    final read = await fs.readRange(path, offset, end);
    final Uint8List? block = read.valueOrNull;
    if (block == null) return false;
    final result = _scanBlock(sink, block, carry, carryStart, offset);
    carry = result.carry;
    carryStart = result.carryStart;
    offset = end;
    sink.checkDeadline();
    if (sink.stopped) return false;
  }
  if (carry.isNotEmpty) {
    sink.seeLine(
      json_conv.utf8.decode(carry, allowMalformed: true),
      carryStart,
      size,
    );
  }
  return true;
}

/// Feeds every complete line in [block] (splicing a carried partial
/// from the previous block whose bytes begin at [carryStart]; [block]
/// itself starts at [blockStart]) and returns the surviving carry plus
/// its absolute start. An empty carry with `stopped` means the sink
/// ended the scan: it ends without draining the tail.
CarryCarryStart _scanBlock(
  _LineSink sink,
  List<int> block,
  List<int> carry,
  int carryStart,
  int blockStart,
) {
  var start = 0;
  var lineStart = carry.isNotEmpty ? carryStart : blockStart;
  for (;;) {
    final nl = block.indexOf(0x0A, start);
    if (nl < 0) break;
    final lineEnd = blockStart + nl;
    if (carry.isNotEmpty) {
      carry.addAll(block.sublist(start, nl));
      sink.seeLine(
        json_conv.utf8.decode(carry, allowMalformed: true),
        lineStart,
        lineEnd,
      );
      carry = <int>[];
    } else {
      sink.seeLine(
        json_conv.utf8.decode(block.sublist(start, nl), allowMalformed: true),
        lineStart,
        lineEnd,
      );
    }
    if (sink.stopped) return (carry: const <int>[], carryStart: lineEnd + 1);
    start = nl + 1;
    lineStart = blockStart + start;
  }
  if (start < block.length) carry.addAll(block.sublist(start));
  return (carry: carry, carryStart: lineStart);
}

/// Builds sidecar-index entries while a segment streams by (issue
/// #2508). Decodable TERMINATED records become [SessionSearchIndexEntry]
/// rows; a NON-decodable line still advances [end] — settled bytes are
/// never rescanned, and the line stays as invisible to the index as it
/// is to the raw scan. A final unterminated line NEVER advances [end]
/// and never enters [entries] — its bytes are not settled, so a later
/// append that merges or completes them must re-derive the region. A
/// decodable unterminated record is remembered as [tailEntry]: the raw
/// scan still finds such a record (it drains the final partial line at
/// EOF), so the walk must serve it too — from the header, never as a
/// settled row that a warm re-derivation would duplicate. A budget stop
/// leaves the sink partial — the covered prefix is persisted and the
/// next search resumes the build.
final class _IndexBuildSink implements _LineSink {
  _IndexBuildSink({
    this.deadline,
    required int segmentSize,
    required int end,
    List<SessionSearchIndexEntry> seedEntries = const [],
    // A private NAMED initializing formal is not part of the parameter
    // list, so the lint is suppressed at the parameter list instead
    // (the same shape as _ScanAccumulator's census seed).
    // ignore: prefer_initializing_formals
  }) : _segmentSize = segmentSize,
       _settled = end,
       entries = [...seedEntries];

  final DateTime? deadline;
  final int _segmentSize;

  /// The entries built so far (seeded with the prefix a previous build
  /// covered, when resuming).
  final List<SessionSearchIndexEntry> entries;

  /// The segment's decodable-but-unterminated final line, when the scan
  /// saw one. Only the LAST line can be unterminated, so at most one.
  SessionSearchIndexEntry? tailEntry;

  /// The byte position the build has settled (a line boundary, or EOF).
  int _settled;

  int get end => _settled;
  var _stopped = false;

  @override
  bool get stopped => _stopped;

  @override
  void checkDeadline() {
    if (!_stopped && deadline != null && DateTime.now().isAfter(deadline!)) {
      _stopped = true;
    }
  }

  @override
  void seeLine(String line, int start, int end) {
    if (_stopped) return;
    // Settle through the newline when the line is complete; an
    // unterminated tail line (a crash between the content flush and the
    // newline flush) stays UNSETTLED and OUT of [entries] — its bytes
    // are not covered, so a later append that merges or completes them
    // re-derives the region from the settled position (a settled entry
    // here would duplicate on every tail extension).
    final unterminated = end >= _segmentSize;
    if (!unterminated) _settled = end + 1;
    if (line.isEmpty) return;
    final decoded = _decodeIndexedRecord(line);
    if (decoded == null) return;
    final entry = _indexedEntryOf(
      decoded.record,
      timestampIso: decoded.timestampIso,
      start: start,
      end: end,
    );
    if (unterminated) {
      tailEntry = entry;
    } else {
      entries.add(entry);
    }
  }

  /// Decodes one segment line into the record plus its RAW persisted
  /// timestamp string (kept verbatim — the strict/degraded timestamp
  /// decode re-runs on the walk side). Null for a torn / foreign /
  /// unknown-shape line — invisible to the index exactly as it is to the
  /// raw scan.
  static RecordTimestampIso? _decodeIndexedRecord(String line) {
    final Object? json;
    try {
      json = json_conv.jsonDecode(line);
    } on Object {
      return null;
    }
    if (json is! Map) return null;
    final timestampIso = json['timestamp'];
    final SessionRecord record;
    try {
      record = SessionRecord.fromJson(json.cast<String, dynamic>());
    } on Object {
      return null; // unknown/future record shape (E6) — skip.
    }
    if (timestampIso is! String || timestampIso.isEmpty) return null;
    return (record: record, timestampIso: timestampIso);
  }

  /// Builds the index entry for one decoded record: the bounded
  /// searchable-text prefix plus the per-kind structural bits.
  SessionSearchIndexEntry _indexedEntryOf(
    SessionRecord record, {
    required String timestampIso,
    required int start,
    required int end,
  }) {
    final (textPrefix, textComplete) = _textPrefixOf(record);
    final (
      hiddenIdCount,
      checkpointFirstId,
      checkpointLastId,
      checkpointCoversCount,
      leafTarget,
    ) = _structuralBitsOf(
      record,
    );
    return SessionSearchIndexEntry(
      offset: start,
      length: end - start,
      id: record.id,
      parentId: record.parentId,
      timestampIso: timestampIso,
      kind: record.type,
      textPrefix: textPrefix,
      textComplete: textComplete,
      hiddenIdCount: hiddenIdCount,
      checkpointFirstId: checkpointFirstId,
      checkpointLastId: checkpointLastId,
      checkpointCoversCount: checkpointCoversCount,
      leafTarget: leafTarget,
    );
  }

  /// The bounded verbatim prefix of the record's searchable text plus
  /// whether the prefix IS the whole text. Never splits a surrogate pair
  /// at the cut — a mismatched prefix would still match correctly, but
  /// the prefix stays whole anyway.
  static TextPrefixMatch _textPrefixOf(SessionRecord record) {
    final text = sessionSearchText(record);
    final complete = text.length <= sessionSearchIndexPrefixChars;
    if (complete) return (text, true);
    var prefix = text.substring(0, sessionSearchIndexPrefixChars);
    if (prefix.isNotEmpty) {
      final last = prefix.codeUnitAt(prefix.length - 1);
      if (last >= 0xD800 && last <= 0xDBFF) {
        prefix = prefix.substring(0, prefix.length - 1);
      }
    }
    return (prefix, false);
  }

  /// The per-kind structural bits the map fold and the tree walk read:
  /// `(hiddenIdCount, checkpointFirst, checkpointLast, coversCount,
  /// leafTarget)` — all defaults for every other kind.
  static IntStringStringIntStringQuint _structuralBitsOf(SessionRecord record) {
    switch (record) {
      case HiddenRangeRecord(:final recordIds):
        return (recordIds.length, null, null, 0, null);
      case CompactCheckpointRecord(
        :final firstRecordId,
        :final lastRecordId,
        :final coversRecordIds,
      ):
        return (0, firstRecordId, lastRecordId, coversRecordIds.length, null);
      case LeafRecord(:final targetId?):
        return (0, null, null, 0, targetId.isNotEmpty ? targetId : null);
      default:
        return (0, null, null, 0, null);
    }
  }
}

/// One segment's freshly loaded (or tail-extended) index plus its path —
/// the indexed walk's unit. [tailEntry] rides AFTER [entries]: the
/// segment's decodable-but-unterminated final line.
final class _IndexedSegment {
  _IndexedSegment(this.path, this.entries, this.tailEntry);

  final String path;
  final List<SessionSearchIndexEntry> entries;
  final SessionSearchIndexEntry? tailEntry;

  /// Every record the segment holds, in file order.
  List<SessionSearchIndexEntry> get allEntries => [...entries, ?tailEntry];
}

/// Loads (building or tail-extending as needed) a sidecar index for
/// EVERY segment; null when any segment cannot be fully indexed within
/// [deadline] — the caller then falls back to the full decode scan
/// (fail-open; a budget-stopped build persists its covered prefix and
/// the next search resumes it).
///
/// Warm vs extend vs rebuild, all keyed on the segment's own stat pair
/// (the listing index's fingerprint pattern): an index whose recorded
/// size+mtime match the segment is served as-is — ZERO segment bytes;
/// a grown segment (recorded size < current) extends from `end`, the
/// stale unterminated-tail entry (whose bytes the append may have
/// merged or completed) is re-derived, never trusted; a shrunk segment
/// (truncate, rewrite, rotation reseed) or a same-size mtime drift
/// rebuilds from zero.
Future<List<_IndexedSegment>?> _loadSegmentIndexes(
  FileSystem fs,
  RangedReadFileSystem ranged,
  List<String> segments,
  DateTime deadline,
  int blockBytes,
) async {
  const store = SessionSearchIndexStore();
  final loaded = <_IndexedSegment>[];
  for (final segment in segments) {
    final loadedSegment = await _loadSegmentIndex(
      fs,
      ranged,
      store,
      segment,
      deadline,
      blockBytes,
    );
    if (loadedSegment == null) return null;
    loaded.add(loadedSegment);
  }
  return loaded;
}

/// Whether [existing] fingerprint-matches [meta] (size+mtime equal and
/// coverage within the segment) — the zero-read serve path.
bool _indexWarm(SessionSearchIndexFile? existing, FileInfo meta) =>
    existing != null &&
    existing.end <= existing.size &&
    existing.size == meta.size &&
    existing.mtimeMs == meta.mtimeMs;

/// Whether [existing]'s covered prefix can seed a tail extension of
/// [meta] (a grown segment, or a matching fingerprint at equal size —
/// the mtime-drift rebuild falls out of the false arm).
bool _indexExtendable(SessionSearchIndexFile? existing, FileInfo meta) =>
    existing != null &&
    existing.end <= meta.size &&
    existing.size <= meta.size &&
    (existing.end < meta.size || existing.mtimeMs == meta.mtimeMs);

/// Loads ONE segment's index: warm serve (zero segment bytes), tail
/// extension from the covered prefix, or a full rebuild; persists the
/// result so the next search pays only the new tail. Null when the
/// segment cannot be indexed within [deadline] (budget spent mid-build
/// or a failed block read — coverage unproven) — the caller falls back
/// to the raw scan.
Future<_IndexedSegment?> _loadSegmentIndex(
  FileSystem fs,
  RangedReadFileSystem ranged,
  SessionSearchIndexStore store,
  String segment,
  DateTime deadline,
  int blockBytes,
) async {
  final info = await fs.fileInfo(segment);
  if (info.isErr) return null;
  final meta = info.valueOrNull;
  if (meta == null || meta.kind != FileKind.file) return null;
  final existing = await store.read(fs, segment);
  // The explicit null conjunct gives the flow analysis the promotion the
  // helper call alone cannot.
  if (existing != null && _indexWarm(existing, meta)) {
    return _IndexedSegment(segment, existing.entries, existing.tailEntry);
  }
  final extendable = existing != null && _indexExtendable(existing, meta);
  final startEnd = extendable ? existing.end : 0;
  final sink = _IndexBuildSink(
    deadline: deadline,
    segmentSize: meta.size,
    end: startEnd,
    seedEntries: extendable ? existing.entries : const [],
  );
  final reachedEof = await _streamSegmentLines(
    ranged,
    segment,
    startEnd,
    meta.size,
    sink,
    blockBytes,
  );
  // Persist the covered prefix — complete or partial — so the next
  // search pays only the new tail. A write failure is cache-only.
  await store.write(
    fs,
    segment,
    SessionSearchIndexFile(
      end: sink.end,
      size: meta.size,
      mtimeMs: meta.mtimeMs,
      entries: sink.entries,
      tailEntry: sink.tailEntry,
    ),
  );
  if (sink.stopped) return null; // budget spent mid-build — raw fallback.
  if (!reachedEof) return null; // a failed block read — coverage unproven.
  return _IndexedSegment(segment, sink.entries, sink.tailEntry);
}

/// Resolves the walk item for one index entry: the cheap index view
/// whenever the stored prefix settles match AND preview exactly, else a
/// byte-offset read of the record itself (the verification path — the
/// index can then never change hit semantics, only skip byte reads).
/// Returns null when the verification read fails: the caller aborts the
/// indexed walk and the query falls back to the raw scan (fail-open —
/// substituting the index view here would silently DROP a hit the raw
/// scan would deliver, or confirm one the bytes contradict).
Future<_SearchItem?> _walkItem(
  RangedReadFileSystem ranged,
  String segmentPath,
  SessionSearchIndexEntry entry,
  SessionSearchQuery query,
  RegExp? pattern,
) async {
  final base = _IndexItem(entry);
  if (pattern == null || entry.textComplete) return base;
  if (!_passesFilters(base, query)) return base;
  // A prefix match confirms the hit (the prefix is part of the capped
  // text); the preview renders exactly from the prefix only when the
  // clip has provably bitten on BOTH sides — the flattened prefix is
  // STRICTLY longer than the preview cap, so prefix and full text render
  // the same `159 chars + '…'`. Exactly-at-cap is ambiguous (the prefix
  // would render un-clipped while the longer full text clips) and falls
  // through to the byte-offset verification. Anything else is
  // inconclusive — resolve against the record's own bytes.
  final prefixMatch = _matches(base, pattern);
  final previewExact =
      entry.textPrefix.replaceAll('\n', ' ').trim().length >
      sessionSearchPreviewChars;
  if (prefixMatch && previewExact) return base;
  final record = await _decodeRecordAt(ranged, segmentPath, entry);
  return record == null ? null : _RecordItem(record);
}

/// The verification read: the record's own line by byte offset.
Future<SessionRecord?> _decodeRecordAt(
  RangedReadFileSystem ranged,
  String segmentPath,
  SessionSearchIndexEntry entry,
) async {
  try {
    final read = await ranged.readRange(
      segmentPath,
      entry.offset,
      entry.offset + entry.length,
    );
    final Uint8List? bytes = read.valueOrNull;
    if (bytes == null) return null;
    final json = json_conv.jsonDecode(
      json_conv.utf8.decode(bytes, allowMalformed: true),
    );
    if (json is! Map) return null;
    return SessionRecord.fromJson(json.cast<String, dynamic>());
  } on Object {
    return null;
  }
}

/// Searches a whole session file chain — the production path behind the
/// `session_search` tool. When every segment (rotations included, per
/// `listSessionSegmentPaths`) carries a valid sidecar index the walk
/// reads record metadata + text prefixes and touches segment bytes only
/// for inconclusive match/preview verification (issue #2508); the index
/// itself is built or tail-extended by one decode pass, persisted, and
/// resumed incrementally across calls. Otherwise — no index yet, a
/// budget-stopped build, or a file system without ranged reads — the
/// scan streams every segment's content in blocks under the query's
/// continuation token and a wall-clock [timeBudget] (E4/E5); never
/// loads the file into memory. Both paths share one accumulator, so
/// hits, ordering and continuation tokens are identical. Map mode and
/// branch scope pay one extra cheap census pass first (structure only —
/// see [searchRecords]): the real pass then keeps its ordinal table
/// bounded and caps true branch hits with full knowledge.
Future<SessionSearchOutcome> searchSessionFile(
  FileSystem fs,
  String sessionPath,
  SessionSearchQuery query, {
  Duration timeBudget = sessionSearchTimeBudget,
  int blockBytes = sessionSearchScanBlockBytes,
}) async {
  final deadline = DateTime.now().add(timeBudget);
  final segments = await listSessionSegmentPaths(fs, sessionPath);
  if (fs case final RangedReadFileSystem ranged) {
    final indexed = await _loadSegmentIndexes(
      fs,
      ranged,
      segments,
      deadline,
      blockBytes,
    );
    if (indexed != null) {
      final outcome = await _searchIndexed(ranged, indexed, query, deadline);
      if (outcome != null) return outcome;
      // A verification read failed mid-walk: fail open to the raw scan
      // (the worst case is today's full decode scan, never a dropped
      // hit) — the deadline carries over, matching a budget stop.
    }
  }
  final needsCensus =
      query.mode == SessionSearchMode.map ||
      (query.mode == SessionSearchMode.search &&
          query.scope == SessionSearchScope.branch);
  var ordinalWanted = const <String>{};
  var branchIds = const <String>{};
  if (needsCensus) {
    final census = _ScanAccumulator(
      query,
      deadline: deadline,
      censusOnly: true,
    );
    for (final segment in segments) {
      await _scanSessionSegment(fs, segment, census, blockBytes: blockBytes);
      if (census.stopped) break;
    }
    ordinalWanted = census._ordinalWanted;
    branchIds = census._walkChain(census._activeLeaf);
  }
  final accumulator = _ScanAccumulator(
    query,
    deadline: deadline,
    ordinalWanted: ordinalWanted,
    branchIds: branchIds,
  );
  for (final segment in segments) {
    await _scanSessionSegment(fs, segment, accumulator, blockBytes: blockBytes);
    if (accumulator.stopped) break;
  }
  return accumulator.finish();
}

/// The indexed walk over fully-loaded segment indexes (issue #2508): the
/// same census + accumulate shape as [searchRecords], fed index items —
/// with the byte-offset verification resolving any match or preview the
/// bounded text prefix cannot settle. Hits, ordering, continuation
/// tokens and the map fold are produced by the SAME accumulator as the
/// raw scan, so the outcomes are identical by construction. Returns
/// null when a verification read fails mid-walk — the caller falls back
/// to the raw scan for the whole query (fail-open).
Future<SessionSearchOutcome?> _searchIndexed(
  RangedReadFileSystem ranged,
  List<_IndexedSegment> segments,
  SessionSearchQuery query,
  DateTime deadline,
) async {
  final seeds = _needsCensus(query) ? _indexedCensus(segments, query) : null;
  final accumulator = _ScanAccumulator(
    query,
    deadline: deadline,
    ordinalWanted: seeds?.ordinalWanted ?? const <String>{},
    branchIds: seeds?.branchIds ?? const <String>{},
  );
  final pattern = accumulator._pattern;
  outer:
  for (final segment in segments) {
    for (final entry in segment.allEntries) {
      final item = await _walkItem(ranged, segment.path, entry, query, pattern);
      if (item == null) return null; // verification failed — raw fallback.
      accumulator.seeItem(item);
      if (accumulator.stopped) break outer;
      accumulator.checkDeadline();
      if (accumulator.stopped) break outer;
    }
  }
  return accumulator.finish();
}

/// Whether the query's mode/scope needs the cheap structure-only census
/// before the real walk (map mode needs the ordinal seeds, branch scope
/// the final active branch).
bool _needsCensus(SessionSearchQuery query) =>
    query.mode == SessionSearchMode.map ||
    (query.mode == SessionSearchMode.search &&
        query.scope == SessionSearchScope.branch);

/// The census seeds over the indexed entries: the ids whose ordinals the
/// checkpoint depth fold needs, and the archive's FINAL active branch
/// (tip-to-root of the true active leaf) — identical data to the raw
/// scan's census pass, read from the index instead of the bytes.
OrdinalWantedBranchIds _indexedCensus(
  List<_IndexedSegment> segments,
  SessionSearchQuery query,
) {
  final census = _ScanAccumulator(query, censusOnly: true);
  for (final segment in segments) {
    for (final entry in segment.allEntries) {
      census.seeItem(_IndexItem(entry));
      if (census.stopped) break;
    }
    if (census.stopped) break;
  }
  return (
    ordinalWanted: census._ordinalWanted,
    branchIds: census._walkChain(census._activeLeaf),
  );
}
