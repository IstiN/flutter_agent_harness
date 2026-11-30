/// Per-segment sidecar record index for `session_search` (issue #2508).
///
/// One JSON file per session segment — `<segment>.idx` — remembering what
/// one full decode pass of that segment saw: per record the byte
/// offset+length of its line, the tree facts (id, parentId), the raw
/// timestamp string, the record kind, a bounded verbatim prefix of the
/// searchable text (the regex prefilter: a match inside the prefix is a
/// match of the record; a non-match on a prefix that IS the whole text is
/// a conclusive reject), and the structural bits map mode needs
/// (hidden-id count, checkpoint span, leaf target).
///
/// The session file is append-only, so the index is validated against the
/// segment's size+mtime (the same stat-fingerprint pattern as the
/// listing index, issue #2053): `end == size` plus a matching mtime uses
/// the entries as-is; a grown segment re-scans ONLY the bytes past `end`
/// and rewrites the index (the build is incremental across calls — a
/// budget-stopped build persists its covered prefix and the next search
/// resumes it); a shrunk segment (truncate, rewrite, rotation reseed)
/// rebuilds from zero. Any read/decode/write trouble fails open — the
/// caller falls back to the full decode scan, which stays the authority.
///
/// This is a cache of the scan, never the authority: the indexed search
/// verifies every inconclusive text match against the segment's own
/// bytes, so a stale index can never change hit semantics — the worst
/// case is today's full scan.
library;

import 'dart:convert' as json_conv;

import '../env/execution_env.dart';

/// Bump when the entry shape changes in a way old readers must reject.
const int sessionSearchIndexVersion = 1;

/// Searchable-text prefix kept per record (characters). Long enough that
/// the hit preview (160 chars) renders exactly from it in the common
/// case; short enough that the index stays ~1000× smaller than the
/// ledger (issue #2508's measured 7.4 GiB → ~10 MB).
const int sessionSearchIndexPrefixChars = 256;

/// One indexed record of a session segment.
final class SessionSearchIndexEntry {
  /// Creates an entry.
  const SessionSearchIndexEntry({
    required this.offset,
    required this.length,
    required this.id,
    required this.parentId,
    required this.timestampIso,
    required this.kind,
    required this.textPrefix,
    required this.textComplete,
    this.hiddenIdCount = 0,
    this.checkpointFirstId,
    this.checkpointLastId,
    this.checkpointCoversCount = 0,
    this.leafTarget,
  });

  /// Byte offset of the record's line start in the segment.
  final int offset;

  /// Byte length of the record's line, newline excluded.
  final int length;

  /// Record id.
  final String id;

  /// Record parentId (null for a tree root).
  final String? parentId;

  /// The record's raw persisted timestamp string, kept verbatim so the
  /// search's decode (strict-first with the degraded placeholder) is
  /// reproduced bit-for-bit.
  final String timestampIso;

  /// The record's `type` (`message`, `compact_checkpoint`, …).
  final String kind;

  /// Verbatim prefix of the record's searchable text (may contain
  /// newlines — matching runs on the un-flattened text, exactly like the
  /// full scan). Empty for kinds without searchable text.
  final String textPrefix;

  /// Whether [textPrefix] is the record's ENTIRE searchable text — a
  /// prefix non-match is then a conclusive reject (no byte read).
  final bool textComplete;

  /// `hidden_range`: how many record ids the range covers.
  final int hiddenIdCount;

  /// `compact_checkpoint`: span start id.
  final String? checkpointFirstId;

  /// `compact_checkpoint`: span end id.
  final String? checkpointLastId;

  /// `compact_checkpoint`: coversRecordIds.length.
  final int checkpointCoversCount;

  /// `leaf`: the non-empty targetId the leaf pointer moves to.
  final String? leafTarget;

  /// Decodes one entry line; null on any shape drift (fail-open).
  static SessionSearchIndexEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final offset = _requiredNonNegativeInt(json, 'o');
    final length = _requiredNonNegativeInt(json, 'l');
    final id = _requiredNonEmptyString(json, 'id');
    final timestampIso = _requiredNonEmptyString(json, 't');
    final kind = _requiredNonEmptyString(json, 'k');
    if (offset == null ||
        length == null ||
        id == null ||
        timestampIso == null ||
        kind == null) {
      return null;
    }
    final parentId = _optionalString(json, 'p');
    final textPrefix = _optionalString(json, 'x');
    final textComplete = _optionalBool(json, 'c');
    final hiddenIdCount = _optionalInt(json, 'h');
    final checkpointFirstId = _optionalString(json, 'cf');
    final checkpointLastId = _optionalString(json, 'cl');
    final checkpointCoversCount = _optionalInt(json, 'cc');
    final leafTarget = _optionalString(json, 'lf');
    final fields = [
      parentId,
      textPrefix,
      textComplete,
      hiddenIdCount,
      checkpointFirstId,
      checkpointLastId,
      checkpointCoversCount,
      leafTarget,
    ];
    if (fields.contains(_drift)) {
      return null; // any present-but-wrong-type field rebuilds the index.
    }
    return SessionSearchIndexEntry(
      offset: offset,
      length: length,
      id: id,
      parentId: parentId as String?,
      timestampIso: timestampIso,
      kind: kind,
      textPrefix: textPrefix as String? ?? '',
      textComplete: textComplete as bool? ?? false,
      hiddenIdCount: hiddenIdCount as int? ?? 0,
      checkpointFirstId: checkpointFirstId as String?,
      checkpointLastId: checkpointLastId as String?,
      checkpointCoversCount: checkpointCoversCount as int? ?? 0,
      leafTarget: leafTarget as String?,
    );
  }

  /// Shape-drift marker: an optional field was PRESENT with the wrong
  /// type. Distinct from absent (null) — drift rejects the whole index
  /// file (rebuild), absence takes the field's default.
  static const Object _drift = Object();

  /// Reads [key] as a non-negative int (required); null on drift.
  static int? _requiredNonNegativeInt(Map<Object?, Object?> json, String key) {
    final value = json[key];
    return value is int && value >= 0 ? value : null;
  }

  /// Reads [key] as a non-empty string (required); null on drift.
  static String? _requiredNonEmptyString(
    Map<Object?, Object?> json,
    String key,
  ) {
    final value = json[key];
    return value is String && value.isNotEmpty ? value : null;
  }

  /// Reads [key] as an optional String: null when absent, the value when
  /// present-and-String, [_drift] when present with any other type.
  static Object? _optionalString(Map<Object?, Object?> json, String key) {
    final value = json[key];
    if (value == null) return null;
    return value is String ? value : _drift;
  }

  /// Reads [key] as an optional bool: null when absent, the value when
  /// present-and-bool, [_drift] when present with any other type.
  static Object? _optionalBool(Map<Object?, Object?> json, String key) {
    final value = json[key];
    if (value == null) return null;
    return value is bool ? value : _drift;
  }

  /// Reads [key] as an optional int: null when absent, the value (any
  /// int, negatives included) when present-and-int, [_drift] otherwise.
  static Object? _optionalInt(Map<Object?, Object?> json, String key) {
    final value = json[key];
    if (value == null) return null;
    return value is int ? value : _drift;
  }

  /// Encodes one entry line.
  Map<String, Object?> toJson() => {
    'o': offset,
    'l': length,
    'id': id,
    if (parentId != null) 'p': parentId,
    't': timestampIso,
    'k': kind,
    if (textPrefix.isNotEmpty) 'x': textPrefix,
    'c': textComplete,
    if (hiddenIdCount != 0) 'h': hiddenIdCount,
    if (checkpointFirstId != null) 'cf': checkpointFirstId,
    if (checkpointLastId != null) 'cl': checkpointLastId,
    if (checkpointCoversCount != 0) 'cc': checkpointCoversCount,
    if (leafTarget != null) 'lf': leafTarget,
  };
}

/// The decoded `<segment>.idx` content: the validity header plus one
/// entry per indexed record. [end] is the byte position the entries'
/// scan settled at — the end of the last NEWLINE-TERMINATED line; a
/// segment whose final line lacks the trailing newline leaves that line
/// to [tailEntry] (decoded at index time) and keeps [end] before it.
/// [size] is the segment's byte size at scan time — together with
/// [mtimeMs] the warm-read fingerprint: equal values mean the segment is
/// byte-identical to what the scan saw.
final class SessionSearchIndexFile {
  /// Creates an index file snapshot.
  const SessionSearchIndexFile({
    required this.end,
    required this.size,
    required this.mtimeMs,
    required this.entries,
    this.tailEntry,
  });

  /// Byte position the indexed scan settled at (before an unterminated
  /// final line, at EOF otherwise).
  final int end;

  /// Segment byte size at scan time.
  final int size;

  /// Segment mtime (epoch ms) when the scan covered [end].
  final int mtimeMs;

  /// One entry per decodable TERMINATED record, in file order.
  final List<SessionSearchIndexEntry> entries;

  /// The segment's final line when it is a decodable record WITHOUT the
  /// trailing newline (a crash between the content flush and the newline
  /// flush). Indexed separately — never settled — so a later append that
  /// merges or completes those bytes re-derives the region instead of
  /// trusting a stale extent. Null when the final line is terminated or
  /// not a decodable record.
  final SessionSearchIndexEntry? tailEntry;

  /// Decodes the index file content; null on any foreign/corrupt shape
  /// (fail-open — the caller rebuilds).
  static SessionSearchIndexFile? fromJson(Object? json) {
    if (json is! Map) return null;
    final end = _headerNonNegativeInt(json, 'end');
    final size = _headerNonNegativeInt(json, 'size');
    final mtime = _headerNonNegativeInt(json, 'mtime');
    final rows = json['entries'];
    if (json['v'] != sessionSearchIndexVersion ||
        end == null ||
        size == null ||
        mtime == null ||
        rows is! List) {
      return null;
    }
    final entries = _entriesOf(rows);
    if (entries == null) return null;
    // The tail decodes through the same entry reader; a foreign tail
    // degrades to absent exactly like an absent one (fail-open).
    final tail = SessionSearchIndexEntry.fromJson(json['tail']);
    return SessionSearchIndexFile(
      end: end,
      size: size,
      mtimeMs: mtime,
      entries: entries,
      tailEntry: tail,
    );
  }

  /// Reads a header scalar as a non-negative int; null on drift.
  static int? _headerNonNegativeInt(Map<Object?, Object?> json, String key) {
    final value = json[key];
    return value is int && value >= 0 ? value : null;
  }

  /// Decodes every entry row; null on any single foreign row (the whole
  /// file rebuilds rather than silently dropping records).
  static List<SessionSearchIndexEntry>? _entriesOf(List<Object?> rows) {
    final entries = <SessionSearchIndexEntry>[];
    for (final row in rows) {
      final entry = SessionSearchIndexEntry.fromJson(row);
      if (entry == null) return null;
      entries.add(entry);
    }
    return entries;
  }

  /// Encodes the index file content.
  Map<String, Object?> toJson() => {
    'v': sessionSearchIndexVersion,
    'end': end,
    'size': size,
    'mtime': mtimeMs,
    'entries': [for (final entry in entries) entry.toJson()],
    if (tailEntry != null) 'tail': tailEntry!.toJson(),
  };
}

/// Reads and writes `<segment>.idx` on a [FileSystem]. Stateless.
///
/// Every operation fails open: a read that fails, or decodes to a
/// foreign shape, yields null (the caller rescans); a write that fails
/// is dropped (the next search rebuilds). Writes stage through a tmp
/// sibling + atomic rename when the backend can rename — a concurrent
/// reader never sees a torn index — and fall back to a direct write
/// otherwise.
final class SessionSearchIndexStore {
  /// Creates a store (constant — the store is stateless).
  const SessionSearchIndexStore();

  /// In-flight temp name; consumed by the atomic rename on renamable
  /// backends, removed best-effort otherwise.
  static const String _tmpSuffix = '.tmp';

  /// The sidecar path for [segmentPath].
  String indexPathFor(String segmentPath) => '$segmentPath.idx';

  /// Reads the segment's index; null when absent, unreadable, or of a
  /// foreign/corrupt shape (fail-open).
  Future<SessionSearchIndexFile?> read(
    FileSystem fs,
    String segmentPath,
  ) async {
    try {
      final read = await fs.readTextFile(indexPathFor(segmentPath));
      if (read.isErr) return null;
      final text = read.valueOrNull;
      if (text == null || text.isEmpty) return null;
      final Object? decoded;
      try {
        decoded = json_conv.jsonDecode(text);
      } on Object {
        return null; // torn / foreign content — rebuild, never a crash.
      }
      return SessionSearchIndexFile.fromJson(decoded);
    } on Object {
      return null;
    }
  }

  /// Writes [index] for [segmentPath]; true when a write was observed
  /// successful. Any failure is swallowed (cache-only concern).
  ///
  /// Never deletes anything (session-zone AC3: the only removal gate is
  /// the session repo's): a rename-refused backend leaves the staged
  /// `<segment>.idx.tmp` behind as an inert orphan — nothing reads it
  /// (the store reads only `<segment>.idx`) and the next write
  /// overwrites the same name, so it neither accumulates nor affects
  /// results.
  Future<bool> write(
    FileSystem fs,
    String segmentPath,
    SessionSearchIndexFile index,
  ) async {
    try {
      final finalPath = indexPathFor(segmentPath);
      final tmpPath = '$finalPath$_tmpSuffix';
      final text = json_conv.jsonEncode(index.toJson());
      final staged = await fs.writeFile(tmpPath, text);
      if (staged.isErr) {
        // Cannot stage: try the direct write (best effort, non-atomic).
        final direct = await fs.writeFile(finalPath, text);
        return direct.isOk;
      }
      if (fs case final RenamableFileSystem renamable) {
        final renamed = await renamable.renamePath(tmpPath, finalPath);
        if (renamed.isOk) return true;
        // Rename refused: fall through to the direct write. The staged
        // tmp stays as an inert orphan (see the doc above).
      }
      final direct = await fs.writeFile(finalPath, text);
      return direct.isOk;
    } on Object {
      return false;
    }
  }
}
