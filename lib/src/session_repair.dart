/// Session-ledger repair (gh-1073): rewrites a bloated session JSONL,
/// dropping or superseding the append-only `custom` ledger records that
/// grew a month-long session to 12.4 GiB — without touching the
/// conversation itself (messages, custom_message records, the tree
/// structure) — so the session resumes.
///
/// The ledger records are safe to drop BY CONSTRUCTION:
/// - `model_request_summary` / `trajectory_prompt_blob` /
///   `trajectory_manifest_blob` / `trajectory_wire_dump` — Request-tab
///   replay detail; the transcript renders without them.
/// - `shell_job_registry` / `subagent_registry` — latest-snapshot-wins
///   registries; only the newest snapshot needs to survive for resume-time
///   rehydration.
///
/// Unknown custom types and unparseable lines are KEPT (repair is
/// conservative — it deletes only what it provably understands). Pure
/// Dart over the [FileSystem] abstraction; range reads make the rewrite
/// linear-time and bounded-memory even on a multi-GiB file.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'env/execution_env.dart';
import 'session/obligations_ledger.dart' show obligationsLedgerRecordType;
import 'session/record_quarantine.dart'
    show QuarantinedRecord, quarantineFindingForLine, quarantineFixedLine;
import 'session_line_scanner.dart';
import 'session/session_storage.dart' show shallowCustomHeader;

typedef RangedRenamable = ({
  RangedReadFileSystem ranged,
  RenamableFileSystem renamable,
});
typedef IntIntPair = (int, int);

/// `custom` ledger types dropped entirely: replay-only detail (the
/// Request tab), never projected into context, never read on resume.
const Set<String> repairDropCustomTypes = {
  'model_request_summary',
  'trajectory_prompt_blob',
  'trajectory_manifest_blob',
  'trajectory_wire_dump',
};

/// `custom` ledger types where the LATEST record supersedes all earlier
/// ones: registry snapshots read only through their last occurrence.
const Set<String> repairKeepLatestCustomTypes = {
  'shell_job_registry',
  'subagent_registry',
  // Issue #1380 A1: the obligations ledger — every mutation appends a
  // fresh full snapshot; only the newest one feeds the projection.
  obligationsLedgerRecordType,
};

/// Severity of a [SessionRepairException].
enum SessionRepairErrorCode {
  /// The session file does not exist.
  notFound,

  /// The filesystem cannot stream or rename (repair needs both).
  unsupported,

  /// Any other failure.
  unknown,
}

/// Repair failure with a stable code for host surfaces.
final class SessionRepairException implements Exception {
  const SessionRepairException(this.message, {required this.code});

  final String message;
  final SessionRepairErrorCode code;

  @override
  String toString() => 'SessionRepairException(${code.name}): $message';
}

/// What one repair pass saw and changed.
final class SessionRepairReport {
  const SessionRepairReport({
    required this.path,
    required this.recordsRead,
    required this.recordsKept,
    required this.droppedByType,
    required this.droppedBytesByType,
    required this.keptLatestByType,
    required this.bytesBefore,
    required this.bytesAfter,
    required this.backupPath,
    required this.dryRun,
    required this.untouchedSegments,
    this.malformedRecords = const [],
    this.malformedTotal = 0,
    this.malformedRepaired = 0,
  });

  /// The session file this pass targeted.
  final String path;

  /// Total non-blank lines below the header.
  final int recordsRead;

  /// Records kept in the rewritten file (header excluded) — counted per
  /// line, never derived from merged byte-span counts.
  final int recordsKept;

  /// Dropped records per custom type — full ledger drops AND superseded
  /// registry snapshots.
  final Map<String, int> droppedByType;

  /// Dropped BYTES per custom type (gh-1590) — the same population as
  /// [droppedByType], weighted: one 2.7 MB `model_request_summary` row
  /// outweighs a thousand small ones, and the records line alone cannot
  /// show what actually shrank.
  final Map<String, int> droppedBytesByType;

  /// Latest snapshots KEPT per superseding registry type.
  final Map<String, int> keptLatestByType;

  /// Session file size before (the backup's size after).
  final int bytesBefore;

  /// Session file size after. The REAL pass stats the rewritten file;
  /// a dry run PROJECTS it — the byte sum of the kept spans (header +
  /// survivors + latest keep-latest snapshots), exactly what pass 2
  /// would stream (gh-1590: the dry run must show the reduction it
  /// would give, not `bytesBefore` parroting back).
  final int bytesAfter;

  /// Where the original was preserved (`.bak` suffix).
  final String backupPath;

  /// Whether this pass only counted.
  final bool dryRun;

  /// Rotated `<file>.part-NN` segments (gh-1077) found next to [path] that
  /// this pass did NOT touch — they still hold their ledger records, so
  /// `bytesBefore`/`bytesAfter` alone overstate the on-disk reduction
  /// when this is non-zero.
  final int untouchedSegments;

  /// The malformed-timestamp records the gh-2178 scan found (the scan
  /// mode's report — includes records outside any boot window). Bounded:
  /// the first [malformedReportCap] findings individually, everything
  /// beyond them counted in [malformedTotal].
  final List<QuarantinedRecord> malformedRecords;

  /// Total malformed-timestamp records found (may exceed
  /// [malformedRecords].length).
  final int malformedTotal;

  /// Malformed-timestamp records this pass FIXED in place (0 on a dry
  /// run). A fixed record keeps its identity and payload; only the
  /// timestamp value becomes valid, so the file resumes with no
  /// quarantine report for it.
  final int malformedRepaired;

  /// Findings individually listed by [summaryLines]; beyond this the
  /// count summary carries the rest (the same flood-cap idea as the
  /// runtime report).
  static const int malformedReportCap = 50;

  /// Human-readable summary lines for a CLI report.
  List<String> summaryLines() {
    final droppedTotal = droppedByType.values.fold<int>(0, (a, b) => a + b);
    final droppedBytesTotal = droppedBytesByType.values.fold<int>(
      0,
      (a, b) => a + b,
    );
    final keptLatestTotal = keptLatestByType.values.fold<int>(
      0,
      (a, b) => a + b,
    );
    return [
      '${dryRun ? 'would repair' : 'repaired'} $path: '
          '$recordsRead records read, $recordsKept kept',
      if (droppedTotal > 0)
        'dropped $droppedTotal ledger records: ${_counts(droppedByType)}',
      if (droppedBytesTotal > 0)
        'reclaimed ${_bytes(droppedBytesTotal)}: '
            '${_counts(droppedBytesByType, _bytes)}',
      if (keptLatestTotal > 0)
        'kept the latest snapshot of: ${_counts(keptLatestByType)}',
      // gh-2178 scan mode: the malformed-timestamp records, each named
      // (file+line+id+raw) up to the cap, then the count summary.
      if (malformedTotal > 0) ...[
        if (malformedRepaired > 0)
          'fixed $malformedRepaired malformed-timestamp record(s)'
              '${dryRun ? ' (dry run: nothing written)' : ''}',
        for (final finding in malformedRecords) finding.describe(),
        if (malformedTotal > malformedRecords.length)
          '... and ${malformedTotal - malformedRecords.length} more '
              'malformed-timestamp record(s)',
      ],
      if (untouchedSegments > 0)
        '$untouchedSegments rotated segment(s) untouched — ledger '
            'records remain in ${path.split('/').last}.part-*',
      '${_bytes(bytesBefore)} → ${_bytes(bytesAfter)}'
          '${dryRun ? ' (projected)' : ' · original kept at $backupPath'}',
    ];
  }

  static String _counts(
    Map<String, int> counts, [
    String Function(int)? formatValue,
  ]) => [
    for (final entry in counts.entries)
      '${entry.key}×'
          '${formatValue == null ? entry.value : formatValue(entry.value)}',
  ].join(', ');

  static String _bytes(int bytes) {
    if (bytes >= (1 << 30)) {
      return '${(bytes / (1 << 30)).toStringAsFixed(2)} GiB';
    }
    if (bytes >= (1 << 20)) {
      return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
    }
    if (bytes >= (1 << 10)) {
      return '${(bytes / (1 << 10)).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }
}

/// The `customType` of a `custom` record line, decoded from its bounded
/// header (`shallowCustomHeader` — canonical writer order, payload
/// excluded). Null when the line is not a sniffable custom record — the
/// caller keeps those verbatim.
String? _sniffCustomType(String line) {
  if (!line.startsWith('{"type":"custom"')) return null;
  final header = shallowCustomHeader(line);
  if (header == null) return null;
  try {
    final decoded = jsonDecode(header);
    if (decoded is! Map<String, dynamic>) return null;
    final type = decoded['customType'];
    return type is String ? type : null;
  } on Object {
    return null;
  }
}

/// Rewrites the session file at [path] with the ledger `custom` records
/// dropped ([repairDropCustomTypes]) or superseded by their latest
/// snapshot ([repairKeepLatestCustomTypes]). Everything else — messages,
/// unknown customs, unparseable lines — is copied verbatim. The original
/// is preserved at `<path>.bak` (renamed, not copied) and the repaired
/// content takes the original's place atomically.
///
/// [dryRun] counts without touching anything; its report PROJECTS the
/// rewrite — `bytesAfter` is the byte sum of the kept spans (the same
/// spans pass 2 streams) and `droppedBytesByType` weighs each ledger's
/// contribution (gh-1590), so `--dry-run` shows the reduction it would
/// give instead of `bytesBefore` parroting back. Requires a
/// [RangedReadFileSystem] (bounded streaming) and a
/// [RenamableFileSystem] (atomic swap) — anything else fails with
/// [SessionRepairErrorCode.unsupported] rather than half-applying.
Future<SessionRepairReport> repairSessionLedgers(
  FileSystem fs,
  String path, {
  bool dryRun = false,
  Set<String>? dropTypes,
  Set<String>? keepLatestTypes,
}) async {
  final drops = dropTypes ?? repairDropCustomTypes;
  final keepLatest = keepLatestTypes ?? repairKeepLatestCustomTypes;
  final (:ranged, :renamable) = _repairIoSurface(fs);
  final bytesBefore = switch (await fs.fileInfo(path)) {
    Err<FileInfo, FileError>(:final error) => throw SessionRepairException(
      'cannot stat session file $path: ${error.message}',
      code: error.code == FileErrorCode.notFound
          ? SessionRepairErrorCode.notFound
          : SessionRepairErrorCode.unknown,
    ),
    Ok<FileInfo, FileError>(:final value) => value.size,
  };

  // Rotated segment siblings (gh-1077: `<file>.part-NN` holds the records
  // rotated out of the primary). Repair rewrites ONLY the primary — the
  // count goes into the report so the bytesBefore/bytesAfter line cannot
  // overstate the on-disk reduction. A listing hiccup must not fail the
  // repair: the note degrades to "parts unknown".
  final untouchedSegments = await _countPartSiblings(fs, path);

  // Pass 1: classify every line by byte span. Nothing is decoded whole —
  // a 12 GiB file scans in bounded chunks.
  final scan = _RepairLedgerScan(path, drops, keepLatest);
  await SessionLineScanner(
    fs: fs,
    path: path,
  ).scan(scan.handleLine, fileSize: bytesBefore);

  // The LATEST snapshot of each keep-latest type joins the kept spans, in
  // file position order — one record each.
  final keptSpans = scan.finishSpans();
  final recordsKept = scan.keptRecords + scan.latestByType.length;
  // gh-1590: the dry run reports the size the rewrite would give — the
  // exact byte sum of the spans pass 2 would stream, so `--dry-run` and
  // the real pass agree on the same fixture. A gh-2178 line rewrite
  // contributes replacement − original (the key can sit INSIDE a merged
  // span — see [_RepairLedgerScan.lineRewrites]).
  final projectedBytesAfter = [...scan.headerSpan, ...keptSpans].fold<int>(0, (
    sum,
    span,
  ) {
    final (spanStart, spanEnd) = span;
    final rewrite = scan.lineRewrites[spanStart];
    if (rewrite != null && spanEnd - spanStart == rewrite.originalBytes) {
      return sum + utf8.encode(rewrite.replacement).length;
    }
    return sum + (spanEnd - spanStart) + _rewriteDelta(scan, span);
  });

  if (dryRun) {
    return SessionRepairReport(
      path: path,
      recordsRead: scan.recordsRead,
      recordsKept: recordsKept,
      droppedByType: scan.droppedByType,
      droppedBytesByType: scan.droppedBytesByType,
      keptLatestByType: scan.keptLatestByType,
      bytesBefore: bytesBefore,
      bytesAfter: projectedBytesAfter,
      backupPath: '$path.bak',
      dryRun: true,
      untouchedSegments: untouchedSegments,
      malformedRecords: scan.malformedRecords,
      malformedTotal: scan.malformedTotal,
    );
  }

  // Pass 2 streams the kept spans into a temp file, then swaps
  // atomically. A gh-2178 line rewrite streams its fixed form instead of
  // the original bytes — spliced per line, since a rewrite key can sit
  // INSIDE a merged span (never replacing the whole run).
  final bytesAfter = await _writeRepairedAndSwap(
    fs,
    ranged,
    renamable,
    path,
    scan.headerSpan.followedBy(keptSpans),
    scan.lineRewrites,
  );
  return SessionRepairReport(
    path: path,
    recordsRead: scan.recordsRead,
    recordsKept: recordsKept,
    droppedByType: scan.droppedByType,
    droppedBytesByType: scan.droppedBytesByType,
    keptLatestByType: scan.keptLatestByType,
    bytesBefore: bytesBefore,
    bytesAfter: bytesAfter,
    backupPath: '$path.bak',
    dryRun: false,
    untouchedSegments: untouchedSegments,
    malformedRecords: scan.malformedRecords,
    malformedTotal: scan.malformedTotal,
    malformedRepaired: scan.malformedTotal,
  );
}

/// The repair IO surface: a [RangedReadFileSystem] (bounded streaming)
/// plus a [RenamableFileSystem] (atomic swap). Anything else fails with
/// [SessionRepairErrorCode.unsupported] rather than half-applying.
RangedRenamable _repairIoSurface(FileSystem fs) {
  final Object maybeRanged = fs;
  final Object maybeRenamable = fs;
  final ranged = maybeRanged is RangedReadFileSystem ? maybeRanged : null;
  final renamable = maybeRenamable is RenamableFileSystem
      ? maybeRenamable
      : null;
  if (ranged == null || renamable == null) {
    throw SessionRepairException(
      'session repair needs byte-range reads and an atomic rename; this '
      'filesystem supports neither — copy the file to a local filesystem '
      'and repair it there',
      code: SessionRepairErrorCode.unsupported,
    );
  }
  return (ranged: ranged, renamable: renamable);
}

/// The byte delta the gh-2178 line fixes inside [span] contribute to the
/// dry-run projection (replacement − original, summed per fix).
int _rewriteDelta(_RepairLedgerScan scan, IntIntPair span) {
  final (spanStart, spanEnd) = span;
  var delta = 0;
  scan.lineRewrites.forEach((start, rewrite) {
    if (start >= spanStart && start < spanEnd) {
      delta += utf8.encode(rewrite.replacement).length - rewrite.originalBytes;
    }
  });
  return delta;
}

/// Mutable accumulator for the repair pass-1 line scan: classifies each
/// line's byte span (full drop / keep-latest supersede / keep verbatim),
/// counts kept records per LINE (never per merged span — contiguous runs
/// coalesce into one span, which made the old report say "1 kept" for 10
/// surviving records), and remembers the latest keep-latest span per
/// type. Extracted from [repairSessionLedgers] so the pass stays under
/// the CRAP ratchet.
///
/// gh-2178 scan mode: the same walk ALSO finds the malformed-timestamp
/// records (cheap top-level gate first, full decode only to confirm a
/// finding) and fixes them in place on the real pass — the surviving
/// line is rewritten with a valid timestamp, everything around it
/// byte-verbatim.
final class _RepairLedgerScan {
  _RepairLedgerScan(this._path, this._drops, this._keepLatest);

  final String _path;
  final Set<String> _drops;
  final Set<String> _keepLatest;

  /// Byte span of the (validated) header line.
  final headerSpan = <(int, int)>[];

  /// Merged byte spans of the surviving non-ledger lines, in file order.
  final keptSpans = <(int, int)>[];

  /// The LATEST span per keep-latest custom type.
  final latestByType = <String, (int, int)>{};

  /// Dropped records per custom type — full ledger drops AND superseded
  /// registry snapshots.
  final droppedByType = <String, int>{};

  /// Dropped bytes per custom type (gh-1590) — [droppedByType] weighted
  /// by the line's byte span, newline included.
  final droppedBytesByType = <String, int>{};

  /// Latest snapshots KEPT per superseding registry type.
  final keptLatestByType = <String, int>{};

  /// gh-2178 scan mode: surviving lines whose timestamp degraded — span
  /// start → the fix (replacement + original byte length). The real pass
  /// streams the replacement instead of the original bytes; a dry run
  /// only weighs the delta. NOTE: kept spans merge contiguous runs, so a
  /// rewrite key can sit INSIDE a merged span — pass 2 splices by line,
  /// it never replaces the whole run.
  final lineRewrites = <int, _RepairLineRewrite>{};

  /// The malformed-timestamp findings, capped at
  /// [SessionRepairReport.malformedReportCap] individually.
  final malformedRecords = <QuarantinedRecord>[];

  /// Total malformed-timestamp records found (the individual list is
  /// capped).
  var malformedTotal = 0;

  /// Total non-blank lines below the header.
  var recordsRead = 0;

  /// Records kept, counted per LINE — never derived from keptSpans.length.
  var keptRecords = 0;

  /// 1-based physical line number of the line the callback is looking at
  /// (blanks included — the same convention the streamed session open
  /// uses), so findings report the REAL file line even across blanks.
  var lineNumber = 0;

  var _first = true;

  /// One scanned line: header sniff (first non-blank line), blank skip,
  /// ledger classification. Tearing is impossible here — spans are
  /// recorded, not decoded.
  Future<void> handleLine(SessionScannedLine line) async {
    lineNumber++;
    if (_first) {
      _first = false;
      // Repair refuses to produce an unopenable file: line 1 must parse
      // as a session header. A torn creation-write otherwise survives
      // "repair" byte-identically broken and the next open fails the
      // same way — exactly when the user reached for repair.
      _ensureRepairableHeader(line.text, _path);
      headerSpan.add((line.start, line.end));
      return;
    }
    if (line.text.trim().isEmpty) return;
    recordsRead++;
    final customType = _sniffCustomType(line.text);
    final span = (line.start, line.end);
    if (customType != null && _drops.contains(customType)) {
      droppedByType[customType] = (droppedByType[customType] ?? 0) + 1;
      _dropBytes(customType, span);
      return;
    }
    if (customType != null && _keepLatest.contains(customType)) {
      if (latestByType.containsKey(customType)) {
        droppedByType[customType] = (droppedByType[customType] ?? 0) + 1;
        _dropBytes(customType, span);
      } else {
        keptLatestByType[customType] = 1;
        // The SURVIVING snapshot only: a superseded line drops in this
        // same pass, so it is not a finding of the repaired file.
        _scanForMalformedTimestamp(line);
      }
      latestByType[customType] = span;
      return;
    }
    keptRecords++;
    _appendSpan(keptSpans, span);
    _scanForMalformedTimestamp(line);
  }

  /// The gh-2178 scan-mode check for one surviving line: a record whose
  /// timestamp degraded is a finding — reported (bounded list + total
  /// count) and fixed in place (the replacement line rides
  /// [lineRewrites]). The cheap top-level gate short-circuits every
  /// well-formed line before any decode.
  void _scanForMalformedTimestamp(SessionScannedLine line) {
    final finding = quarantineFindingForLine(
      line.text,
      filePath: _path,
      lineNumber: lineNumber,
    );
    if (finding == null) return;
    malformedTotal++;
    if (malformedRecords.length < SessionRepairReport.malformedReportCap) {
      malformedRecords.add(finding);
    }
    final fixed = quarantineFixedLine(line.text);
    if (fixed != null) {
      lineRewrites[line.start] = _RepairLineRewrite(
        originalBytes: line.byteLength,
        replacement: '$fixed\n',
      );
    }
  }

  /// Accounts [span]'s bytes under [type] — the report's reclaimed-bytes
  /// per-type line (gh-1590).
  void _dropBytes(String type, IntIntPair span) {
    final (spanStart, spanEnd) = span;
    droppedBytesByType[type] =
        (droppedBytesByType[type] ?? 0) + spanEnd - spanStart;
  }

  /// The write-side span list: the kept spans with the latest
  /// keep-latest snapshots joined in file position order.
  List<IntIntPair> finishSpans() {
    final spans = [...keptSpans, ...latestByType.values]
      ..sort((a, b) {
        final (aStart, _) = a;
        final (bStart, _) = b;
        return aStart.compareTo(bStart);
      });
    return spans;
  }
}

/// One gh-2178 in-place line fix recorded by the scan: the replacement
/// text (newline-terminated) plus the original line's byte length it
/// stands in for (the dry-run projection weighs the delta, and pass 2
/// may need to splice it into a merged span).
final class _RepairLineRewrite {
  const _RepairLineRewrite({
    required this.originalBytes,
    required this.replacement,
  });

  /// The original line's own byte length, newline included.
  final int originalBytes;

  /// The fixed line, trailing newline included.
  final String replacement;
}

/// Pass 2 of a repair: streams [spans] from the original into a temp
/// file, rotates any existing `<path>.bak` to `.bak1` (repair is exactly
/// the operation users run twice — silently replacing the previous
/// `.bak` would destroy the first repair's pristine original), then
/// swaps the temp file into [path] atomically. Any failure rolls the
/// original back — never leave the session missing. Line fixes from the
/// gh-2178 scan ride [lineRewrites]. Returns the repaired file's size.
Future<int> _writeRepairedAndSwap(
  FileSystem fs,
  RangedReadFileSystem ranged,
  RenamableFileSystem renamable,
  String path,
  Iterable<IntIntPair> spans, [
  Map<int, _RepairLineRewrite> lineRewrites = const {},
]) async {
  final tempPath = '$path.repairing';
  await _writeSpansToTemp(fs, ranged, path, tempPath, spans, lineRewrites);
  // An existing backup is rotated to `.bak1` first.
  final backupPath = '$path.bak';
  final backupExists = await fs.exists(backupPath);
  final backupWasThere = backupExists.valueOrNull;
  if (backupWasThere == null) {
    await fs.remove(tempPath, force: true);
    throw SessionRepairException(
      'cannot check for an existing backup at $backupPath: '
      '${backupExists.errorOrNull?.message}',
      code: SessionRepairErrorCode.unknown,
    );
  }
  if (backupWasThere) {
    final rotated = await renamable.renamePath(backupPath, '$path.bak1');
    if (rotated case Err<void, FileError>(:final error)) {
      await fs.remove(tempPath, force: true);
      throw SessionRepairException(
        'cannot rotate the previous backup $backupPath to $path.bak1: '
        '${error.message}',
        code: SessionRepairErrorCode.unknown,
      );
    }
  }
  final backup = await renamable.renamePath(path, backupPath);
  if (backup case Err<void, FileError>(:final error)) {
    await fs.remove(tempPath, force: true);
    throw SessionRepairException(
      'cannot back up $path to $backupPath: ${error.message}',
      code: SessionRepairErrorCode.unknown,
    );
  }
  final swap = await renamable.renamePath(tempPath, path);
  if (swap case Err<void, FileError>(:final error)) {
    // Roll the original back — never leave the session missing.
    await renamable.renamePath(backupPath, path);
    throw SessionRepairException(
      'cannot move the repaired file into place at $path: '
      '${error.message}',
      code: SessionRepairErrorCode.unknown,
    );
  }
  final afterStat = await fs.fileInfo(path);
  return afterStat.valueOrNull?.size ?? 0;
}

/// Streams every span of [spans] from [path] into the empty file at
/// [tempPath]; removes the temp file and throws on the first read or
/// write failure. A span keyed in [lineRewrites] (gh-2178) writes its
/// replacement text (already newline-terminated) instead of the original
/// bytes.
Future<void> _writeSpansToTemp(
  FileSystem fs,
  RangedReadFileSystem ranged,
  String path,
  String tempPath,
  Iterable<IntIntPair> spans, [
  Map<int, _RepairLineRewrite> lineRewrites = const {},
]) async {
  var write = await fs.writeFile(tempPath, '');
  for (final span in spans) {
    final text = await _spanTextToWrite(
      fs,
      ranged,
      path,
      tempPath,
      span,
      lineRewrites,
    );
    write = await fs.appendFile(tempPath, text);
    if (write is Err<void, FileError>) {
      final error = write.error;
      await fs.remove(tempPath, force: true);
      throw SessionRepairException(
        'write failed during repair of $path: ${error.message}',
        code: SessionRepairErrorCode.unknown,
      );
    }
  }
}

/// The text one span contributes to the repaired file: its original
/// bytes, with any gh-2178 line fix inside it spliced per LINE (a
/// rewrite key can sit inside a merged span — the run around it must
/// survive byte-verbatim). Throws [SessionRepairException] when the
/// range read fails (the caller removes the temp file).
Future<String> _spanTextToWrite(
  FileSystem fs,
  RangedReadFileSystem ranged,
  String path,
  String tempPath,
  IntIntPair span,
  Map<int, _RepairLineRewrite> lineRewrites,
) async {
  final (spanStart, spanEnd) = span;
  final List<int> keys;
  if (lineRewrites.isEmpty) {
    keys = const [];
  } else {
    keys =
        lineRewrites.keys
            .where((start) => start >= spanStart && start < spanEnd)
            .toList()
          ..sort();
  }
  final raw = await ranged.readRange(path, spanStart, spanEnd);
  final bytes = raw.valueOrNull;
  if (bytes == null) {
    await fs.remove(tempPath, force: true);
    throw SessionRepairException(
      'read failed during repair of $path: ${raw.errorOrNull?.message}',
      code: SessionRepairErrorCode.unknown,
    );
  }
  if (keys.isEmpty) return utf8.decode(bytes, allowMalformed: true);
  // Splice the fixes into the span BYTE STREAM line by line: bytes
  // before the first fix, each fix, the original bytes between fixes,
  // the tail. Every offset here stays in BYTE space — [keys] are
  // scanner byte offsets (SessionScannedLine.start) and the original
  // line's extent is the same 0x0A byte split the scanner used; the
  // decoded string is built only for output, never indexed by them
  // (gh-2178 review: byte offsets used as UTF-16 string offsets cut
  // mid-record whenever multi-byte content preceded the fix line in
  // the merged span).
  final out = BytesBuilder(copy: false);
  var cursor = 0; // byte offset within the span
  for (final key in keys) {
    final lineStart = key - spanStart;
    out.add(Uint8List.sublistView(bytes, cursor, lineStart));
    out.add(utf8.encode(lineRewrites[key]!.replacement));
    // Advance past the ORIGINAL line (its newline included) — the same
    // 0x0A byte split the scanner used to find it.
    final lineEnd = bytes.indexOf(0x0A, lineStart);
    cursor = lineEnd < 0 ? bytes.length : lineEnd + 1;
  }
  out.add(Uint8List.sublistView(bytes, cursor));
  return utf8.decode(out.takeBytes(), allowMalformed: true);
}

void _ensureRepairableHeader(String line, String path) {
  Object? decoded;
  if (line.length <= 16384) {
    try {
      decoded = jsonDecode(line);
    } on Object {
      decoded = null;
    }
  }
  if (decoded is! Map<String, dynamic> || decoded['type'] != 'session') {
    throw SessionRepairException(
      'first line of $path is not a valid session header — repair would '
      'produce an unopenable file',
      code: SessionRepairErrorCode.unknown,
    );
  }
}

/// Counts the rotated `<file>.part-NN` siblings next to [path] (gh-1077
/// segment rotation) — repair rewrites only the primary, and the report
/// must not let the bytesBefore/bytesAfter delta imply a full cleanup
/// while the parts keep their ledger records. Zero when the listing
/// fails (the note degrades silently rather than failing the repair).
Future<int> _countPartSiblings(FileSystem fs, String path) async {
  final slash = path.lastIndexOf('/');
  if (slash < 0) return 0;
  final dir = path.substring(0, slash);
  if (dir.isEmpty) return 0;
  final base = path.substring(slash + 1);
  final listed = await fs.listDir(dir);
  final entries = listed.valueOrNull;
  if (entries == null) return 0;
  var count = 0;
  for (final entry in entries) {
    if (entry.kind != FileKind.file) continue;
    final name = entry.name;
    if (name.startsWith('$base.part-') &&
        int.tryParse(name.substring('$base.part-'.length)) != null) {
      count++;
    }
  }
  return count;
}

void _appendSpan(List<IntIntPair> spans, IntIntPair span) {
  final (spanStart, spanEnd) = span;
  if (spans.isNotEmpty) {
    final (lastStart, lastEnd) = spans.last;
    if (lastEnd == spanStart) {
      spans.removeLast();
      spans.add((lastStart, spanEnd));
      return;
    }
  }
  spans.add(span);
}
