/// `fa session slim` — one-shot opt-in image externalization for EXISTING
/// session ledgers (issue #2509).
///
/// New writes slim by default (the append path externalizes into the
/// image registry); this pass rewrites an OLD ledger's inline base64
/// image payloads into content-addressed `imageRef` blocks + registry
/// blobs, in place, with the original preserved at `<path>.bak` (an
/// existing backup rotates to `.bak1`).
///
/// Append-only integrity is untouched: the rewrite is a one-shot,
/// opt-in, offline maintenance pass (a live-session presence guard sits
/// in the CLI command), never a lazy on-load rewrite. Every line the
/// pass does not recognize rides byte-verbatim (the same
/// allowMalformed-decode convention the repair engine uses); only
/// `image` blocks inside a message's content list are replaced. The
/// pass VERIFIES before it swaps: the per-offset record-id map of pass 1
/// must equal pass 2's and the record count must match — any mismatch
/// aborts, removes the temp, and leaves the original in place (so a
/// concurrent mutation between the scans can never reach the live
/// ledger). Requires a [RangedReadFileSystem] (bounded streaming — a
/// 7.4 GiB ledger never materializes) and a [RenamableFileSystem]
/// (atomic swap) — anything else fails named rather than
/// half-applying.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'env/execution_env.dart';
import 'session/session_images.dart';
import 'session_line_scanner.dart';
import 'types.dart';

/// Failure modes of [slimSessionImages].
enum SessionSlimErrorCode { notFound, unsupported, integrity, unknown }

/// The named slim failure.
final class SessionSlimException implements Exception {
  SessionSlimException(this.message, {required this.code});

  final String message;
  final SessionSlimErrorCode code;

  @override
  String toString() => 'SessionSlimException($code): $message';
}

/// What one slim pass did.
final class SessionSlimReport {
  SessionSlimReport({
    required this.path,
    required this.bytesBefore,
    required this.bytesAfter,
    required this.recordsRead,
    required this.imagesExternalized,
    required this.blobsWritten,
    required this.dedupHits,
    required this.recordIdsChanged,
    required this.backupPath,
    required this.dryRun,
    required this.untouchedSegments,
  });

  final String path;
  final int bytesBefore;
  final int bytesAfter;

  /// Record lines read in the scan (the header line excluded).
  final int recordsRead;
  final int imagesExternalized;
  final int blobsWritten;
  final int dedupHits;
  final bool recordIdsChanged;
  final String backupPath;
  final bool dryRun;
  final int untouchedSegments;

  /// The host-facing summary lines (one fact per line).
  List<String> summaryLines() {
    final saved = bytesBefore - bytesAfter;
    final percent = bytesBefore == 0 ? 0 : (saved * 100 / bytesBefore).round();
    return [
      'session slim: $path',
      'size: ${formatSlimBytes(bytesBefore)} → '
          '${formatSlimBytes(bytesAfter)} (saved $percent%)',
      'records: $recordsRead (ids ${recordIdsChanged ? 'CHANGED' : 'unchanged'})',
      'images externalized: $imagesExternalized '
          '(blobs written: $blobsWritten, deduped: $dedupHits)',
      if (untouchedSegments > 0)
        'rotated segments not touched: $untouchedSegments '
            '(re-run slim per `.part-NN` file to externalize them)',
      if (dryRun)
        'dry run: nothing written. Re-run without --dry-run to apply.'
      else
        'original kept at $backupPath',
    ];
  }
}

/// Human-readable byte size for slim summaries.
String formatSlimBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
}

/// Externalizes every inline base64 image of the session JSONL at [path]
/// into the registry beside it. See the library doc for the guarantees.
Future<SessionSlimReport> slimSessionImages(
  FileSystem fs,
  String path, {
  bool dryRun = false,
}) async {
  final renamable = _renamableOrThrow(fs);
  final bytesBefore = await _statOrThrow(fs, path);
  final dir = sessionImageRegistryDir(path);

  // Pass 1 (projection): stream the file, build replacement lines for
  // the image-bearing ones, and record the per-offset id of EVERY record
  // line — the map pass 2 is verified against (review round 1: a
  // self-referential comparison verifies nothing). Blobs write here
  // (before the swap) so a crash leaves the original intact plus inert
  // orphan blobs — never a dangler.
  final projection = _SlimProjection(fs: fs, dir: dir, dryRun: dryRun);
  await SessionLineScanner(
    fs: fs,
    path: path,
  ).scan(projection.handleLine, fileSize: bytesBefore);

  if (dryRun) {
    return projection.dryRunReport(
      path,
      bytesBefore,
      backupPath: '$path.bak',
      untouchedSegments: await _countPartSiblings(fs, path),
    );
  }

  // Pass 2 (rewrite): the temp is REMOVED first — an interrupted earlier
  // run's partial `.slimming` file must never append into the fresh
  // rewrite (review round 1, stale-temp finding). Every image line is
  // re-externalized from the PASS-2 bytes (never pass-1 text over
  // mutated content), every line's id lands in the verification map.
  final tempPath = '$path.slimming';
  await fs.remove(tempPath, force: true);
  final rewrite = _SlimRewrite(fs: fs, dir: dir, tempPath: tempPath);
  await SessionLineScanner(
    fs: fs,
    path: path,
  ).scan(rewrite.handleLine, fileSize: bytesBefore);

  // The integrity gate: identical record count and identical per-offset
  // ids across the two scans — a concurrent mutation can never reach the
  // live ledger. A mismatch drops the temp and keeps the original.
  final idsMoved =
      !mapsEqual(projection.ids, rewrite.ids) ||
      projection.recordsRead != rewrite.writtenRecords;
  if (idsMoved) {
    await fs.remove(tempPath, force: true);
    throw SessionSlimException(
      'record ids changed during slim of $path — aborting',
      code: SessionSlimErrorCode.integrity,
    );
  }
  final backupPath = await _swapWithBackup(fs, renamable, path, tempPath);
  final afterStat = await fs.fileInfo(path);

  return SessionSlimReport(
    path: path,
    bytesBefore: bytesBefore,
    bytesAfter: afterStat.valueOrNull?.size ?? projection.projectedBytes,
    recordsRead: projection.recordsRead,
    imagesExternalized: projection.imagesExternalized,
    blobsWritten: projection.blobsWritten,
    dedupHits: projection.dedupHits,
    recordIdsChanged: idsMoved,
    backupPath: backupPath,
    dryRun: false,
    untouchedSegments: await _countPartSiblings(fs, path),
  );
}

/// The [RenamableFileSystem] capability, or a named refusal — the swap
/// must never half-apply.
RenamableFileSystem _renamableOrThrow(FileSystem fs) =>
    fs is RenamableFileSystem && fs is RangedReadFileSystem
    ? fs as RenamableFileSystem
    : throw _unsupportedSlimFs();

SessionSlimException _unsupportedSlimFs() => SessionSlimException(
  'session slim needs byte-range reads and an atomic rename; this '
  'filesystem supports neither — copy the file to a local filesystem '
  'and slim it there',
  code: SessionSlimErrorCode.unsupported,
);

/// The size of [path], or a named not-found refusal.
Future<int> _statOrThrow(FileSystem fs, String path) async {
  final stat = await fs.fileInfo(path);
  if (stat.valueOrNull == null) {
    throw SessionSlimException(
      'no such session file: $path',
      code: SessionSlimErrorCode.notFound,
    );
  }
  return stat.valueOrNull!.size;
}

/// Pass-1 accumulator: classifies every line, externalizes image-bearing
/// ones (blobs write here), and maps every record line's offset → id.
final class _SlimProjection {
  _SlimProjection({required this.fs, required this.dir, required this.dryRun});

  final FileSystem fs;
  final String dir;
  final bool dryRun;
  final replacements = <int, _SlimmedLine>{};
  final ids = <int, String>{};
  var recordsRead = 0;
  var imagesExternalized = 0;
  var blobsWritten = 0;
  var dedupHits = 0;
  var projectedBytes = 0;
  var _firstLine = true;

  Future<void> handleLine(SessionScannedLine line) async {
    if (_firstLine) {
      _firstLine = false;
      projectedBytes += line.byteLength;
      return;
    }
    recordsRead++;
    final lineId = _extractRecordId(line.text);
    if (lineId != null) ids[line.start] = lineId;
    if (!line.text.contains('"type":"image"')) {
      projectedBytes += line.byteLength;
      return;
    }
    final slimmed = await _externalizeLine(
      line.text,
      fs: fs,
      dir: dir,
      dryRun: dryRun,
    );
    if (slimmed == null) {
      projectedBytes += line.byteLength;
      return;
    }
    imagesExternalized += slimmed.images;
    blobsWritten += slimmed.blobs;
    dedupHits += slimmed.dedups;
    replacements[line.start] = slimmed;
    projectedBytes += utf8.encode(slimmed.line).length + 1;
  }

  /// The dry-run report: nothing was written, so the numbers are the
  /// projection itself.
  SessionSlimReport dryRunReport(
    String path,
    int bytesBefore, {
    required String backupPath,
    required int untouchedSegments,
  }) => SessionSlimReport(
    path: path,
    bytesBefore: bytesBefore,
    bytesAfter: projectedBytes,
    recordsRead: recordsRead,
    imagesExternalized: imagesExternalized,
    blobsWritten: 0,
    dedupHits: 0,
    recordIdsChanged: false,
    backupPath: backupPath,
    dryRun: true,
    untouchedSegments: untouchedSegments,
  );
}

/// Pass-2 accumulator: streams the file into the temp, re-externalizing
/// image lines from the PASS-2 bytes and mapping every record line's
/// offset → id for the integrity gate.
final class _SlimRewrite {
  _SlimRewrite({required this.fs, required this.dir, required this.tempPath});

  final FileSystem fs;
  final String dir;
  final String tempPath;
  final ids = <int, String>{};
  var writtenRecords = 0;
  var _firstLine = true;

  Future<void> handleLine(SessionScannedLine line) async {
    if (_firstLine) {
      _firstLine = false;
      await _appendOrThrow(fs, tempPath, '${line.text}\n');
      return;
    }
    writtenRecords++;
    final lineId = _extractRecordId(line.text);
    if (lineId != null) ids[line.start] = lineId;
    if (!line.text.contains('"type":"image"')) {
      await _appendOrThrow(fs, tempPath, '${line.text}\n');
      return;
    }
    final slimmed = await _externalizeLine(line.text, fs: fs, dir: dir);
    if (slimmed == null) {
      await _appendOrThrow(fs, tempPath, '${line.text}\n');
      return;
    }
    await _appendOrThrow(fs, tempPath, '${slimmed.line}\n');
  }
}

/// The record id of a scanned line, extracted from the canonical writer
/// order (`"id":"…"` follows the type field) — the same extraction in
/// both passes, so the id maps compare like for like. Null for lines
/// without an id (the header, foreign garbage): absent on both sides
/// compares equal.
final RegExp _recordIdPattern = RegExp(r'"id":"([^"]*)"');

String? _extractRecordId(String line) => _recordIdPattern.firstMatch(line)?[1];

bool mapsEqual(Map<int, String> a, Map<int, String> b) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

/// One rewritten line: the replacement text, its record id, and the blob
/// accounting.
final class _SlimmedLine {
  _SlimmedLine({
    required this.line,
    required this.id,
    required this.images,
    required this.blobs,
    required this.dedups,
  });

  final String line;
  final String id;
  final int images;
  final int blobs;
  final int dedups;
}

/// The rewritten [line], or null when it carries no externalizable
/// inline image (a ref-only or non-message line rides verbatim). Blob
/// dedup counts into the result; a registry write failure keeps the line
/// inline (the slim pass must never make a ledger UNREADABLE). With
/// [dryRun] the registry is only probed — never written.
Future<_SlimmedLine?> _externalizeLine(
  String line, {
  required FileSystem fs,
  required String dir,
  bool dryRun = false,
}) async {
  Object? parsed;
  try {
    parsed = jsonDecode(line);
  } on Object {
    return null; // torn/foreign line rides verbatim
  }
  if (parsed is! Map<String, dynamic>) return null;
  final id = parsed['id'];
  if (id is! String) return null;
  final blocks = inlineImageBlocksOf(parsed);
  if (blocks.isEmpty) return null;

  var images = 0;
  var blobs = 0;
  var dedups = 0;
  var changed = false;
  for (final block in blocks) {
    final data = block['data'] as String;
    if (data.startsWith(imageRefUriScheme)) continue;
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      continue;
    }
    final sha = sessionImageSha(bytes);
    final blobPath = sessionImageBlobPath(dir, sha);
    if (await blobHoldsBytes(fs, blobPath, bytes)) {
      dedups++;
    } else if (dryRun) {
      // Registry only probed, never written: the line still counts as
      // externalizable so the projection reports the real reduction.
    } else if (await writeBlobBytes(fs, blobPath, bytes)) {
      blobs++;
    } else {
      continue; // registry write failed — keep this line inline
    }
    block
      ..remove('data')
      ..['type'] = 'imageRef'
      ..['sha'] = sha
      ..['bytes'] = bytes.length;
    images++;
    changed = true;
  }
  if (!changed) return null;
  return _SlimmedLine(
    line: jsonEncode(parsed),
    id: id,
    images: images,
    blobs: blobs,
    dedups: dedups,
  );
}

Future<void> _appendOrThrow(FileSystem fs, String path, String text) async {
  final write = await fs.appendFile(path, text);
  if (write is Err<void, FileError>) {
    await fs.remove(path, force: true);
    throw SessionSlimException(
      'write failed during slim of $path: ${write.error.message}',
      code: SessionSlimErrorCode.unknown,
    );
  }
}

/// The backup-rotate + atomic swap, mirroring the repair engine: the
/// original renames to `<path>.bak` (an existing backup rotates to
/// `.bak1`), the slimmed temp takes the original's place. A failed swap
/// rolls the original back.
Future<String> _swapWithBackup(
  FileSystem fs,
  RenamableFileSystem renamable,
  String path,
  String tempPath,
) async {
  final backupPath = '$path.bak';
  final backupExists = await fs.exists(backupPath);
  if (backupExists.valueOrNull == true) {
    final rotated = await renamable.renamePath(backupPath, '$path.bak1');
    if (rotated case Err<void, FileError>(:final error)) {
      await fs.remove(tempPath, force: true);
      throw SessionSlimException(
        'cannot rotate the previous backup $backupPath to $path.bak1: '
        '${error.message}',
        code: SessionSlimErrorCode.unknown,
      );
    }
  }
  final backup = await renamable.renamePath(path, backupPath);
  if (backup case Err<void, FileError>(:final error)) {
    await fs.remove(tempPath, force: true);
    throw SessionSlimException(
      'cannot back up $path to $backupPath: ${error.message}',
      code: SessionSlimErrorCode.unknown,
    );
  }
  final swap = await renamable.renamePath(tempPath, path);
  if (swap case Err<void, FileError>(:final error)) {
    // Roll the original back and drop the temp — a leftover `.slimming`
    // file must never survive to poison a later run (review round 1).
    await renamable.renamePath(backupPath, path);
    await fs.remove(tempPath, force: true);
    throw SessionSlimException(
      'cannot move the slimmed file into place at $path: ${error.message}',
      code: SessionSlimErrorCode.unknown,
    );
  }
  return backupPath;
}

/// The `<path>.part-NN` rotated segment siblings this pass does NOT
/// touch (the count guards the size line from overstating the win).
Future<int> _countPartSiblings(FileSystem fs, String path) async {
  final slash = path.lastIndexOf('/');
  final dir = slash <= 0 ? '.' : path.substring(0, slash);
  final name = slash <= 0 ? path : path.substring(slash + 1);
  final pattern = RegExp('^${RegExp.escape(name)}\\.part-\\d+\$');
  final listing = await fs.listDir(dir);
  final entries = listing.valueOrNull;
  if (entries == null) return 0;
  return entries.where((entry) => pattern.hasMatch(entry.name)).length;
}
