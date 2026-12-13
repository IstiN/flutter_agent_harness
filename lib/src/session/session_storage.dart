/// Session storage: the append-only JSONL file backing a session tree,
/// behind the [FileSystem] abstraction.
///
/// Ported from pi-mono `packages/agent/src/harness/session/jsonl-storage.ts`
/// (`JsonlSessionStorage`, `loadJsonlSessionMetadata`). The storage keeps an
/// in-memory index of records loaded from the file; every mutation appends
/// one JSON line first and only then updates the index, so the file is
/// always the source of truth.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

import '../env/execution_env.dart';
import '../env/session_parse_executor.dart';
import '../exceptions.dart';
import '../session_io_retry.dart';
import '../session_line_scanner.dart';
import 'record_quarantine.dart';
import 'session_images.dart';
import 'session_io_health.dart';
import 'session_record.dart';
import 'uuid.dart';

typedef AppendSpanPair = (int, int);
typedef PartsMaxSeq = ({List<String> parts, int maxSeq});
typedef LeafIdHealed = ({String? leafId, int healed});
typedef TornDuplicatesRewriteMs = ({int torn, int duplicates, int rewriteMs});

/// Hard backstop for the full open (gh-1073): a session file larger than
/// this refuses to load whole — the open throws a [SessionErrorCode.
/// tooLarge] [SessionException] naming the windowed resume and
/// `fa session repair` rescue paths instead of exhausting the heap on a
/// multi-GiB read. Range-capable filesystems still stream the file in
/// bounded chunks below the bound; the bound exists so no caller is ever
/// one bad session away from an OOM kill.
const int defaultMaxFullOpenBytes = 2 << 30;

/// Human-readable byte count for the backstop error (GiB/MB granularity).
String formatSessionBytes(int bytes) {
  if (bytes >= (1 << 30)) {
    return '${(bytes / (1 << 30)).toStringAsFixed(1)} GiB';
  }
  if (bytes >= (1 << 20)) {
    return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
  }
  return '$bytes bytes';
}

/// Appends the byte span `(start, end)` to a sorted, disjoint span list,
/// merging into the tail when contiguous (the streamed scan yields lines
/// in file order, so good lines coalesce into one span per run).
void _appendSpan(List<AppendSpanPair> spans, AppendSpanPair span) {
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

/// Metadata describing a stored session.
///
/// Ported from pi's `SessionMetadata` / `JsonlSessionMetadata`.
final class SessionMetadata {
  /// Creates [SessionMetadata].
  const SessionMetadata({
    required this.id,
    required this.createdAt,
    required this.cwd,
    required this.path,
    this.lastUpdatedAt,
    this.lastMessageAt,
    this.parentSessionPath,
    this.metadata,
    this.sizeBytes,
  });

  /// Unique session id.
  final String id;

  /// When the session was created (from the header).
  final DateTime createdAt;

  /// Working directory the session belongs to.
  final String cwd;

  /// Path of the JSONL file in the environment's filesystem.
  final String path;

  /// When the session file was last modified, if known.
  ///
  /// Populated from the filesystem when sessions are listed; it lets the UI
  /// sort and display by latest activity rather than creation time.
  final DateTime? lastUpdatedAt;

  /// Timestamp of the newest user/assistant message, if one was found by
  /// the bounded listing scan. Unlike [lastUpdatedAt] this never moves on
  /// open, hydration, session_start or tool/ledger writes.
  final DateTime? lastMessageAt;

  /// Path of the session this one was forked from, if any.
  final String? parentSessionPath;

  /// Free-form application metadata from the header.
  final Map<String, dynamic>? metadata;

  /// Size of the session file in bytes, when known from the filesystem.
  ///
  /// Lets hosts skip or refuse to load pathological sessions (hundreds of
  /// MB) without reading them — loading one monopolizes the Dart heap and
  /// sends the VM into a permanent GC storm.
  final int? sizeBytes;
}

/// The storage contract behind a [Session] tree.
///
/// Ported from pi's `SessionStorage` interface. All operations are async so
/// implementations can hit a real filesystem; failures surface as
/// [SessionException].
abstract interface class SessionStorage {
  /// Returns the session metadata (from the file header).
  Future<SessionMetadata> getMetadata();

  /// Returns the id of the active leaf record, or `null` at the tree root.
  Future<String?> getLeafId();

  /// Persists a leaf record that moves the active leaf to [leafId].
  Future<void> setLeafId(String? leafId);

  /// Generates a record id that is unique within this storage.
  Future<String> createEntryId();

  /// Appends [record] to the file and the in-memory index.
  Future<void> appendEntry(SessionRecord record);

  /// Looks up a record by id.
  Future<SessionRecord?> getEntry(String id);

  /// Returns all records of the given [type], in file order.
  Future<List<SessionRecord>> findEntries(String type);

  /// Returns the current label attached to the record [id], if any.
  Future<String?> getLabel(String id);

  /// Walks from [leafId] to the tree root, returning records root-first.
  Future<List<SessionRecord>> getPathToRoot(String? leafId);

  /// Returns all records in file order.
  Future<List<SessionRecord>> getEntries();
}

/// A [SessionStorage] whose header is parsed at construction and exposed
/// synchronously — prompt-cache affinity and the session-scoped
/// `.tools/<id>.yaml` path read it without an async hop.
abstract interface class SessionHeaderCache {
  /// The header metadata (parsed at open/creation).
  SessionMetadata get cachedMetadata;
}

String? leafIdAfterSessionRecord(SessionRecord record) {
  return record is LeafRecord ? record.targetId : record.id;
}

void updateSessionLabelCache(
  Map<String, String> labelsById,
  SessionRecord record,
) {
  if (record is! LabelRecord) return;
  final label = record.label?.trim();
  if (label != null && label.isNotEmpty) {
    labelsById[record.targetId] = label;
  } else {
    labelsById.remove(record.targetId);
  }
}

String generateSessionEntryId(Map<String, SessionRecord> byId) {
  for (var i = 0; i < 100; i++) {
    // The uuidv7 prefix is timestamp-derived and nearly constant between
    // calls, so short ids must come from the random tail.
    final id = uuidv7().substring(uuidv7().length - 8);
    if (!byId.containsKey(id)) return id;
  }
  return uuidv7();
}

/// One write-chain per session file path, shared by every
/// [JsonlSessionStorage] instance in this isolate: concurrent mutations of
/// the SAME file (message persistence vs subagent-registry snapshots vs an
/// open-time heal rewrite) queue here instead of racing their byte ranges
/// into the middle of each other's records. Cross-process safety comes from
/// single-shot whole-line appends (`appendFile` with one complete JSON line)
/// plus this quarantine-on-open heal for anything that slipped through.
final Map<String, Future<void>> _sessionFileOps = <String, Future<void>>{};

/// Runs [op] after every previously queued operation on [filePath]
/// completes. Never lets one failure poison the chain for later callers.
///
/// Issue #2248 (AC2/AC3): [timeout] — the session-IO bound — fences both
/// halves of an entry. The WAIT half: a queued append fails with a named
/// [SessionException] when it sits behind a head stuck past [timeout],
/// instead of inheriting the head's hang forever (the 21-minute wedge).
/// The OP half: the operation itself gets the same wall — a hung
/// open/write/retry-loop fails named instead of never returning. The
/// queue slot advances on the bounded shape, so later appends are never
/// blocked behind a stuck head. An op abandoned at the bound may still
/// land its bytes late — whole-line appends keep the file shape intact
/// even when two slow writers interleave (the same cross-process
/// contract the chain already relies on).
///
/// [sessionId], when given, notes the timeout into [SessionIoHealth] so
/// the stall watchdog can reclassify the stall as a session-IO failure
/// (AC5).
Future<T> withSessionFileLock<T>(
  String filePath,
  Future<T> Function() op, {
  Duration? timeout,
  String? sessionId,
}) {
  final previous = _sessionFileOps[filePath] ?? Future<void>.value();
  final acquired = timeout == null
      ? previous
      : previous.timeout(
          timeout,
          onTimeout: () => throw SessionException(
            'session IO queue timed out after ${_ioSeconds(timeout)} '
            'waiting for the previous operation on $filePath '
            '(a hung session IO held the lock)',
            code: SessionErrorCode.storage,
          ),
        );
  final result = acquired.then((_) {
    if (timeout == null) return op();
    return op().timeout(
      timeout,
      onTimeout: () {
        final message =
            'session IO timed out after ${_ioSeconds(timeout)} '
            'on $filePath (the open/write never completed)';
        if (sessionId != null) {
          SessionIoHealth.noteFailure(sessionId, message);
        }
        throw SessionException(message, code: SessionErrorCode.storage);
      },
    );
  });
  _sessionFileOps[filePath] = result.then<void>((_) {}, onError: (Object _) {});
  return result;
}

String _ioSeconds(Duration timeout) {
  final ms = timeout.inMilliseconds;
  return ms % 1000 == 0 ? '${ms ~/ 1000}s' : '${ms}ms';
}

Never _invalidSession(String filePath, String message, [Object? cause]) {
  throw SessionException(
    'Invalid JSONL session file $filePath: $message',
    code: SessionErrorCode.invalidSession,
    cause: cause,
  );
}

Never _invalidEntry(
  String filePath,
  int lineNumber,
  String message, [
  Object? cause,
]) {
  throw SessionException(
    'Invalid JSONL session file $filePath: line $lineNumber $message',
    code: SessionErrorCode.invalidEntry,
    cause: cause,
  );
}

/// The [SessionException] for a surfaced [FileError] (issue #2248): the
/// errno text rides the message, notFound stays out of the IO-health
/// verdict (a deleted/raced path is benign — noting it would arm the fs
/// banner on a healthy fs), every other code maps to `storage`. Split
/// out of the `_fsOrThrow` dispatchers so they stay under the CRAP gate.
SessionException sessionFsException(
  FileError error, {
  required String message,
  String? sessionId,
}) {
  final text = '$message: ${error.message}';
  if (sessionId != null && error.code != FileErrorCode.notFound) {
    SessionIoHealth.noteFailure(sessionId, text);
  }
  return SessionException(
    text,
    code: error.code == FileErrorCode.notFound
        ? SessionErrorCode.notFound
        : SessionErrorCode.storage,
    cause: error,
  );
}

T _fsOrThrow<T>(
  Result<T, FileError> result,
  String message, {
  String? sessionId,
}) {
  if (result is Err<T, FileError>) {
    throw sessionFsException(
      result.error,
      message: message,
      sessionId: sessionId,
    );
  }
  return (result as Ok<T, FileError>).value;
}

/// Parses the header line of a session file into its [SessionHeader].
///
/// Public for the windowed reader (`session_chunk_reader.dart`), which
/// parses only the lines it reads. Throws [SessionException] on a bad line.
SessionHeader parseSessionHeaderLine(String line, String filePath) {
  Object? parsed;
  try {
    parsed = jsonDecode(line);
  } on Object catch (error) {
    _invalidSession(
      filePath,
      'first line is not a valid session header',
      error,
    );
  }
  if (parsed is! Map<String, dynamic>) {
    _invalidSession(filePath, 'first line is not a valid session header');
  }
  try {
    final header = SessionHeader.fromJson(parsed);
    // gh-2178 E1: a degraded header timestamp opens the session anyway —
    // the report names it once so the user can repair.
    if (header.timestampDegraded) {
      final raw = parsed['timestamp'];
      SessionQuarantine.reportRecord(
        QuarantinedRecord(
          filePath: filePath,
          lineNumber: 1,
          recordId: header.id,
          rawTimestamp: raw is String ? raw : '',
        ),
      );
    }
    return header;
  } on FormatException catch (error) {
    _invalidSession(filePath, error.message, error);
  }
}

/// Header-only decode for giant `custom` records (issue #503 round 3b).
///
/// The resume boundary walk crosses hundreds of `model_request_summary`
/// ledger payloads (~0.75 MB each) that count ZERO context tokens; a full
/// jsonDecode + isolate transfer per record dominated the walk. The
/// canonical writer order is `type,id,parentId,timestamp,customType,data`,
/// so when the line is huge and starts as a `custom` record we decode only
/// the prefix up to `,"data":` and stub `data` to null. Any deviation —
/// foreign field order, missing data key, malformed prefix — falls back
/// (returns null) so the caller does a full decode. `custom_message`
/// records project into context and are NEVER shallow-parsed (their type
/// string differs, so the prefix test already excludes them).
SessionRecord? parseShallowCustomRecord(String line) {
  if (line.length < shallowCustomRecordThreshold) return null;
  if (!line.startsWith('{"type":"custom"')) return null;
  final header = shallowCustomHeader(line);
  if (header == null) return null;
  try {
    final decoded = jsonDecode(header);
    if (decoded is! Map<String, dynamic>) return null;
    if (decoded['type'] != 'custom') return null;
    if (decoded['id'] is! String) return null;
    if (decoded['timestamp'] is! String) return null;
    if (decoded['customType'] is! String) return null;
    // gh-2178 site 3: the raw scan degrades a malformed timestamp IN
    // PLACE (the record quarantines like any other) instead of falling
    // back to a full decode whose bare parse threw. The fallback remains
    // for the other malformed-prefix classes.
    final decodedTimestamp = parseRecordTimestamp(
      decoded['timestamp'] as String,
    );
    return CustomRecord(
      id: decoded['id'] as String,
      parentId: decoded['parentId'] as String?,
      timestamp: decodedTimestamp.value,
      timestampDegraded: decodedTimestamp.degraded,
      customType: decoded['customType'] as String,
      data: null,
    );
  } on Object {
    return null; // malformed prefix — the caller falls back to full decode
  }
}

/// Size gate for the shallow custom path (64 KiB) — smaller lines decode
/// whole, the header extraction is not worth it.
const shallowCustomRecordThreshold = 64 << 10;

/// Extracts the JSON header (everything up to `,"data":`) of a giant
/// `custom` record line as a parseable JSON object with `data` omitted —
/// or null when the line does not match the canonical writer order
/// (`customType` must precede `data`). Pre-truncating with this BEFORE the
/// batch parse keeps the ~0.75 MB payloads out of the isolate transfer
/// entirely (issue #503 round 3b): the truncated header decodes as a
/// [CustomRecord] with `data: null` through the normal path.
String? shallowCustomHeader(String line) {
  final dataIndex = line.indexOf(',"data":');
  if (dataIndex < 0) return null;
  // Canonical writer order has customType before data; a foreign order
  // (data first) must keep the full line so no field is lost.
  if (!line.substring(0, dataIndex).contains(',"customType":')) return null;
  return '${line.substring(0, dataIndex)}}';
}

/// Parses one JSONL entry line into its [SessionRecord].
///
/// Public for the windowed reader (`session_chunk_reader.dart`). Throws
/// [SessionException] on a torn or foreign line — windowed callers treat
/// that as "skip this line", never as a fatal open failure.
SessionRecord parseSessionEntryLine(
  String line,
  String filePath,
  int lineNumber,
) {
  Object? parsed;
  try {
    parsed = jsonDecode(line);
  } on Object catch (error) {
    _invalidEntry(filePath, lineNumber, 'is not valid JSON', error);
  }
  if (parsed is! Map<String, dynamic>) {
    _invalidEntry(filePath, lineNumber, 'is not a valid session entry');
  }
  try {
    final record = SessionRecord.fromJson(parsed);
    // gh-2178 site 2 (the incident's crash site): the timestamp degraded
    // instead of throwing — report the quarantine coordinates once (the
    // record carries the degraded flag; the walks exclude it).
    if (record.timestampDegraded) {
      final raw = parsed['timestamp'];
      SessionQuarantine.reportRecord(
        QuarantinedRecord(
          filePath: filePath,
          lineNumber: lineNumber,
          recordId: record.id,
          rawTimestamp: raw is String ? raw : '',
        ),
      );
    }
    return record;
  } on FormatException catch (error) {
    _invalidEntry(filePath, lineNumber, error.message, error);
  }
}

SessionMetadata headerToSessionMetadata(
  SessionHeader header,
  String path, {
  DateTime? lastUpdatedAt,
  int? sizeBytes,
}) {
  return SessionMetadata(
    id: header.id,
    createdAt: header.timestamp,
    cwd: header.cwd,
    path: path,
    lastUpdatedAt: lastUpdatedAt,
    parentSessionPath: header.parentSessionPath,
    metadata: header.metadata,
    sizeBytes: sizeBytes,
  );
}

/// Reads just the header of a session file and returns its metadata.
///
/// [lastUpdatedAt] is populated from the filesystem entry when sessions are
/// listed so callers can sort by latest activity without a separate stat.
///
/// Ported from pi's `loadJsonlSessionMetadata`.
Future<SessionMetadata> loadJsonlSessionMetadata(
  FileSystem fs,
  String filePath, {
  DateTime? lastUpdatedAt,
  int? sizeBytes,
}) async {
  final lines = _fsOrThrow(
    await fs.readTextLines(filePath, maxLines: 1),
    'Failed to read session header $filePath',
  );
  final line = lines.firstOrNull;
  if (line != null && line.trim().isNotEmpty) {
    return headerToSessionMetadata(
      parseSessionHeaderLine(line, filePath),
      filePath,
      lastUpdatedAt: lastUpdatedAt,
      sizeBytes: sizeBytes,
    );
  }
  _invalidSession(filePath, 'missing session header');
}

/// Session segment rotation thresholds (fa dev-leg gh-1077, 2026-09-30):
/// the factory persists session traces into git, and one unbounded JSONL
/// grew to 192.95 MB — GitHub rejected the whole push (GH001: file limit
/// 100 MB) AFTER the agent had finished. The active segment rotates to a
/// `<path>.part-NN` sibling at [kSessionSegmentRotateBytes]; the hard cap
/// [kSessionSegmentHardCapBytes] drops the OLDEST records of the active
/// segment (with a warning) instead of ever failing the append. Both sit
/// well under the remote 100 MB file limit.
const int kSessionSegmentRotateBytes = 80 << 20;
const int kSessionSegmentHardCapBytes = 95 << 20;

/// Suffix of the rotated segment siblings: `<primary>.part-0001`, …
const String kSessionPartSuffix = '.part-';

String sessionPartPath(String filePath, int seq) =>
    '$filePath$kSessionPartSuffix${seq.toString().padLeft(4, '0')}';

int? _parseSessionPartSeq(String name, String baseName) {
  final prefix = '$baseName$kSessionPartSuffix';
  if (!name.startsWith(prefix)) return null;
  return int.tryParse(name.substring(prefix.length));
}

/// Both separators, aligned with `_sessionIdFromPath` in
/// `session_repo.dart`: on Windows-style paths a `/`-only split never
/// finds the basename and the part listing silently goes blind.
final _sessionPathSeparators = RegExp(r'[/\\]');

String? _sessionDirOf(String filePath) {
  final i = filePath.lastIndexOf(_sessionPathSeparators);
  return i < 0 ? null : filePath.substring(0, i);
}

String _sessionBaseName(String filePath) {
  final i = filePath.lastIndexOf(_sessionPathSeparators);
  return i < 0 ? filePath : filePath.substring(i + 1);
}

/// The directory prefix of [filePath] INCLUDING its trailing separator
/// (the separator style of the path itself), '' for bare filenames.
String _sessionDirPrefix(String filePath) {
  final i = filePath.lastIndexOf(_sessionPathSeparators);
  return i < 0 ? '' : filePath.substring(0, i + 1);
}

/// All segment paths of a (possibly rotated) session in chain order:
/// the `.part-NN` siblings, oldest first, then the primary. A listing
/// failure degrades to just the primary — raw-scan consumers
/// (`readCustomRecordsOfType`, `sessionNameQuick`) must never fail a
/// boot because housekeeping metadata could not be read.
Future<List<String>> listSessionSegmentPaths(
  FileSystem fs,
  String primaryPath,
) async {
  final listed = await JsonlSessionStorage._listSessionParts(fs, primaryPath);
  return [...?listed?.parts, primaryPath];
}

/// One streamed segment scan's outcome
/// ([JsonlSessionStorage._scanSegmentStreamed]): the parsed header, its
/// raw line and the heal counters. A class, not a record — 6 fields
/// exceeded the record_size cap (issue #1997).
final class _SegmentScan {
  const _SegmentScan({
    required this.header,
    required this.headerLine,
    required this.torn,
    required this.duplicates,
    required this.readMs,
    required this.rewriteMs,
  });

  final SessionHeader header;
  final String headerLine;
  final int torn;
  final int duplicates;
  final int readMs;
  final int rewriteMs;
}

/// Append-only JSONL session storage on top of a [FileSystem].
///
/// Ported from pi's `JsonlSessionStorage`.
final class JsonlSessionStorage implements SessionStorage, SessionHeaderCache {
  /// Warning sink for segment-rotation events (hard-cap truncations,
  /// rotation fallbacks). Silent by default — the CLI wires
  /// `stderr.writeln` at startup. Never throws.
  static void Function(String message)? onRotationWarning;

  /// Issue #2053: fired after this storage mutated the segment chain on
  /// disk — a successful rotation (primary renamed to a `.part-NN`
  /// sibling and reseeded) or a failed-rotation restore. [JsonlSessionRepo]
  /// wires its persisted listing-index updater here so the sidecar index
  /// stays fresh in the same operation (AC6); hosts that pass nothing keep
  /// today's behavior byte-identical. The storage awaits the callback
  /// INSIDE a fail-safe wrapper, so the append path never fails for (or
  /// outruns) its cache.
  Future<void> Function(String primaryPath)? onMutated;

  /// The fail-safe await wrapper for [onMutated].
  Future<void> _fireMutated() async {
    final hook = onMutated;
    if (hook == null) return;
    try {
      await hook(_filePath);
    } on Object {
      // Cache-only: a broken index updater must never fail the append.
    }
  }

  JsonlSessionStorage._(
    this._fs,
    this._filePath,
    SessionHeader header,
    List<SessionRecord> entries,
    String? leafId, {
    int quarantined = 0,
    int healedLeafEntries = 0,
    this._ioRetry = const SessionIoRetryConfig(),
    String? headerLine,
    int nextPartSeq = 1,
    int? rotateBytes,
    int? hardCapBytes,
    this._rotationSuspended = false,
  }) : _metadata = headerToSessionMetadata(header, _filePath),
       _header = header,
       _partSeq = nextPartSeq,
       _rotateBytes = rotateBytes ?? kSessionSegmentRotateBytes,
       _hardCapBytes = hardCapBytes ?? kSessionSegmentHardCapBytes,
       _entries = entries,
       _byId = {for (final entry in entries) entry.id: entry},
       _currentLeafId = leafId,
       _quarantinedEntries = quarantined {
    _headerLine = headerLine;
    // Assigned in the body: the lint prefers an initializing formal, which
    // a private named parameter cannot be.
    _healedLeafEntries = healedLeafEntries;
    for (final entry in entries) {
      updateSessionLabelCache(_labelsById, entry);
    }
  }

  final FileSystem _fs;
  final String _filePath;
  final SessionMetadata _metadata;

  /// Transient-ENOENT retry wiring (issue #427) for this storage's
  /// appends; the static [open]/[create] calls take their own config.
  final SessionIoRetryConfig _ioRetry;
  final List<SessionRecord> _entries;
  final Map<String, SessionRecord> _byId;
  final Map<String, String> _labelsById = {};
  String? _currentLeafId;

  /// How many malformed lines the last [open] quarantined into the
  /// `<file>.corrupt` sidecar (0 for freshly created storages).
  final int _quarantinedEntries;
  int get quarantinedEntries => _quarantinedEntries;

  /// Raw JSON of the session header line — the seed of every rotated
  /// segment. `null` only when the open path did not retain it; rotation
  /// re-reads it from disk once, lazily.
  String? _headerLine;

  /// The parsed session header — kept so [withRotationLimits] can rebuild
  /// an equivalent storage. Non-null: the constructor always receives one.
  final SessionHeader _header;

  /// Rotation sequence: continues after the `.part-NN` segments observed
  /// at open.
  int _partSeq = 0;

  /// Active-segment thresholds — see [kSessionSegmentRotateBytes].
  final int _rotateBytes;
  final int _hardCapBytes;

  /// True when the part listing failed at open: rotation stays
  /// suspended (fail closed — a blind sequence could overwrite an
  /// existing part); the plain append + hard cap still run.
  final bool _rotationSuspended;

  /// Whether the last [open] healed a dangling tracked leaf to the newest
  /// surviving record (quarantine had dropped the leaf's record — issue
  /// #858; surfaced like [quarantinedEntries] instead of failing the
  /// resume silently).
  // Set once by [JsonlSessionStorage._] from the open-time heal; mutable
  // only because a private named initializing formal is not expressible.
  int _healedLeafEntries = 0;
  int get healedLeafEntries => _healedLeafEntries;

  /// Milliseconds the last [open] spent inside the file lock (read +
  /// parse + rebuild); the wrapper logs `lock_wait = total - inner`.
  int _openInnerMs = 0;

  /// The header metadata, available synchronously (it is parsed at
  /// construction). Backs [Session.cachedId].
  @override
  SessionMetadata get cachedMetadata => _metadata;

  /// Test/host hook: the same session state with different rotation
  /// limits (the shipped defaults ride the top-level constants).
  @visibleForTesting
  JsonlSessionStorage withRotationLimits({
    int? rotateBytes,
    int? hardCapBytes,
  }) {
    return JsonlSessionStorage._(
      _fs,
      _filePath,
      _header,
      [..._entries],
      _currentLeafId,
      quarantined: _quarantinedEntries,
      ioRetry: _ioRetry,
      headerLine: _headerLine,
      nextPartSeq: _partSeq,
      rotateBytes: rotateBytes,
      hardCapBytes: hardCapBytes,
      rotationSuspended: _rotationSuspended,
    );
  }

  /// Opens an existing session file.
  ///
  /// Malformed lines — a torn crash-write at ANY position (torn last line,
  /// or a hole mid-file left by racing writers) — never fail the open: they
  /// are quarantined verbatim into a `<file>.corrupt` sidecar and dropped,
  /// and the main file is rewritten from the surviving records so every
  /// later open/append sees whole JSONL. The number of quarantined lines is
  /// reported through [quarantinedEntries].
  ///
  /// A ranged [fs] opens through the streamed scan (gh-1073 — no segment
  /// is ever materialized as one `String`); [wholeFileOnly] forces the
  /// classic whole-file read instead. That flag exists for error-recovery
  /// fallbacks: when the caller just watched a ranged read fail, retrying
  /// over the same capability is unsound — the fallback must load through
  /// plain whole-file reads only.
  static Future<JsonlSessionStorage> open(
    FileSystem fs,
    String filePath, {
    SessionParseExecutor? parseExecutor,
    SessionIoRetryConfig ioRetry = const SessionIoRetryConfig(),
    SessionTimingLogger? timingLog,
    int maxFullOpenBytes = defaultMaxFullOpenBytes,
    bool wholeFileOnly = false,
    Future<void> Function(String primaryPath)? onMutated,
  }) async {
    final sw = Stopwatch()..start();
    final storage =
        await withSessionFileLock(
            filePath,
            () => _openLocked(
              fs,
              filePath,
              parseExecutor,
              ioRetry,
              timingLog,
              maxFullOpenBytes,
              wholeFileOnly,
            ),
            timeout: ioRetry.ioTimeout,
          )
          ..onMutated = onMutated;
    timingLog?.call(
      'resume_timing open file=${filePath.split('/').last} '
      'mode=full lock_wait_ms=${sw.elapsedMilliseconds - storage._openInnerMs} '
      'total_ms=${sw.elapsedMilliseconds}',
    );
    return storage;
  }

  static Future<JsonlSessionStorage> _openLocked(
    FileSystem fs,
    String filePath,
    SessionParseExecutor? parseExecutor,
    SessionIoRetryConfig ioRetry,
    SessionTimingLogger? timingLog,
    int maxFullOpenBytes,
    bool wholeFileOnly,
  ) async {
    // Segment rotation (fa gh-1077): `<path>.part-NN` siblings hold older
    // segments. List them (a null listing fails CLOSED — rotation stays
    // suspended so a blind sequence can never overwrite an existing part)
    // and heal the primary BEFORE the backstop stat below: the heal
    // reseeds/prefixes a primary lost or header-less mid-rotation, which
    // changes its size — statting first would measure the pre-heal file
    // (the streamed scan would then read a stale byte count) and a
    // missing primary would be refused before the heal could rescue it.
    final listed = await _listSessionParts(fs, filePath);
    final parts = listed?.parts ?? const <String>[];
    if (parts.isNotEmpty) {
      await _healPrimarySegmentLocked(fs, filePath, parts.last, ioRetry);
    }
    // gh-1073 backstop: stat first, refuse the pathological full read.
    // The size also bounds the streamed scan below. A 12 GiB session used
    // to die inside readTextFile with `Exhausted heap space` — the refusal
    // names the rescue paths instead.
    final stat = _fsOrThrow(
      await retryTransientSessionFileIo(
        () => fs.fileInfo(filePath),
        op: 'open',
        path: filePath,
        config: ioRetry,
      ),
      'Failed to read session $filePath',
    );
    if (stat.size > maxFullOpenBytes) {
      throw SessionException(
        'Refusing to open session $filePath: ${formatSessionBytes(stat.size)} '
        'exceeds the ${formatSessionBytes(maxFullOpenBytes)} full-open bound. '
        'Resume it windowed (`fa --session ${filePath.split('/').last}`) or '
        'shrink the ledger with `fa session repair` — the full open would '
        'exhaust the heap (gh-1073).',
        code: SessionErrorCode.tooLarge,
      );
    }
    final Object maybeRanged = fs;
    // wholeFileOnly (error-recovery fallback): skip the streamed dispatch
    // even on a ranged fs — the caller just watched a ranged read fail,
    // so the retry must not depend on that capability again.
    if (!wholeFileOnly && maybeRanged is RangedReadFileSystem) {
      return _openStreamedLocked(
        fs,
        maybeRanged,
        filePath,
        parseExecutor,
        ioRetry,
        timingLog,
        stat.size,
        maxFullOpenBytes,
        listed,
      );
    }
    return _openWholeFileLocked(
      fs,
      filePath,
      parseExecutor,
      ioRetry,
      timingLog,
      listed,
    );
  }

  /// Streamed full open (gh-1073): every segment of the JSONL (the
  /// `.part-NN` rotation siblings, then the primary) is scanned line by
  /// line in bounded byte chunks ([SessionLineScanner] over
  /// [RangedReadFileSystem]) and parsed in bounded batches — no segment
  /// is EVER materialized as one `String`. The segment merge itself
  /// matches [_openWholeFileLocked] exactly: the parts load oldest-first
  /// so a resumed session sees the whole record chain, a failed part
  /// listing fails CLOSED (rotation suspended, never a blind sequence
  /// reset that could overwrite a part), and a primary lost or
  /// header-less mid-rotation is healed from the newest part.
  ///
  /// Giant `custom` ledger records (the ~0.5 MB `model_request_summary` /
  /// `shell_job_registry` payloads that grew the ticket's session to
  /// 12.4 GiB) decode HEADER-ONLY ([parseShallowCustomRecord], data
  /// stubbed to null) EXCEPT the latest record per `customType`, whose raw
  /// line is kept and fully parsed at the end — resume-time rehydration
  /// (job board, subagent registry) reads only the latest snapshot, so the
  /// retained payload is exactly what consumers need at a bounded cost of
  /// one giant line per ledger type.
  static Future<JsonlSessionStorage> _openStreamedLocked(
    FileSystem fs,
    RangedReadFileSystem ranged,
    String filePath,
    SessionParseExecutor? parseExecutor,
    SessionIoRetryConfig ioRetry,
    SessionTimingLogger? timingLog,
    int primaryFileSize,
    int maxFullOpenBytes,
    PartsMaxSeq? listed,
  ) async {
    final totalSw = Stopwatch()..start();
    var phaseSw = Stopwatch()..start();
    // The part listing and the primary heal already ran in [_openLocked]
    // (before the backstop stat) — here the parts simply load oldest-first
    // so a resumed session sees the whole record chain (parents of recent
    // records live in older segments).
    final parts = listed?.parts ?? const <String>[];
    final segmentPaths = [...parts, filePath];
    final entries = <SessionRecord>[];
    final seenRecordIds = <String>{};
    // customType → raw line of the LATEST giant custom ledger across all
    // segments (segments scan oldest-first, so later ones win). Fully
    // parsed after the scan (see the method doc).
    final latestGiantCustoms = <String, String>{};
    SessionHeader? header;
    String? headerLine;
    var primaryBytes = 0;
    var readMs = 0;
    var parseMs = 0;
    var rewriteMs = 0;
    var quarantined = 0;
    var duplicates = 0;
    for (final segmentPath in segmentPaths) {
      final isPrimary = segmentPath == filePath;
      // gh-1073 backstop per segment: the primary was already stat'd by
      // [_openLocked] (its refusal names the rescue paths); the parts
      // stat here behind the same transient-ENOENT retry.
      final int fileSize;
      if (isPrimary) {
        fileSize = primaryFileSize;
      } else {
        final stat = _fsOrThrow(
          await retryTransientSessionFileIo(
            () => fs.fileInfo(segmentPath),
            op: 'open',
            path: segmentPath,
            config: ioRetry,
          ),
          'Failed to read session $segmentPath',
        );
        fileSize = stat.size;
      }
      if (fileSize > maxFullOpenBytes) {
        throw SessionException(
          'Refusing to open session $segmentPath: '
          '${formatSessionBytes(fileSize)} exceeds the '
          '${formatSessionBytes(maxFullOpenBytes)} full-open bound. Resume it '
          'windowed (`fa --session ${filePath.split('/').last}`) or shrink '
          'the ledger with `fa session repair` — the full open would '
          'exhaust the heap (gh-1073).',
          code: SessionErrorCode.tooLarge,
        );
      }
      final load = await _scanSegmentStreamed(
        fs,
        ranged,
        segmentPath,
        fileSize,
        parseExecutor,
        entries,
        seenRecordIds,
        latestGiantCustoms,
      );
      readMs += load.readMs;
      rewriteMs += load.rewriteMs;
      quarantined += load.torn;
      duplicates += load.duplicates;
      // Every segment carries a copy of the same header; the primary's
      // is the one the storage exposes (rotation seeds all segments from
      // the same header line, so today they are identical — pin the
      // primary's explicitly so a drifted archived header can never win;
      // the loop visits the oldest segment first).
      if (isPrimary) {
        header = load.header;
        headerLine = load.headerLine;
        primaryBytes = fileSize;
      }
      header ??= load.header;
      headerLine ??= load.headerLine;
    }
    if (header == null) _invalidSession(filePath, 'missing session header');
    phaseSw
      ..reset()
      ..start();
    // Issue #2509: imageRef blocks hydrate from the registry beside the
    // file so resident records carry the real bytes.
    await hydrateSessionImageRecords(entries, fs: fs, filePath: filePath);
    // Rehydrate the LATEST giant custom per ledger type at full fidelity.
    for (final rawLine in latestGiantCustoms.values) {
      final full = parseSessionEntryLine(rawLine, filePath, 0);
      final index = entries.indexWhere((e) => e.id == full.id);
      if (index >= 0) entries[index] = full;
    }
    parseMs += phaseSw.elapsedMilliseconds;
    phaseSw
      ..reset()
      ..start();
    final (:leafId, healed: healedLeafEntries) = _resolveTrackedLeaf(entries);
    final storage = JsonlSessionStorage._(
      fs,
      filePath,
      header,
      entries,
      leafId,
      quarantined: quarantined,
      healedLeafEntries: healedLeafEntries,
      ioRetry: ioRetry,
      headerLine: headerLine,
      nextPartSeq: (listed?.maxSeq ?? 0) + 1,
      rotationSuspended: listed == null,
    );
    final buildMs = phaseSw.elapsedMilliseconds;
    storage._openInnerMs = totalSw.elapsedMilliseconds;
    timingLog?.call(
      'resume_timing open-detail file=${filePath.split('/').last} '
      'mode=full-stream segments=${segmentPaths.length} bytes=$primaryBytes '
      'read_ms=$readMs parse_ms=$parseMs '
      'records=${entries.length} torn=$quarantined dup=$duplicates '
      'rewrite_ms=$rewriteMs build_ms=$buildMs '
      'inner_ms=${storage._openInnerMs}',
    );
    return storage;
  }

  /// Scans ONE session segment line by line (bounded chunks, batched
  /// parse, giant `custom` ledgers stubbed header-only) and folds its
  /// records into [entries] with cross-segment record-id dedupe: a repeat
  /// is always a failed-rotation restore leftover (ids are
  /// storage-unique) — the FIRST copy wins, the later copy is scrubbed
  /// from the segment on rewrite. Torn lines are quarantined to the
  /// `<segment>.corrupt` sidecar and the segment is rewritten from the
  /// surviving byte spans (temp file + atomic rename) so the NEXT open is
  /// clean; read-only stores skip the writes and still load fine.
  static Future<_SegmentScan> _scanSegmentStreamed(
    FileSystem fs,
    RangedReadFileSystem ranged,
    String segmentPath,
    int fileSize,
    SessionParseExecutor? parseExecutor,
    List<SessionRecord> entries,
    Set<String> seenRecordIds,
    Map<String, String> latestGiantCustoms,
  ) async {
    final phaseSw = Stopwatch()..start();
    // Merged byte spans of the surviving (good) lines, in file order.
    final goodSpans = <(int, int)>[];
    // Byte spans of torn lines and duplicate-id lines (unmerged — they
    // are rare and disjoint); both are excluded from the rewrite, but
    // only the torn ones are quarantined to the sidecar.
    final tornSpans = <(int, int)>[];
    final duplicateSpans = <(int, int)>[];
    SessionHeader? header;
    String? headerLine;
    var first = true;
    // 1-based PHYSICAL line number of the line the callback is looking
    // at — blanks included, so parse batches can be numbered by the
    // real file even when blank lines intervene.
    var lineNumber = 0;
    var batchLines = <String>[];
    var batchSpans = <(int, int)>[];
    var batchFirstLineNumber = 2;

    Future<void> flushBatch() async {
      if (batchLines.isEmpty) return;
      final parsed = await parseSessionLines(
        batchLines,
        filePath: segmentPath,
        firstLineNumber: batchFirstLineNumber,
        executor: parseExecutor,
        // The ledger payloads are exactly what must not materialize: the
        // batch parse stubs giant canonical `custom` records header-only.
        shallowGiantCustoms: true,
      );
      for (var i = 0; i < parsed.length; i++) {
        final entry = parsed[i];
        final span = batchSpans[i];
        final rawLine = batchLines[i];
        if (entry == null) {
          // A malformed line is a torn write: drop the record, keep its
          // byte span for the quarantine below. Never fatal.
          tornSpans.add(span);
          continue;
        }
        if (!seenRecordIds.add(entry.id)) {
          duplicateSpans.add(span);
          continue;
        }
        if (entry is CustomRecord &&
            entry.data == null &&
            rawLine.length >= shallowCustomRecordThreshold &&
            rawLine.startsWith('{"type":"custom"')) {
          // Stubbed giant: remember the latest per customType.
          latestGiantCustoms[entry.customType] = rawLine;
        }
        entries.add(entry);
        _appendSpan(goodSpans, span);
      }
      // The NEXT batch's number is captured when its first line arrives
      // (blank lines make counting-based numbers drift from the physical
      // file).
      batchLines = <String>[];
      batchSpans = <(int, int)>[];
    }

    await SessionLineScanner(fs: fs, path: segmentPath).scan((line) async {
      lineNumber++;
      // Blank lines are skipped — INCLUDING before the header, matching
      // the whole-file path (which filters blanks before taking
      // allLines.first): the same session must open identically on a
      // ranged and a non-ranged filesystem.
      if (line.text.trim().isEmpty) return;
      if (first) {
        first = false;
        headerLine = line.text;
        header = parseSessionHeaderLine(line.text, segmentPath);
        goodSpans.add((line.start, line.end));
        return;
      }
      if (batchLines.isEmpty) batchFirstLineNumber = lineNumber;
      batchLines.add(line.text);
      batchSpans.add((line.start, line.end));
      if (batchLines.length >= sessionParseBatchMaxLines ||
          batchLines.fold<int>(0, (n, l) => n + l.length) >=
              sessionParseBatchMaxBytes) {
        await flushBatch();
      }
    }, fileSize: fileSize);
    // Hoisted to fresh locals: `header`/`headerLine` are mutated inside the
    // scan closure, so flow analysis cannot promote them past the guard.
    final parsedHeader = header;
    final parsedHeaderLine = headerLine;
    if (parsedHeader == null || parsedHeaderLine == null) {
      _invalidSession(segmentPath, 'missing session header');
    }
    await flushBatch();
    final readMs = phaseSw.elapsedMilliseconds;
    // Forensics sidecar + span rewrite of the dropped lines — extracted
    // so this scan stays under the CRAP ratchet.
    final rewriteMs = await _quarantineAndRewriteSegment(
      fs,
      ranged,
      segmentPath,
      goodSpans,
      tornSpans,
      duplicateSpans,
    );
    return _SegmentScan(
      header: parsedHeader,
      headerLine: parsedHeaderLine,
      torn: tornSpans.length,
      duplicates: duplicateSpans.length,
      readMs: readMs,
      rewriteMs: rewriteMs,
    );
  }

  /// Forensics + rewrite for one scanned segment that produced torn lines
  /// or duplicate record ids: the torn spans are appended to the
  /// `<segment>.corrupt` sidecar, duplicate drops get a rotation warning,
  /// and the segment is rewritten from [goodSpans] via a temp file +
  /// atomic rename — so the heal never materializes the good content and
  /// the NEXT open is clean. Read-only storage skips the writes and still
  /// loads fine with the dropped records simply absent in memory; any
  /// failure degrades to "leave the file, the in-memory state is
  /// consistent". Returns the rewrite's millisecond cost (0 when there
  /// was nothing to heal).
  static Future<int> _quarantineAndRewriteSegment(
    FileSystem fs,
    RangedReadFileSystem ranged,
    String segmentPath,
    List<AppendSpanPair> goodSpans,
    List<AppendSpanPair> tornSpans,
    List<AppendSpanPair> duplicateSpans,
  ) async {
    if (tornSpans.isEmpty && duplicateSpans.isEmpty) return 0;
    if (duplicateSpans.isNotEmpty) {
      JsonlSessionStorage.onRotationWarning?.call(
        'session open: dropped ${duplicateSpans.length} duplicated '
        'record(s) from ${segmentPath.split('/').last} (a '
        'failed-rotation restore left a segment copy behind)',
      );
    }
    final sw = Stopwatch()..start();
    try {
      for (final (start, end) in tornSpans) {
        final raw = await ranged.readRange(segmentPath, start, end);
        final bytes = raw.valueOrNull;
        final text = bytes == null
            ? null
            : utf8.decode(bytes, allowMalformed: true);
        if (text != null) {
          // The span already carries the line's trailing newline
          // (SessionScannedLine.byteLength — "trailing newline
          // included"); appending '$text\n' would leave a stray blank
          // line per record and the sidecar would stop round-tripping
          // as one-record-per-line JSONL.
          await fs.appendFile(
            '$segmentPath.corrupt',
            text.endsWith('\n') ? text : '$text\n',
          );
        }
      }
      // Rewrite whole via a streamed span copy into a temp file + atomic
      // rename, so the heal never materializes the good content either.
      // Text decode/encode is byte-exact for every parsed (JSON-valid)
      // line; only genuinely malformed bytes inside a JSON-valid line
      // would re-encode as U+FFFD.
      final Object maybeRenamable = fs;
      if (maybeRenamable is RenamableFileSystem) {
        final rewritten = await _rewriteSegmentFromSpans(
          fs,
          ranged,
          maybeRenamable,
          segmentPath,
          goodSpans,
        );
        if (rewritten) return sw.elapsedMilliseconds;
      }
    } on Object {
      // Read-only storage: the in-memory state is still consistent.
    }
    return 0;
  }

  /// The rewrite half of [_quarantineAndRewriteSegment]: streams
  /// [goodSpans] from [segmentPath] into a temp file and atomically
  /// renames it over the segment. False (with the temp removed) when a
  /// read, write, or rename failed — the file is left untouched and the
  /// next open re-applies the same heal.
  static Future<bool> _rewriteSegmentFromSpans(
    FileSystem fs,
    RangedReadFileSystem ranged,
    RenamableFileSystem renamable,
    String segmentPath,
    List<AppendSpanPair> goodSpans,
  ) async {
    final tempPath = '$segmentPath.repaired';
    Result<void, FileError> wrote = await fs.writeFile(tempPath, '');
    for (final (start, end) in goodSpans) {
      final raw = await ranged.readRange(segmentPath, start, end);
      final bytes = raw.valueOrNull;
      if (bytes == null) break;
      wrote = await fs.appendFile(
        tempPath,
        utf8.decode(bytes, allowMalformed: true),
      );
      if (wrote.isErr) break;
    }
    if (wrote.isErr) {
      await fs.remove(tempPath, force: true);
      return false;
    }
    final renamed = await renamable.renamePath(tempPath, segmentPath);
    if (renamed.isErr) {
      // Non-renameable after all (or the rename failed): leave the file
      // untouched — the in-memory state is still consistent and the next
      // open re-applies the same heal.
      await fs.remove(tempPath, force: true);
      return false;
    }
    return true;
  }

  /// Legacy whole-file open — the fallback for filesystems without byte
  /// range reads (pure web stores). Identical to the pre-gh-1073 behavior;
  /// the size backstop in [_openLocked] bounds what this can materialize.
  static Future<JsonlSessionStorage> _openWholeFileLocked(
    FileSystem fs,
    String filePath,
    SessionParseExecutor? parseExecutor,
    SessionIoRetryConfig ioRetry,
    SessionTimingLogger? timingLog,
    PartsMaxSeq? listed,
  ) async {
    final totalSw = Stopwatch()..start();
    var phaseSw = Stopwatch()..start();
    // The part listing and the primary heal already ran in [_openLocked];
    // the segments load in order — a resumed session must see the whole
    // record chain (parents of recent records live in older segments).
    final parts = listed?.parts ?? const <String>[];
    final segmentPaths = [...parts, filePath];
    var primaryBytes = 0;
    var readMs = 0;
    var splitMs = 0;
    var parseMs = 0;
    var rewriteMs = 0;
    SessionHeader? header;
    String? headerLine;
    final entries = <SessionRecord>[];
    final seenRecordIds = <String>{};
    var quarantined = 0;
    for (final segmentPath in segmentPaths) {
      final content = _fsOrThrow(
        // Issue #427: the whole-file read behind an open can momentarily
        // fail with a not-found-shaped error on some hosts; a short capped
        // retry rides it out before the open gives up with a named error.
        await retryTransientSessionFileIo(
          () => fs.readTextFile(segmentPath),
          op: 'open',
          path: segmentPath,
          config: ioRetry,
        ),
        'Failed to read session $segmentPath',
      );
      if (segmentPath == filePath) primaryBytes = content.length;
      readMs += phaseSw.elapsedMilliseconds;
      phaseSw
        ..reset()
        ..start();
      final allLines = [
        for (final line in content.split('\n'))
          if (line.trim().isNotEmpty) line,
      ];
      if (allLines.isEmpty) {
        _invalidSession(segmentPath, 'missing session header');
      }
      final segmentHeader = parseSessionHeaderLine(allLines.first, segmentPath);
      // Every segment carries a copy of the same header; the primary's
      // is the one the storage exposes. Rotation seeds all segments from
      // the same header line, so today they are identical — pin the
      // primary's explicitly so a drifted archived header can never win
      // (the loop visits the oldest segment first).
      if (segmentPath == filePath) {
        header = segmentHeader;
        headerLine = allLines.first;
      }
      header ??= segmentHeader;
      headerLine ??= allLines.first;
      splitMs += phaseSw.elapsedMilliseconds;
      phaseSw
        ..reset()
        ..start();
      // The body (everything below the header) parses in bounded batches
      // through [parseSessionLines] — inside a background isolate when a
      // [SessionParseExecutor] is injected, inline-batched otherwise
      // (issue #199). Torn lines come back as null slots and keep the exact
      // quarantine flow below.
      final parsed = await parseSessionLines(
        allLines.sublist(1),
        filePath: segmentPath,
        firstLineNumber: 2,
        executor: parseExecutor,
      );
      parseMs += phaseSw.elapsedMilliseconds;
      phaseSw
        ..reset()
        ..start();
      final load = await _collectSegmentRecords(
        fs,
        segmentPath,
        allLines,
        parsed,
        entries,
        seenRecordIds,
      );
      quarantined += load.torn;
      rewriteMs += load.rewriteMs;
    }
    if (header == null) _invalidSession(filePath, 'missing session header');
    // Issue #2509: imageRef blocks hydrate from the registry beside the
    // file so resident records carry the real bytes.
    await hydrateSessionImageRecords(entries, fs: fs, filePath: filePath);
    final (:leafId, healed: healedLeafEntries) = _resolveTrackedLeaf(entries);
    phaseSw
      ..reset()
      ..start();
    final storage = JsonlSessionStorage._(
      fs,
      filePath,
      header,
      entries,
      leafId,
      quarantined: quarantined,
      healedLeafEntries: healedLeafEntries,
      ioRetry: ioRetry,
      headerLine: headerLine,
      nextPartSeq: (listed?.maxSeq ?? 0) + 1,
      rotationSuspended: listed == null,
    );
    final buildMs = phaseSw.elapsedMilliseconds;
    storage._openInnerMs = totalSw.elapsedMilliseconds;
    timingLog?.call(
      'resume_timing open-detail file=${filePath.split('/').last} mode=full '
      'segments=${segmentPaths.length} bytes=$primaryBytes read_ms=$readMs '
      'split_ms=$splitMs '
      'parse_ms=$parseMs records=${entries.length} torn=$quarantined '
      'rewrite_ms=$rewriteMs build_ms=$buildMs '
      'inner_ms=${storage._openInnerMs}',
    );
    return storage;
  }

  /// Computes the tracked leaf of [entries] and heals a dangling one: a
  /// quarantined record can leave the tracked leaf unresolved — either a
  /// torn leaf record itself or a LeafRecord whose target dropped
  /// (issue #858). The heal retargets the leaf to the newest surviving
  /// record so the resume walk never starts from an id the tree cannot
  /// resolve; the healed count is surfaced through
  /// [JsonlSessionStorage.healedLeafEntries] the same way quarantine
  /// reports through [JsonlSessionStorage.quarantinedEntries].
  static LeafIdHealed _resolveTrackedLeaf(List<SessionRecord> entries) {
    String? leafId;
    for (final entry in entries) {
      leafId = leafIdAfterSessionRecord(entry);
    }
    var healed = 0;
    if (leafId != null && !entries.any((entry) => entry.id == leafId)) {
      leafId = entries.isEmpty ? null : entries.last.id;
      healed = leafId == null ? 0 : 1;
    }
    return (leafId: leafId, healed: healed);
  }

  /// Collects one segment's parsed records into [entries], skipping torn
  /// lines (quarantined to the `.corrupt` sidecar) and record-id repeats
  /// (a failed-rotation restore can leave a part behind that is an exact
  /// copy of the primary: ids are storage-unique, so a repeat is always
  /// that leftover — keep the first copy, scrub the rest). When anything
  /// was dropped the segment file is rewritten from the surviving lines
  /// so the NEXT open is clean. Returns the torn/duplicate counts and
  /// the time spent in the heal rewrite.
  static Future<TornDuplicatesRewriteMs> _collectSegmentRecords(
    FileSystem fs,
    String segmentPath,
    List<String> allLines,
    List<SessionRecord?> parsed,
    List<SessionRecord> entries,
    Set<String> seenRecordIds,
  ) async {
    final sw = Stopwatch()..start();
    final goodLines = <String>[allLines.first];
    final tornLines = <String>[];
    var duplicates = 0;
    for (var i = 0; i < parsed.length; i++) {
      final entry = parsed[i];
      if (entry == null) {
        // A malformed line is a torn write: drop the record, keep the raw
        // bytes for the sidecar below. Never fatal.
        tornLines.add(allLines[i + 1]);
        continue;
      }
      if (!seenRecordIds.add(entry.id)) {
        duplicates++;
        continue;
      }
      entries.add(entry);
      goodLines.add(allLines[i + 1]);
    }
    if (duplicates > 0) {
      JsonlSessionStorage.onRotationWarning?.call(
        'session open: dropped $duplicates duplicated record(s) '
        'from ${segmentPath.split('/').last} (a failed-rotation restore '
        'left a segment copy behind)',
      );
    }
    var rewriteMs = 0;
    if (tornLines.isNotEmpty || duplicates > 0) {
      // Forensics sidecar first; read-only storage skips both writes and
      // still loads fine with the torn records simply absent from memory.
      try {
        if (tornLines.isNotEmpty) {
          await fs.appendFile(
            '$segmentPath.corrupt',
            '${tornLines.join('\n')}\n',
          );
        }
        await fs.writeFile(segmentPath, '${goodLines.join('\n')}\n');
        rewriteMs = sw.elapsedMilliseconds;
      } on Object {
        // Read-only storage: the in-memory state is still consistent.
      }
    }
    return (
      torn: tornLines.length,
      duplicates: duplicates,
      rewriteMs: rewriteMs,
    );
  }

  /// Crash/cross-process heal for the rotation window (fa gh-1077
  /// review): rotation spans `rename(primary → part)` + `seed(primary)`
  /// and no per-isolate lock makes that atomic. When the primary is
  /// missing (crash between the two ops) or header-less (a racing
  /// appendFile in another process recreated it), the classic open
  /// would be FATAL even though every record still sits in the parts.
  /// Reseed/prefix the header from the newest part — best effort; a
  /// failed heal falls through to the classic open error below.
  static Future<void> _healPrimarySegmentLocked(
    FileSystem fs,
    String filePath,
    String newestPart,
    SessionIoRetryConfig ioRetry,
  ) async {
    final partHeader = await _segmentHeaderLine(fs, newestPart);
    if (partHeader == null) return;
    String? content;
    try {
      final read = await retryTransientSessionFileIo(
        () => fs.readTextFile(filePath),
        op: 'open',
        path: filePath,
        config: ioRetry,
      );
      content = read.valueOrNull;
    } on Object {
      content = null;
    }
    final fileName = filePath.split(_sessionPathSeparators).last;
    final partName = newestPart.split(_sessionPathSeparators).last;
    try {
      if (content == null) {
        // Crash between the rename and the seed: reseed the primary.
        final seeded = await fs.writeFile(filePath, '$partHeader\n');
        if (seeded.isOk) {
          JsonlSessionStorage.onRotationWarning?.call(
            'session rotation heal: reseeded the missing primary '
            '$fileName from $partName',
          );
        }
        return;
      }
      if (_primaryHeaderValid(content, filePath)) return;
      // A racing append recreated the primary without a header: prefix
      // the header, keep whatever records it already holds.
      final healed = await fs.writeFile(filePath, '$partHeader\n$content');
      if (healed.isOk) {
        JsonlSessionStorage.onRotationWarning?.call(
          'session rotation heal: restored the header of '
          '$fileName from $partName',
        );
      }
    } on Object {
      // Best effort: the open loop reports any remaining damage.
    }
  }

  /// The first non-empty line of a segment file — null when the file
  /// cannot be read, holds none, or the line does not parse as a session
  /// header. Never throws: the heal is best effort, and it must only ever
  /// propagate a header that parses (a corrupted segment first line must
  /// degrade to the classic open error, not become a poison writer).
  static Future<String?> _segmentHeaderLine(FileSystem fs, String path) async {
    try {
      final lines = await fs.readTextLines(path, maxLines: 1);
      final line = lines.valueOrNull?.firstOrNull;
      if (line == null || line.trim().isEmpty) return null;
      return _primaryHeaderValid(line, path) ? line : null;
    } on Object {
      return null;
    }
  }

  /// Whether [content] starts with a valid session header line.
  static bool _primaryHeaderValid(String content, String filePath) {
    final firstLine = content
        .split('\n')
        .firstWhere((l) => l.trim().isNotEmpty, orElse: () => '');
    if (firstLine.isEmpty) return false;
    try {
      parseSessionHeaderLine(firstLine, filePath);
      return true;
    } on Object {
      return false;
    }
  }

  /// Creates a new session file with just the header line.
  static Future<JsonlSessionStorage> create(
    FileSystem fs,
    String filePath, {
    required String cwd,
    required String sessionId,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
    SessionIoRetryConfig ioRetry = const SessionIoRetryConfig(),
    int? rotateBytes,
    Future<void> Function(String primaryPath)? onMutated,
  }) async {
    final header = SessionHeader(
      id: sessionId,
      timestamp: DateTime.now(),
      cwd: cwd,
      parentSessionPath: parentSessionPath,
      metadata: metadata,
    );
    await withSessionFileLock(
      filePath,
      () async {
        _fsOrThrow(
          await retryTransientSessionFileIo(
            () => fs.writeFile(filePath, '${jsonEncode(header.toJson())}\n'),
            op: 'create',
            path: filePath,
            config: ioRetry,
          ),
          'Failed to create session $filePath',
          sessionId: sessionId,
        );
      },
      timeout: ioRetry.ioTimeout,
      sessionId: sessionId,
    );
    return JsonlSessionStorage._(
      fs,
      filePath,
      header,
      [],
      null,
      ioRetry: ioRetry,
      headerLine: jsonEncode(header.toJson()),
      rotateBytes: rotateBytes,
    )..onMutated = onMutated;
  }

  @override
  Future<SessionMetadata> getMetadata() async => _metadata;

  @override
  Future<String?> getLeafId() async {
    // The tracked leaf is healed at load (issue #858) and every append
    // sets a just-written id, so a persisted dangle is unreachable; the
    // alarm below can only fire on a caller-mutated id (issue #1114).
    final leafId = _currentLeafId;
    if (leafId != null && !_byId.containsKey(leafId)) {
      throw SessionException(
        'Entry $leafId not found',
        code: SessionErrorCode.invalidSession,
      );
    }
    return leafId;
  }

  @override
  Future<void> setLeafId(String? leafId) async {
    if (leafId != null && !_byId.containsKey(leafId)) {
      throw SessionException(
        'Entry $leafId not found',
        code: SessionErrorCode.notFound,
      );
    }
    final record = LeafRecord(
      id: generateSessionEntryId(_byId),
      parentId: _currentLeafId,
      timestamp: DateTime.now(),
      targetId: leafId,
    );
    await appendEntry(record);
  }

  @override
  Future<String> createEntryId() async => generateSessionEntryId(_byId);

  @override
  Future<void> appendEntry(SessionRecord record) async {
    // Serialize with every other writer of this file (other appends, an
    // open-time heal rewrite, creation) so concurrent persistence bursts —
    // message records landing while subagent-registry snapshots flush —
    // can never interleave their byte ranges mid-record.
    // Encode once: the same line feeds the rotation size math and the
    // append itself (records reach ~0.75 MB — two serializations per
    // append, inside the file lock, was measurable). Issue #2509: inline
    // image payloads land in the registry beside the file first, so the
    // line carries imageRef blocks (an inline fallback keeps persistence
    // alive when registry IO fails).
    final line = await encodeRecordLine(record, fs: _fs, filePath: _filePath);
    var chainMutated = false;
    await withSessionFileLock(
      _filePath,
      () async {
        // Segment rotation + hard cap ride the same lock as the append so a
        // concurrent reader never sees a segment mid-rotation. UTF-8 bytes,
        // not UTF-16 code units: the caps guard an on-disk byte limit.
        chainMutated = await _rotateIfNeededLocked(
          utf8.encode(line).length + 1,
        );
        // Issue #427: a transient ENOENT on the record append (the
        // submit-death path) rides a short capped retry instead of losing
        // the record; exhaustion still fails as a named SessionException.
        // Issue #2248: the whole locked envelope is bounded by ioTimeout —
        // a hung open/write fails the append named (AC2) instead of
        // wedging the turn.
        _fsOrThrow(
          await retryTransientSessionFileIo(
            () => _fs.appendFile(_filePath, '$line\n'),
            op: 'append',
            path: _filePath,
            config: _ioRetry,
          ),
          'Failed to append session entry ${record.id}',
          sessionId: _metadata.id,
        );
      },
      timeout: _ioRetry.ioTimeout,
      sessionId: _metadata.id,
    );
    if (chainMutated) {
      // Issue #2053 AC6: the rotation/restore hook fires only AFTER the
      // record landed, so the index sees the post-append stats (firing it
      // mid-append would record the just-reseeded primary's size, which
      // the very next byte of the append invalidates).
      await _fireMutated();
    }
    _entries.add(record);
    _byId[record.id] = record;
    updateSessionLabelCache(_labelsById, record);
    _currentLeafId = leafIdAfterSessionRecord(record);
  }

  /// Rotates the active segment when it has grown past the rotate
  /// threshold, then enforces the hard cap by dropping the OLDEST records
  /// of the active segment. Best effort in both directions: any failure
  /// falls through to the plain (unbounded) append — persistence must
  /// never fail because housekeeping could not run. [incomingBytes] is
  /// the encoded UTF-8 size of the record about to be appended. Returns
  /// whether the segment chain was MUTATED (rotated or restored) — the
  /// caller fires the #2053 onMutated hook after the append lands.
  Future<bool> _rotateIfNeededLocked(int incomingBytes) async {
    if (!await _recoverHeaderLineLocked()) return false;
    final headerLine = _headerLine;
    if (headerLine == null) return false; // unreachable after recovery
    final size = await _sessionFileSize();
    if (size == null) return false;
    var mutated = false;
    var active = size;
    if (active >= _rotateBytes && !_rotationSuspended) {
      active = await _rotateSegmentLocked(size, headerLine);
      mutated = true;
    }
    if (active + incomingBytes > _hardCapBytes) {
      await _truncateOldestLocked(incomingBytes);
    }
    return mutated;
  }

  /// Rotation needs a header line to seed the next segment; when the
  /// storage did not retain one, recover it from disk once. False when
  /// it cannot be recovered — the caller keeps the plain append path.
  Future<bool> _recoverHeaderLineLocked() async {
    if (_headerLine != null) return true;
    final line = await _segmentHeaderLine(_fs, _filePath);
    if (line == null) return false;
    _headerLine = line;
    return true;
  }

  /// Renames the primary to the next `.part-NN` sibling and seeds a fresh
  /// primary with just the header. Returns the new (header-only) size, or
  /// [preCallSize] when the rotation could not complete — the caller then
  /// still applies the hard cap to the un-rotated segment. [headerLine]
  /// arrives already recovered (the caller runs [_recoverHeaderLineLocked]
  /// first), so the callee carries no extra null branch.
  Future<int> _rotateSegmentLocked(int preCallSize, String headerLine) async {
    final partPath = sessionPartPath(_filePath, _nextPartSeq());
    var renamed = false;
    if (_fs is RenamableFileSystem) {
      final result = await (_fs as RenamableFileSystem).renamePath(
        _filePath,
        partPath,
      );
      renamed = result.isOk;
    }
    if (!renamed) {
      // No atomic-rename capability (or the rename failed): copy the
      // segment out, then truncate the primary in place.
      try {
        final content = await _fs.readTextFile(_filePath);
        final text = content.valueOrNull;
        if (text == null) return preCallSize;
        final written = await _fs.writeFile(partPath, text);
        if (written.isErr) return preCallSize;
      } on Object {
        return preCallSize;
      }
    }
    // gh-1077 review: a rotated session is a new on-disk format for
    // pre-rotation builds (they read only the primary and crash on the
    // severed parent chain or silently miss archived records). Stamp the
    // rotated-format version into the header line — it rides verbatim
    // into every segment from here on, so an older binary fails at
    // header parse with a clear "unsupported session version".
    final rotatedLine = _rotatedHeaderLine(headerLine);
    if (rotatedLine != null) {
      _headerLine = rotatedLine;
      await _markSegmentRotatedLocked(partPath, rotatedLine);
    }
    final seeded = await retryTransientSessionFileIo(
      () => _fs.writeFile(_filePath, '${rotatedLine ?? headerLine}\n'),
      op: 'rotate',
      path: _filePath,
      config: _ioRetry,
    );
    if (seeded.isErr) {
      // The primary must exist (appendFile alone would recreate it without
      // a header and the next open would fail). Restore it from the part.
      try {
        final content = await _fs.readTextFile(partPath);
        final text = content.valueOrNull;
        if (text != null) {
          final restored = await _fs.writeFile(_filePath, text);
          if (restored.isOk) {
            // The part is now an exact copy of the restored primary.
            // Deleting it would route around the session-deletion gate
            // (AC3: session_repo is the only remove site); instead the
            // open path dedupes repeated record ids across segments, so
            // the leftover copy is harmless — and self-scrubbing: the
            // open rewrite drops the duplicated lines.
            onRotationWarning?.call(
              'session rotation: could not seed a fresh primary '
              '($_filePath) — restored the pre-rotation segment',
            );
            // Issue #2053: the restore rewrote the primary's bytes — the
            // caller fires the onMutated hook after the append lands (the
            // chain was mutated), so the index sees post-append stats.
            return preCallSize;
          }
        }
      } on Object {
        // fall through to the warning below
      }
      onRotationWarning?.call(
        'session rotation: primary $_filePath missing a header — the next '
        'open heals it from the newest part (gh-1077)',
      );
      return preCallSize;
    }
    onRotationWarning?.call(
      'session rotation: ${_filePath.split('/').last} -> '
      '${partPath.split('/').last}',
    );
    return utf8.encode(rotatedLine ?? headerLine).length + 1;
  }

  /// The header line stamped with [SessionHeader.rotatedVersion]. Null
  /// when the line does not decode — rotation then keeps the unmarked
  /// header (best effort; the format is otherwise unchanged).
  static String? _rotatedHeaderLine(String headerLine) {
    try {
      final json = jsonDecode(headerLine);
      if (json is! Map<String, dynamic>) return null;
      json['version'] = SessionHeader.rotatedVersion;
      return jsonEncode(json);
    } on Object {
      return null;
    }
  }

  /// Stamps the just-archived segment's header copy with the rotated
  /// marker too: the heal seeds future primaries from part headers, so
  /// the marker must ride along. Best effort — a failed stamp leaves a
  /// version-3 part header, which a later heal simply propagates.
  Future<void> _markSegmentRotatedLocked(
    String partPath,
    String rotatedLine,
  ) async {
    try {
      final content = await _fs.readTextFile(partPath);
      final text = content.valueOrNull;
      if (text == null) return;
      final lines = text.split('\n');
      if (lines.isEmpty) return;
      lines[0] = rotatedLine;
      await _fs.writeFile(partPath, lines.join('\n'));
    } on Object {
      // Best effort — see the docstring.
    }
  }

  /// Drops the oldest records of the ACTIVE segment (never the header,
  /// never the newest record) until the segment plus the incoming record
  /// fits the hard cap. Rewrites the file in place; a no-op on any error.
  /// The in-memory index is pruned in step with the rewrite — a stale
  /// index masked the severed parent chain until the next open.
  Future<void> _truncateOldestLocked(int incomingBytes) async {
    try {
      final read = await _fs.readTextFile(_filePath);
      final text = read.valueOrNull;
      if (text == null) return;
      final lines = [
        for (final line in text.split('\n'))
          if (line.trim().isNotEmpty) line,
      ];
      // header + at most one record — nothing safe to drop.
      if (lines.length <= 2) return;
      final budget = _hardCapBytes - incomingBytes;
      var kept = _lineBytes(lines.first) + _lineBytes(lines.last);
      var keepFrom = lines.length - 1;
      for (var i = lines.length - 2; i >= 1; i--) {
        final lineSize = _lineBytes(lines[i]);
        if (kept + lineSize > budget) break;
        kept += lineSize;
        keepFrom = i;
      }
      final dropped = keepFrom - 1;
      if (dropped <= 0) return;
      final written = await _fs.writeFile(
        _filePath,
        '${[lines.first, ...lines.sublist(keepFrom)].join('\n')}\n',
      );
      if (written.isOk) {
        _pruneDroppedRecords(lines.sublist(1, keepFrom));
        onRotationWarning?.call(
          'session hard cap $_hardCapBytes: dropped $dropped oldest '
          'record(s) from ${_filePath.split('/').last} to fit the '
          'incoming one',
        );
      }
    } on Object {
      // Best effort: never fail the append because of the cap.
    }
  }

  /// On-disk size of one JSONL line (UTF-8 bytes + the newline) — the
  /// caps guard an on-disk byte limit, so UTF-16 code units (up to 3x
  /// smaller for CJK/emoji) would undercount.
  static int _lineBytes(String line) => utf8.encode(line).length + 1;

  /// The record ids encoded in [droppedLines]; a torn line contributes
  /// nothing (it left nothing in the index either).
  static Set<String> _droppedRecordIds(List<String> droppedLines) {
    final ids = <String>{};
    for (final line in droppedLines) {
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map && decoded['id'] is String) {
          ids.add(decoded['id'] as String);
        }
      } on Object {
        // Not a whole JSON line — nothing indexed under it.
      }
    }
    return ids;
  }

  /// Keeps the in-memory index in step with a hard-cap truncation: the
  /// dropped records leave `_entries`/`_byId` (and the label cache) so
  /// the resident storage and a reopened one agree. A dropped leaf
  /// pointer is recomputed by replaying the surviving records, exactly
  /// like the open path does.
  void _pruneDroppedRecords(List<String> droppedLines) {
    final droppedIds = _droppedRecordIds(droppedLines);
    if (droppedIds.isEmpty) return;
    _entries.removeWhere((entry) => droppedIds.contains(entry.id));
    for (final id in droppedIds) {
      _byId.remove(id);
    }
    _labelsById.clear();
    for (final entry in _entries) {
      updateSessionLabelCache(_labelsById, entry);
    }
    final leaf = _currentLeafId;
    if (leaf != null && !_byId.containsKey(leaf)) {
      String? recomputed;
      for (final entry in _entries) {
        recomputed = leafIdAfterSessionRecord(entry);
      }
      _currentLeafId = recomputed;
    }
  }

  /// Size of the active segment in bytes; null when the backend cannot
  /// stat (rotation degrades to the plain append).
  Future<int?> _sessionFileSize() async {
    try {
      final info = await _fs.fileInfo(_filePath);
      return info.valueOrNull?.size;
    } on Object {
      return null;
    }
  }

  int _nextPartSeq() {
    var seq = _partSeq;
    _partSeq = seq + 1;
    return seq;
  }

  /// Lists the `<primary>.part-NN` siblings in rotation order, plus the
  /// highest sequence number seen. Returns null when the listing itself
  /// failed — callers must FAIL CLOSED (an invisible existing part plus
  /// a reset sequence would retarget `.part-0001`, and rename overwrites).
  static Future<PartsMaxSeq?> _listSessionParts(
    FileSystem fs,
    String filePath,
  ) async {
    final dir = _sessionDirOf(filePath);
    final baseName = _sessionBaseName(filePath);
    try {
      final listing = await fs.listDir(dir ?? '.');
      final files = listing.valueOrNull;
      if (files == null) return null;
      final seqs = <int>[];
      for (final file in files) {
        final seq = _parseSessionPartSeq(file.name, baseName);
        if (seq != null) seqs.add(seq);
      }
      seqs.sort();
      final prefix = _sessionDirPrefix(filePath);
      return (
        parts: [
          for (final seq in seqs) '$prefix${sessionPartPath(baseName, seq)}',
        ],
        maxSeq: seqs.isEmpty ? 0 : seqs.last,
      );
    } on Object {
      return null;
    }
  }

  @override
  Future<SessionRecord?> getEntry(String id) async => _byId[id];

  @override
  Future<List<SessionRecord>> findEntries(String type) async {
    return [
      for (final entry in _entries)
        if (entry.type == type) entry,
    ];
  }

  @override
  Future<String?> getLabel(String id) async => _labelsById[id];

  @override
  Future<List<SessionRecord>> getPathToRoot(String? leafId) async {
    if (leafId == null) return [];
    final path = <SessionRecord>[];
    // A dangling leaf is healed at load (issue #858), so an unknown id
    // here is a caller bug (issue #1114): fail loudly.
    var current = _byId[leafId];
    if (current == null) {
      throw SessionException(
        'Entry $leafId not found',
        code: SessionErrorCode.notFound,
      );
    }
    var walked = 0;
    while (current != null) {
      // gh-2178 quarantine: a degraded record is treated as ABSENT on
      // the branch — excluded from the path, never a fatal walk — while
      // its children stay usable (the walk continues through its own
      // parentId, the same semantics the hard-cap drops give #1114).
      if (!current.timestampDegraded) path.add(current);
      // An adversarial file can carry a parentId cycle (a→b→a); a
      // legitimate root path can never exceed the record count, so stop
      // there instead of spinning (issue #858 round-1 review). The guard
      // counts WALKED records, not path entries — an all-degraded cycle
      // must terminate too.
      if (++walked > _entries.length) break;
      final parentId = current.parentId;
      if (parentId == null) break;
      final parent = _byId[parentId];
      if (parent == null) {
        // A missing parent is a hole, not a fatal corruption: hard-cap
        // truncation (#1114) drops the oldest records by design, and a
        // quarantined/torn mid-file line can take a parent with it
        // (#858). Stop the walk and return the partial path — what
        // WindowedSessionStorage already does at the window edge —
        // instead of crashing every branch walk (auto_compactor,
        // task_executor, …) of a resumed session.
        break;
      }
      current = parent;
    }
    return path.reversed.toList();
  }

  @override
  Future<List<SessionRecord>> getEntries() async => [..._entries];
}
