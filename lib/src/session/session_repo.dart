/// Session repository: creates, lists, opens, deletes, and forks JSONL
/// sessions on top of a [FileSystem], managing session ids and paths per
/// pi's on-disk scheme.
///
/// Ported from pi-mono `packages/agent/src/harness/session/jsonl-repo.ts`
/// (`JsonlSessionRepo`) and `repo-utils.ts`. Layout:
/// `<sessionsRoot>/<--encoded-cwd-->/<timestamp>_<sessionId>.jsonl`.
library;

import 'dart:async';
import 'dart:convert' as json_conv;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../env/execution_env.dart';
import '../env/session_parse_executor.dart';
import '../exceptions.dart';
import '../types.dart' show Message;
import '../session_io_retry.dart';
import '../session_retention.dart' show sessionIdFromSessionPath;
import 'session_chunk_reader.dart';
import '../session_listing_index.dart';
import 'record_quarantine.dart' show parseRecordTimestamp;
import 'session_record.dart';
import 'session_search.dart';
import 'session_storage.dart';
import 'windowed_session_storage.dart';
import 'attach/session_presence.dart';
import 'session_tree.dart';
import 'uuid.dart';

typedef FilesPartPrimaries = ({
  List<FileInfo> files,
  Set<String> partPrimaries,
});
typedef FingerprintSpanPair = (int, int);
typedef EntriesSessionsMutated = ({
  List<SessionListingIndexEntry> entries,
  List<SessionMetadata> sessions,
  bool mutated,
});

/// Where a fork cut point sits relative to [JsonlSessionRepo.fork]'s
/// `entryId`.
enum ForkPosition {
  /// The fork contains everything *before* the entry (which must be a user
  /// message) — i.e. the conversation is rewound to re-ask it.
  before,

  /// The fork contains the entry itself and everything before it.
  at,
}

/// Options for [JsonlSessionRepo.create].
///
/// Ported from pi's `JsonlSessionCreateOptions`.
final class JsonlSessionCreateOptions {
  /// Creates [JsonlSessionCreateOptions].
  const JsonlSessionCreateOptions({
    required this.cwd,
    this.id,
    this.parentSessionPath,
    this.metadata,
    this.rotateBytes,
  });

  /// Working directory the session belongs to (determines its directory).
  final String cwd;

  /// Explicit session id; a fresh uuidv7 is generated when omitted.
  final String? id;

  /// Path of the parent session (set automatically by [JsonlSessionRepo.fork]).
  final String? parentSessionPath;

  /// Free-form application metadata written to the header.
  final Map<String, dynamic>? metadata;

  /// Rotation threshold override for the created session's storage (the
  /// shipped default rides [kSessionSegmentRotateBytes]). Tests shrink it
  /// to exercise the append-driven rotation path without gigabyte appends;
  /// production callers leave it null.
  final int? rotateBytes;
}

/// The repository contract for sessions.
///
/// Ported from pi's `SessionRepo` (specialized to JSONL metadata/options).
abstract interface class SessionRepo {
  /// Creates a new session.
  Future<Session> create(JsonlSessionCreateOptions options);

  /// Opens an existing session from its metadata. With [windowed] only
  /// the header plus the newest chunk are materialized; with
  /// [wholeFileOnly] the full open takes the classic whole-file read even
  /// on a ranged filesystem (error-recovery fallbacks: a retry after a
  /// ranged-read failure must not depend on that capability again).
  Future<Session> open(
    SessionMetadata metadata, {
    bool windowed = false,
    bool wholeFileOnly = false,
  });

  /// Lists stored sessions, newest first; [cwd] filters to one directory.
  ///
  /// gh-2864: the default listing EXCLUDES archived sessions — every
  /// normal surface (lists, picker, resume) hides them by construction.
  /// Archived management uses the explicit [listArchived] complement.
  Future<List<SessionMetadata>> list({String? cwd});

  /// Lists ONLY the archived sessions (gh-2864), newest first; [cwd]
  /// filters to one directory. Together with [list] it partitions the
  /// store: a session is in exactly one of the two listings.
  Future<List<SessionMetadata>> listArchived({String? cwd});

  /// Deletes a session file.
  ///
  /// Issue #522: the delete is journaled (who/what/when into the root's
  /// `session_ops.journal`), soft (the file moves into `<root>/.trash/`),
  /// and refused with [SessionErrorCode.liveSession] while a fresh
  /// presence row exists for the session — unless the deleting process
  /// owns that row. [actor] names the calling flow for the journal.
  Future<void> delete(SessionMetadata metadata, {String actor = 'unknown'});

  /// Forks [source] into a new session containing a prefix of its tree.
  ///
  /// When [entryId] is given, the fork contains the branch ending at that
  /// entry ([ForkPosition.at]) or everything before it, which requires the
  /// entry to be a user message ([ForkPosition.before], the default).
  Future<Session> fork(
    SessionMetadata source, {
    required String cwd,
    String? entryId,
    ForkPosition position,
    String? id,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
  });
}

/// Both separators, aligned with `JsonlSessionStorage`: Windows listings
/// use backslashes while path joins in this repository use '/'. These keys
/// are comparison-only; filesystem operations keep the backend's own paths.
final _sessionPathSeparators = RegExp(r'[/\\]');

String _sessionPathKey(String path) =>
    path.replaceAll(_sessionPathSeparators, '/');

String _encodeCwd(String cwd) {
  final normalized = cwd.replaceAll(RegExp(r'[/\\]+$'), '');
  final bare = normalized.replaceFirst(RegExp(r'^[/\\]'), '');
  // Reversible escaping (gh-1744): separators still flatten to `-`, but a
  // literal `-` must not be mistaken for one, so it (and every character
  // the decoder treats specially) rides percent-escapes BEFORE the
  // separator flattening. Paths without any of them encode
  // byte-identically to the legacy scheme, keeping existing on-disk slug
  // folders and pi's layout stable.
  final escaped = bare
      .replaceAll('%', '%25')
      .replaceAll('-', '%2D')
      .replaceAll(':', '%3A')
      .replaceAll(RegExp(r'[/\\]'), '-');
  return '--$escaped--';
}

/// The per-project directory slug used under the sessions root
/// (`/work` → `--work--`). Public so sibling stores (e.g. the messaging
/// fabric root) colocate with the project's sessions.
String encodeSessionCwd(String cwd) => _encodeCwd(cwd);

/// The escape sequences [decodeSessionCwd] understands. `%2D` (a literal
/// hyphen) is what makes the scheme reversible: without it, hyphens in
/// directory names decoded as path separators (gh-1744).
final RegExp _slugEscape = RegExp(r'%([0-9A-Fa-f]{2})');

/// Whether [inner] carries a reversible escape — the marker that the slug
/// was written by the reversible encoder and must not go through the
/// legacy lossy split.
bool _hasReversibleEscape(String inner) => _slugEscape
    .allMatches(inner)
    .any(
      (m) => switch (m.group(1)) {
        final captured? => const {
          '25',
          '2D',
          '2F',
          '5C',
          '3A',
        }.contains(captured.toUpperCase()),
        _ => false,
      },
    );

/// Undoes [_encodeCwd]'s percent-escapes in one segment. Unknown `%XX`
/// sequences stay literal (legacy text).
String _unescapeSlugPart(String part) => part.replaceAllMapped(
  _slugEscape,
  (m) => switch (m.group(1)?.toUpperCase()) {
    '25' => '%',
    '2D' => '-',
    '2F' => '/',
    '5C' => r'\',
    '3A' => ':',
    // Unknown %XX stays literal (legacy text); the regex always has a
    // match body, so the fallback only covers the impossible null group.
    _ => m.group(0) ?? part.substring(m.start, m.end),
  },
);

/// Reverses [encodeSessionCwd]: `--Users-Uladzimir_Klyshevich-git-dm.ai--`
/// → `/Users/Uladzimir_Klyshevich/git/dm.ai`.
///
/// Slugs written by the reversible encoder (they carry `%2D`-style
/// escapes, gh-1744) decode exactly; legacy escape-free slugs keep the
/// historic lossy split-on-hyphen decode so existing on-disk folders stay
/// readable.
///
/// Second legacy ambiguity class (gh-1744 review): the reversible marker
/// is "the slug carries a recognized `%XX` escape", so a legacy folder
/// whose name legitimately contained escape-like TEXT flips its decode —
/// `%2D`, `%2F`, `%5C`, `%3A` and `%25` present in legacy slug text now
/// unescape (e.g. `--tmp-a%2Fb--` decoded literally before this change,
/// and decodes to `/tmp/a/b` now; `--tmp-a%2Db--` → `/tmp/a-b`;
/// `--tmp-a%25b--` → `/tmp/a%b`). Impact is bounded: the decode only
/// feeds the messaging `directory()` cwd fallback — the registry's exact
/// cwd is preferred — and a wrong fallback cwd is refused by name in
/// [launchMailboxWake] instead of crashing the wake.
///
/// Returns `null` if [slug] is not wrapped in `--` or decodes to an empty path.
String? decodeSessionCwd(String slug) {
  if (slug.length < 4 || !slug.startsWith('--') || !slug.endsWith('--')) {
    return null;
  }
  final inner = slug.substring(2, slug.length - 2);
  if (inner.isEmpty) return null;
  final reversible = _hasReversibleEscape(inner);
  final parts = inner.split('-');
  if (parts.isEmpty || parts.any((p) => p.isEmpty)) return null;
  if (!reversible) return '/${parts.join('/')}';
  return '/${parts.map(_unescapeSlugPart).join('/')}';
}

/// Creates a new session id (time-ordered uuidv7).
String createSessionId() => uuidv7();

/// CLI/library activity order: file mtime first, creation time as tiebreak.
/// Kept for /resume and /sessions compatibility — the sidebar has its own
/// last-message comparator below.
int compareSessionActivity(SessionMetadata a, SessionMetadata b) {
  final aTime = a.lastUpdatedAt ?? a.createdAt;
  final bTime = b.lastUpdatedAt ?? b.createdAt;
  final result = bTime.compareTo(aTime);
  if (result != 0) return result;
  return b.createdAt.compareTo(a.createdAt);
}

/// Sidebar order: newest USER/ASSISTANT message, never open/hydration mtime.
/// Creation time and id make the order total and deterministic.
int compareSessionLastMessage(SessionMetadata a, SessionMetadata b) {
  final aTime = a.lastMessageAt ?? a.createdAt;
  final bTime = b.lastMessageAt ?? b.createdAt;
  final result = bTime.compareTo(aTime);
  if (result != 0) return result;
  final created = b.createdAt.compareTo(a.createdAt);
  if (created != 0) return created;
  return a.id.compareTo(b.id);
}

/// Orders sessions for display (issue #83): sessions from the [currentCwd]
/// folder first, then sessions from every other folder; each group
/// newest-activity first. [JsonlSessionRepo.list] stays plain activity
/// order so `/resume` keeps its most-recent-anywhere semantics.
List<SessionMetadata> sortSessionsCurrentFolderFirst(
  List<SessionMetadata> sessions,
  String? currentCwd,
) {
  final sorted = [...sessions]..sort(compareSessionActivity);
  if (currentCwd == null || currentCwd.isEmpty) return sorted;
  return [
    ...sorted.where((m) => m.cwd == currentCwd),
    ...sorted.where((m) => m.cwd != currentCwd),
  ];
}

/// One directory-walk snapshot of a sessions root, shared by the cold
/// scan and the indexed listing (issue #2053): the `.jsonl` primary
/// segments in walk order, their per-directory buckets (the fingerprint
/// terms are computed from these), and the set of primary paths whose
/// directory listing showed `.part-` segment siblings (AC8's segment
/// discovery without per-session `listDir` calls).
final class _RootWalk {
  _RootWalk({
    required this.files,
    required this.filesByDir,
    required this.partPrimaries,
  });

  /// Every `.jsonl` session file (primary segments only), breadth-first
  /// walk order — the same order the pre-#2053 cold scan read headers in.
  final List<FileInfo> files;

  /// Absolute directory path → the `.jsonl` files listed in it (possibly
  /// empty — a session-free directory still contributes `count: 0` terms
  /// to the fingerprint).
  final Map<String, List<FileInfo>> filesByDir;

  /// Primary file paths with at least one `.part-NN` sibling.
  final Set<String> partPrimaries;
}

/// JSONL session repository on top of a [FileSystem].
///
/// Ported from pi's `JsonlSessionRepo`. Layout: sessions are stored under
/// [sessionsRoot] grouped by working directory:
/// `<sessionsRoot>/<--encoded-cwd-->/<timestamp>_<sessionId>.jsonl`.
/// The session's original working directory is kept in the file header
/// ([SessionMetadata.cwd]) so a session can be resumed from any launch folder
/// while preserving its project scope.
final class JsonlSessionRepo implements SessionRepo {
  /// Creates a [JsonlSessionRepo] storing sessions under [sessionsRoot].
  /// [parseExecutor] moves record parsing off the calling isolate for
  /// [open] (issue #199); `null` keeps the inline batched path (web).
  /// [ioRetry] wires the transient-ENOENT retry of session-file opens,
  /// creations and appends (issue #427); hosts pass their diagnostic log
  /// sink to see one `session_io_retry` line per retry.
  JsonlSessionRepo({
    required this._fs,
    required String sessionsRoot,
    this._parseExecutor,
    this._ioRetry = const SessionIoRetryConfig(),
    this.timingLog,
    this.presenceStore,
    this.processId,
    this.maxTrashCopyBytes = defaultMaxTrashCopyBytes,
    this.persistTransform,
    this.persistListingIndex = true,
    DateTime Function()? now,
  }) : _sessionsRootInput = sessionsRoot,
       now = now ?? DateTime.now;

  final FileSystem _fs;

  /// Read-only filesystem view for metadata-only projections (session
  /// catalog). Repository mutations still go through this repo.
  FileSystem get fileSystem => _fs;

  final String _sessionsRootInput;
  String? _sessionsRoot;
  final SessionParseExecutor? _parseExecutor;

  /// Optional resume-timing sink (session-open diagnostics): threaded into
  /// both storage open paths; `null` keeps opens byte-identical.
  final SessionTimingLogger? timingLog;

  /// Transient-ENOENT retry wiring (issue #427) threaded into every
  /// session-file open/create this repo performs.
  final SessionIoRetryConfig _ioRetry;

  /// Live-session presence (issue #522): when set, `delete` refuses any
  /// session with a fresh heartbeat unless the deleting process owns the
  /// registration (its own pid).
  final SessionPresenceStore? presenceStore;

  /// The host process id, journaled as the deletion culprit and matched
  /// against presence rows for the self-ownership exemption. Null (web)
  /// treats every live row as foreign.
  final int? processId;

  /// Clock seam for journal timestamps and trash file stamps (tests).
  final DateTime Function() now;

  /// gh-1952 review: the record-write mask threaded into every session
  /// this repo creates/opens — hosts with a redaction pipeline pass
  /// `persistRedactMessage`-shaped transforms so appended records never
  /// carry raw secrets in `toolCalls[].arguments`. `null` (read-only
  /// repos, tools, imports) keeps appends byte-identical.
  final Message Function(Message message)? persistTransform;

  /// Issue #2053: whether [list] maintains the persisted listing index
  /// (`<root>/.listing-index.json`) and serves warm boots from it. On by
  /// default — the sidecar is a cache validated against the directory
  /// walk on every read, so disabling it only re-earns the per-file
  /// header reads of the pre-#2053 cold path. Hosts that must leave the
  /// sessions root byte-frozen (read-only embeds, goldens) pass false.
  final bool persistListingIndex;

  /// The persisted listing index store (stateless; one sidecar per root).
  static const SessionListingIndexStore _listingIndexStore =
      SessionListingIndexStore();

  /// Header-read concurrency for [list] (issue #199): bounded so 500+
  /// sessions never exhaust fds; ≥ 2 so latency overlaps (E4 pins the VM
  /// floor at 2 cores).
  static const int _listConcurrency = 16;

  /// Trash-copy budget for the rename-less copy+delete fallback (issue
  /// #863 review): the fallback has no streaming write on the [FileSystem]
  /// interface, so it stages the whole trash copy in RAM. Sessions over
  /// this size refuse the delete instead of spiking memory by the full
  /// file size — on exactly the low-RAM web/mobile shells that run
  /// rename-less backends. Mirrors the app-side load budget (64 MiB).
  static const int defaultMaxTrashCopyBytes = 64 * 1024 * 1024;

  /// The configured trash-copy budget (see [defaultMaxTrashCopyBytes]).
  final int maxTrashCopyBytes;

  Future<String> _getSessionsRoot() async {
    final cached = _sessionsRoot;
    if (cached != null) return cached;
    final resolved = _fsOrThrow(
      await _fs.absolutePath(_sessionsRootInput),
      'Failed to resolve sessions root $_sessionsRootInput',
    );
    _sessionsRoot = resolved;
    return resolved;
  }

  Future<String> _createSessionFilePath(
    String sessionId,
    DateTime timestamp,
    String cwd,
  ) async {
    final safeTimestamp = timestamp.toIso8601String().replaceAll(
      RegExp(r'[:.]'),
      '-',
    );
    return _fsOrThrow(
      await _fs.joinPath([
        await _getSessionsRoot(),
        encodeSessionCwd(cwd),
        '${safeTimestamp}_$sessionId.jsonl',
      ]),
      'Failed to resolve session file path for $sessionId',
    );
  }

  T _fsOrThrow<T>(Result<T, FileError> result, String message) =>
      switch (result) {
        Ok<T, FileError>(:final value) => value,
        Err<T, FileError>(:final error) => throw SessionException(
          '$message: ${error.message}',
          code: error.code == FileErrorCode.notFound
              ? SessionErrorCode.notFound
              : SessionErrorCode.storage,
          cause: error,
        ),
      };

  @override
  Future<Session> create(JsonlSessionCreateOptions options) async {
    final id = options.id ?? createSessionId();
    final createdAt = DateTime.now();
    final sessionsRoot = await _getSessionsRoot();
    final cwdDir = _fsOrThrow(
      await _fs.joinPath([sessionsRoot, encodeSessionCwd(options.cwd)]),
      'Failed to resolve session directory for ${options.cwd}',
    );
    _fsOrThrow(
      await _fs.createDir(cwdDir, recursive: true),
      'Failed to create session directory for ${options.cwd}',
    );
    final filePath = await _createSessionFilePath(id, createdAt, options.cwd);
    final storage = await JsonlSessionStorage.create(
      _fs,
      filePath,
      cwd: options.cwd,
      sessionId: id,
      parentSessionPath: options.parentSessionPath,
      metadata: options.metadata,
      ioRetry: _ioRetry,
      rotateBytes: options.rotateBytes,
      onMutated: _onSegmentsMutated,
    );
    // Issue #2053 AC6: the writer path keeps the persisted listing index
    // fresh in the same operation — the new session enters the sidecar
    // here (best effort: a failed index write self-heals on the next
    // listing's fingerprint check).
    await _indexUpsertCreated(
      filePath,
      id: id,
      cwd: options.cwd,
      createdAt: createdAt,
      parentSessionPath: options.parentSessionPath,
      metadata: options.metadata,
    );
    return Session(storage, persistTransform: persistTransform);
  }

  @override
  /// Opens a session. With [windowed] (the app's chat path, issue #135)
  /// only the header plus the newest chunk are materialized — older
  /// records page in on demand through the returned [Session]'s
  /// [WindowedSessionStorage]; small sessions load completely either way.
  /// The default full open reads the whole file (CLI, tools, migrations).
  /// [wholeFileOnly] forces the classic whole-file read even on a ranged
  /// filesystem — the error-recovery fallback contract: after a
  /// ranged-read failure the retry must not ride the same capability.
  Future<Session> open(
    SessionMetadata metadata, {
    bool windowed = false,
    bool wholeFileOnly = false,
  }) async {
    final exists = _fsOrThrow(
      await _fs.exists(metadata.path),
      'Failed to check session ${metadata.path}',
    );
    if (!exists) {
      throw SessionException(
        'Session not found: ${metadata.path}',
        code: SessionErrorCode.notFound,
      );
    }
    // Resume-timing caller attribution: full opens on big sessions are the
    // expensive kind — the log must name who asked (issue: slow resume
    // investigation). Windowed opens stay caller-less (they are cheap).
    final log = timingLog;
    if (!windowed && log != null) {
      final frames = StackTrace.current
          .toString()
          .split('\n')
          .where((l) => !l.contains('session_repo.dart'))
          .take(3)
          .map((l) => l.trim())
          .join(' <- ');
      log.call(
        'resume_timing open-caller file=${metadata.path.split('/').last} $frames',
      );
    }
    return Session(
      windowed
          ? await WindowedSessionStorage.open(
              _fs,
              metadata.path,
              parseExecutor: _parseExecutor,
              ioRetry: _ioRetry,
              timingLog: timingLog,
            )
          : await JsonlSessionStorage.open(
              _fs,
              metadata.path,
              parseExecutor: _parseExecutor,
              ioRetry: _ioRetry,
              timingLog: timingLog,
              wholeFileOnly: wholeFileOnly,
              onMutated: _onSegmentsMutated,
            ),
      // The repo backs the session's raw custom-record scan (the
      // obligations ledger's below-the-tail fallback, #488 class).
      customRecordScan: (types) => readCustomRecordsOfType(metadata, types),
      persistTransform: persistTransform,
    );
  }

  @override
  Future<List<SessionMetadata>> list({String? cwd}) =>
      _listSessions(cwd: cwd, archived: false);

  /// The archived-only listing (gh-2864): the explicit archived-management
  /// query behind Settings → Archived sessions and `fa session list
  /// --archived`. [list] is its exact complement — together they
  /// partition the store (a session is in exactly one of the two).
  @override
  Future<List<SessionMetadata>> listArchived({String? cwd}) =>
      _listSessions(cwd: cwd, archived: true);

  /// The one listing pass behind [list] and [listArchived]: collect,
  /// optionally filter by cwd, sort, then keep only the sessions whose
  /// newest `session_archived` flag matches [archived]. Default listings
  /// (archived: false) hide archived sessions — the filter lives HERE so
  /// every existing consumer (CLI lists/picker/resume, app sidebar,
  /// CloudSessionRepo delegation) hides them without per-caller edits.
  Future<List<SessionMetadata>> _listSessions({
    String? cwd,
    required bool archived,
  }) async {
    debugOnListingPass?.call();
    // Issue #2248 (border case): a wholesale-failure sweep logged one
    // `session_list_skip` PER directory — 80+ lines in 9s during the
    // incident. Per pass: the FIRST skip logs in full; the rest count.
    // One summary line lands at pass end, so the flood reads as one row.
    _listSkipLogged = false;
    _listSkipSuppressed = 0;
    try {
      final sessions = await _collectRootSessions();
      if (cwd != null) {
        sessions.retainWhere((m) => m.cwd == cwd);
      }
      sessions.sort(compareSessionActivity);
      final flags = await _archivedFlagsQuick(sessions);
      sessions.retainWhere((m) => (flags[m.id] ?? false) == archived);
      return sessions;
    } finally {
      if (_listSkipSuppressed > 0) {
        _ioRetry.logger?.call(
          'session_list_skips suppressed=$_listSkipSuppressed '
          'last=$_listSkipLastPath error=$_listSkipLastError',
        );
        _listSkipSuppressed = 0;
      }
    }
  }

  /// Archive flags for [sessions], keyed by id (gh-2864). Three cache
  /// layers keep warm listings content-read-free (the gh-2410 contract):
  /// this pass's in-memory stat-keyed memo first, then the persisted
  /// index's learned flags (validated against the metadata this same
  /// pass collected — zero extra IO), and only unknown stats are probed
  /// through the bounded [sessionArchivedBatchQuick] fan-out and learned
  /// into both caches (best effort).
  Future<Map<String, bool>> _archivedFlagsQuick(
    List<SessionMetadata> sessions,
  ) async {
    final learned = await knownSessionArchived(sessions);
    final flags = <String, bool>{};
    final unknown = <SessionMetadata>[];
    for (final metadata in sessions) {
      final memo = _archivedFlagMemo[metadata.path];
      final mtime = metadata.lastUpdatedAt?.millisecondsSinceEpoch;
      final memoHit =
          memo != null &&
          metadata.sizeBytes != null &&
          mtime != null &&
          memo.sizeBytes == metadata.sizeBytes &&
          memo.mtimeMs == mtime;
      if (memoHit) {
        flags[metadata.id] = memo.archived;
      } else if (learned[metadata.id] != null) {
        flags[metadata.id] = learned[metadata.id]!;
      } else {
        unknown.add(metadata);
      }
    }
    final probed = await sessionArchivedBatchQuick(unknown);
    flags.addAll(probed);
    for (final metadata in unknown) {
      final flag = probed[metadata.id];
      final mtime = metadata.lastUpdatedAt?.millisecondsSinceEpoch;
      if (flag != null && metadata.sizeBytes != null && mtime != null) {
        _archivedFlagMemo[metadata.path] = (
          archived: flag,
          sizeBytes: metadata.sizeBytes!,
          mtimeMs: mtime,
        );
      }
    }
    return flags;
  }

  /// Folds freshly probed archive [flags] into [entries] (gh-2864) and
  /// reports whether any entry learned a value it did not carry — the
  /// listing's OWN snapshot write then heals them (one write, no
  /// separate remember pass: the gh-2321 one-write settle contract and
  /// the warm steady state both count writes).
  static bool _learnArchivedFlags(
    List<SessionListingIndexEntry> entries,
    Map<String, bool> flags,
  ) {
    var changed = false;
    for (var i = 0; i < entries.length; i++) {
      final flag = flags[entries[i].id];
      if (flag == null || entries[i].archived == flag) continue;
      entries[i] = entries[i].withArchived(flag);
      changed = true;
    }
    return changed;
  }

  /// The in-process gh-2864 flag memo, keyed by file path and guarded by
  /// the stat pair the flag was probed under — an appended
  /// archive/restore record changes the stats and re-probes (the
  /// index-less hosts' warm listings stay content-read-free, gh-2410).
  final Map<String, ({bool archived, int sizeBytes, int mtimeMs})>
  _archivedFlagMemo = {};

  /// Test seam (issue #2053 op-count assertions): fired once per [list]
  /// invocation, BEFORE any IO — lets suites count actual repo passes
  /// without subclassing (the class is `final` by design).
  @visibleForTesting
  void Function()? debugOnListingPass;

  /// Test seam (issue #2053 AC4): fired at the top of every
  /// [sessionNameQuick] call — the app-boot suite asserts the boot path
  /// never fires it and that the lazy fill is the only caller.
  @visibleForTesting
  void Function(SessionMetadata metadata)? debugOnNameProbe;

  @override
  Future<void> delete(
    SessionMetadata metadata, {
    String actor = 'unknown',
  }) async {
    // Issue #522 live guard: a fresh presence row means a running process
    // owns this session. `list()` already expired stale heartbeats, so a
    // dead owner never blocks. The owner itself may delete its own file
    // (the emptiness-gated cleanup flows) — that is the pid match.
    final row = (await presenceStore?.list())?[metadata.id];
    final ownRow = row != null && processId != null && row.pid == processId;
    if (row != null && !ownRow) {
      throw SessionException(
        'Session ${metadata.id} is live (pid ${row.pid ?? 'unknown'}, '
        'heartbeat ${row.touchedAt}) — delete refused. Stop the owning '
        'process first; the refusal is itself the data-loss guard.',
        code: SessionErrorCode.liveSession,
      );
    }
    await _softDelete(
      metadata.path,
      op: 'delete',
      sessionId: metadata.id,
      actor: actor,
    );
  }

  /// Trashes every `.jsonl` session whose file contains **only the header
  /// record** and no further entries.
  ///
  /// Used after the migrate-from-eager-creation change to clean up the
  /// legacy empty files that the old `SubagentManager.register` /
  /// `AgentService.initialize` paths left on disk. Returns the number of
  /// files actually trashed (best-effort: a failed read leaves the file in
  /// place). Issue #522: empty does not mean deletable while live — a
  /// just-booted process owns a header-only file, so live rows are skipped,
  /// and everything routes through the journaled soft-delete gate.
  ///
  /// gh-1660: with [olderThan] set, only header-only files whose mtime is
  /// older than that age are swept — a brand-new header-only file is
  /// exactly what a concurrently booting process owns between `create`
  /// and its first append (and what its presence row may not cover yet),
  /// so the age guard is what makes boot-time sweeps race-safe. Null
  /// keeps the legacy sweep-everything behavior.
  ///
  /// [exemptSessionId] skips one session id wherever it lives: the boot's
  /// resolved resume target (`fa --resume`) is often header-only itself
  /// (the last run crashed) and has no presence row yet, so without the
  /// exemption the fire-and-forget boot sweep could soft-delete the exact
  /// file the process is about to open, mid-load (issue #2083).
  ///
  /// #2320: a header-only primary is not proof of emptiness on its own —
  /// a session with a known name (the persisted session-names sidecar)
  /// or `.part-NN` segment siblings (the records — and often the name —
  /// rotated into an older segment) is deliberate state, never litter.
  Future<int> cleanupEmptySessions({
    Duration? olderThan,
    String? exemptSessionId,
  }) async {
    var removed = 0;
    final root = await _getSessionsRoot();
    final rootExists = _fsOrThrow(
      await _fs.exists(root),
      'Failed to check sessions root $root',
    );
    if (!rootExists) return 0;
    final live = (await presenceStore?.list()) ?? const {};
    final namedIds = (await knownSessionNames()).keys.toSet();
    final cutoff = olderThan == null ? null : now().subtract(olderThan);
    final collected = await _collectJsonlFileInfos(root);
    final partPrimaries = collected.partPrimaries;
    for (final entry in collected.files) {
      final path = entry.path;
      // Emptiness is decidable from the first two lines: line 1 is the
      // header, and any transcript content means a second line. The read
      // streams and stops there — scanning every session whole would turn
      // the cleanup pass into O(bytes on disk) and defeat windowed
      // loading (issue #135) on big session files. (fa writers never emit
      // blank lines, so "second line empty" can only mean "no content".)
      final lines = _fsOrThrow(
        await _fs.readTextLines(path, maxLines: 2),
        'Failed to read $path',
      );
      final nonEmpty = lines.where((line) => line.trim().isNotEmpty).length;
      if (nonEmpty > 1) continue;
      final id = _sessionIdFromPath(path);
      // The accumulated sweep guards (#2320 knowledge, #522 liveness,
      // #2083 resume target, gh-1660 age) — see [_sweepEntryExempt].
      if (_sweepEntryExempt(
        entry: entry,
        pathKey: _sessionPathKey(path),
        id: id,
        live: live,
        namedIds: namedIds,
        partPrimaries: partPrimaries,
        exemptSessionId: exemptSessionId,
        cutoff: cutoff,
      )) {
        continue;
      }
      await _softDelete(
        path,
        op: 'cleanup-empty',
        sessionId: id,
        actor: 'repo:cleanup-empty',
      );
      removed++;
    }
    return removed;
  }

  /// One sweep candidate's exemption decision — all the guards
  /// [cleanupEmptySessions] has accumulated — split out of the loop for
  /// the CRAP ratchet (the loop body keeps only the read/emptiness
  /// logic). True — the file survives — when:
  ///
  /// - a `.part-NN` sibling shows the chain holds the records (the
  ///   623 MB class; [pathKey] is the separator-normalized primary path),
  ///   or the persisted session-names sidecar knows a deliberate
  ///   `fa --session <name>` anchor for [id]: a named session is never
  ///   litter, whatever its age (#2320);
  /// - a live presence row owns [id] (issue #522: empty does not mean
  ///   deletable while live);
  /// - it is the boot's [exemptSessionId] — the resolved `fa --resume`
  ///   target is often header-only itself (issue #2083);
  /// - or the gh-1660 age guard [cutoff] still shelters the file (its
  ///   mtime is not older than the cutoff).
  ///
  /// The guards are pure predicates, so their order is semantics-neutral.
  static bool _sweepEntryExempt({
    required FileInfo entry,
    required String pathKey,
    required String? id,
    required Map<String, SessionPresence> live,
    required Set<String> namedIds,
    required Set<String> partPrimaries,
    required String? exemptSessionId,
    required DateTime? cutoff,
  }) {
    if (partPrimaries.contains(pathKey)) return true;
    if (id != null && live.containsKey(id)) return true;
    if (id == exemptSessionId) return true;
    if (id != null && namedIds.contains(id)) return true;
    return cutoff != null &&
        !DateTime.fromMillisecondsSinceEpoch(entry.mtimeMs).isBefore(cutoff);
  }

  /// The `.trash` directory under the sessions root (issue #522): deleted
  /// session files land here — `<root>/.trash/<timestamp>_<name>` — and
  /// stay recoverable until [purgeTrash] drops them past a TTL.
  static const String trashDirName = '.trash';

  /// The per-root deletion journal (issue #522): one JSON line per
  /// delete/move/purge with the culprit (pid + actor tag), the path, and
  /// the outcome. A vanished session file always has a named record.
  static const String journalFileName = 'session_ops.journal';

  /// Moves [path] into `<root>/.trash/` and journals the operation.
  ///
  /// Trash-first: the move is atomic, so a crash can only leave the file
  /// recoverable in `.trash` (its presence there IS the record) or in
  /// place — never gone. Backends without a rename primitive (pure web)
  /// fall back to a journaled remove: the intent line lands BEFORE the
  /// unlink so even that path names its culprit.
  ///
  /// Issue #863: a rename that fails as `notSupported` (a decorator env
  /// advertising the capability its delegate lacks) falls back to
  /// copy+delete so the session is still really deleted, and every
  /// success path is verified — a backend that reports success but left
  /// the file in place raises instead of passing as a silent no-op.
  Future<void> _softDelete(
    String path, {
    required String op,
    String? sessionId,
    required String actor,
  }) async {
    final root = await _getSessionsRoot();
    final exists = _fsOrThrow(
      await _fs.exists(path),
      'Failed to check session $path',
    );
    if (!exists) {
      await _journal(
        root,
        op: op,
        path: path,
        sessionId: sessionId,
        actor: actor,
        result: 'missing',
      );
      // Issue #2053 AC6: the entry (if any) is already stale — drop it so
      // a warm listing cannot resurrect the deleted session.
      await _indexAfterRemoval(path);
      return;
    }
    final trashPath = await _trashPathFor(root, path);
    if (_fs is! RenamableFileSystem) {
      await _journal(
        root,
        op: op,
        path: path,
        sessionId: sessionId,
        actor: actor,
        result: 'remove-fallback',
      );
      _fsOrThrow(
        await _fs.remove(path, force: true),
        'Failed to delete session $path',
      );
      await _verifyGone(path);
      await _indexAfterRemoval(path);
      return;
    }
    final trashDir = _fsOrThrow(
      await _fs.joinPath([root, trashDirName]),
      'Failed to resolve trash directory',
    );
    _fsOrThrow(
      await _fs.createDir(trashDir, recursive: true),
      'Failed to create trash directory',
    );
    final renamed = await (_fs as RenamableFileSystem).renamePath(
      path,
      trashPath,
    );
    if (renamed is Err<void, FileError>) {
      final error = renamed.error;
      if (error.code != FileErrorCode.notSupported) {
        _fsOrThrow(renamed, 'Failed to move session $path to trash $trashPath');
      }
      // The decorator/rename gap behind issue #863 ("renamePath not
      // supported by Instance of 'LocalExecutionEnv'"): copy+delete so the
      // delete happens for real — trash copy first, then the unlink, both
      // journaled via the intent line below.
      final info = _fsOrThrow(
        await _fs.fileInfo(path),
        'Failed to stat session $path for the trash copy',
      );
      if (info.size > maxTrashCopyBytes) {
        // The fallback stages the trash copy in RAM (no streaming write
        // on the FileSystem interface); refuse oversized sessions instead
        // of spiking a low-RAM device (issue #863 review).
        throw SessionException(
          'Session $path (${info.size} bytes) is too large to stage the '
          'trash copy on a rename-less backend (limit $maxTrashCopyBytes '
          'bytes); delete it from a host with rename support',
          code: SessionErrorCode.storage,
        );
      }
      await _journal(
        root,
        op: op,
        path: path,
        sessionId: sessionId,
        actor: actor,
        result: 'copy-delete',
      );
      final bytes = _fsOrThrow(
        await _fs.readBinaryFile(path),
        'Failed to read session $path for the trash copy',
      );
      _fsOrThrow(
        await _fs.writeBinaryFile(trashPath, bytes),
        'Failed to write trash copy $trashPath',
      );
      _fsOrThrow(
        await _fs.remove(path, force: true),
        'Failed to delete session $path',
      );
    } else {
      await _journal(
        root,
        op: op,
        path: path,
        sessionId: sessionId,
        actor: actor,
        result: 'trash',
        trash: trashPath,
      );
    }
    await _verifyGone(path);
    // Issue #2053 AC6: soft-delete (rename to trash, or the copy+delete
    // fallback) drops the sidecar entry in the same operation.
    await _indexAfterRemoval(path);
  }

  /// Issue #863 (E3): a delete that "succeeded" but left the file (env/repo
  /// path mismatch, lying backend) is a named failure — never a silent
  /// success.
  Future<void> _verifyGone(String path) async {
    final gone = _fsOrThrow(
      await _fs.exists(path),
      'Failed to verify deletion of session $path',
    );
    if (gone) {
      throw SessionException(
        'Session $path still exists after delete — the backend reported '
        'success but removed nothing',
        code: SessionErrorCode.storage,
      );
    }
  }

  /// `<root>/.trash/<timestamp>_<basename>` — the stamp keeps repeated
  /// deletions of the same-named file apart.
  Future<String> _trashPathFor(String root, String path) async {
    final stamp = now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
    final base = path.split(RegExp(r'[/\\]')).last;
    return _fsOrThrow(
      await _fs.joinPath([root, trashDirName, '${stamp}_$base']),
      'Failed to resolve trash path for $path',
    );
  }

  /// Appends one auditable line to the root's `session_ops.journal`.
  Future<void> _journal(
    String root, {
    required String op,
    required String path,
    String? sessionId,
    required String actor,
    required String result,
    String? trash,
  }) async {
    final line = json_conv.jsonEncode({
      'at': now().toIso8601String(),
      'op': op,
      'path': path,
      'session': ?sessionId,
      'pid': ?processId,
      'actor': actor,
      'result': result,
      'trash': ?trash,
    });
    final journalPath = _fsOrThrow(
      await _fs.joinPath([root, journalFileName]),
      'Failed to resolve journal path',
    );
    _fsOrThrow(
      await _fs.appendFile(journalPath, '$line\n'),
      'Failed to append session ops journal $journalPath',
    );
  }

  /// Removes trash entries older than [ttl] (issue #522): trash is
  /// recoverable storage with a lifetime, not an unbounded second copy of
  /// every deleted session. Returns the number of entries purged; every
  /// purge is journaled.
  Future<int> purgeTrash({
    Duration ttl = const Duration(days: 30),
    String actor = 'repo:purge-trash',
  }) async {
    final root = await _getSessionsRoot();
    final trashDir = _fsOrThrow(
      await _fs.joinPath([root, trashDirName]),
      'Failed to resolve trash directory',
    );
    if (!_fsOrThrow(await _fs.exists(trashDir), 'Failed to check $trashDir')) {
      return 0;
    }
    final entries = _fsOrThrow(
      await _fs.listDir(trashDir),
      'Failed to list $trashDir',
    );
    final cutoffMs = now().subtract(ttl).millisecondsSinceEpoch;
    var purged = 0;
    for (final entry in entries) {
      if (entry.mtimeMs >= cutoffMs) continue;
      _fsOrThrow(
        await _fs.remove(entry.path, force: true),
        'Failed to purge ${entry.path}',
      );
      await _journal(
        root,
        op: 'purge',
        path: entry.path,
        actor: actor,
        result: 'removed',
      );
      purged++;
    }
    return purged;
  }

  /// The session id encoded in a session file basename
  /// (`<timestamp>_<sessionId>.jsonl`); null when the name has no id part.
  /// Delegates to the shared top-level [sessionIdFromSessionPath]
  /// (gh-1746 review): ONE parser for the filename encoding — the
  /// retention walk and this repo can never drift apart.
  String? _sessionIdFromPath(String path) => sessionIdFromSessionPath(path);

  /// The session sweep's file walk (gh-1660 age guard reads the mtime):
  /// every `.jsonl` under [dirPath], carrying each file's [FileInfo],
  /// plus the primary paths that have `.part-NN` segment siblings — the
  /// same directory listings, zero extra IO (#2320: a rotated session's
  /// header-only primary is never "empty", its chain holds the records).
  Future<FilesPartPrimaries> _collectJsonlFileInfos(String dirPath) async {
    final entries = _fsOrThrow(
      await _fs.listDir(dirPath),
      'Failed to list session directory $dirPath',
    );
    final files = <FileInfo>[];
    final partPrimaries = <String>{};
    for (final entry in entries) {
      if (entry.kind == FileKind.directory) {
        // The trash (issue #522) is recoverable storage, not a session
        // folder — its files must never re-enter list()/cleanup sweeps.
        if (entry.name == trashDirName) continue;
        final nested = await _collectJsonlFileInfos(entry.path);
        files.addAll(nested.files);
        partPrimaries.addAll(nested.partPrimaries);
        continue;
      }
      if (entry.name.endsWith('.jsonl')) {
        files.add(entry);
      } else {
        final primary = primaryOfPartName(entry.name);
        if (primary != null) {
          partPrimaries.add(_sessionPathKey('$dirPath/$primary'));
        }
      }
    }
    return (files: files, partPrimaries: partPrimaries);
  }

  @override
  Future<Session> fork(
    SessionMetadata source, {
    required String cwd,
    String? entryId,
    ForkPosition position = ForkPosition.before,
    String? id,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
  }) async {
    final sourceSession = await open(source);
    final forkedEntries = await _entriesToFork(
      sourceSession.getStorage(),
      entryId,
      position,
    );
    final sessionId = id ?? createSessionId();
    final createdAt = DateTime.now();
    final sessionsRoot = await _getSessionsRoot();
    final cwdDir = _fsOrThrow(
      await _fs.joinPath([sessionsRoot, encodeSessionCwd(cwd)]),
      'Failed to resolve session directory for $cwd',
    );
    _fsOrThrow(
      await _fs.createDir(cwdDir, recursive: true),
      'Failed to create session directory for $cwd',
    );
    final forkPath = await _createSessionFilePath(sessionId, createdAt, cwd);
    final storage = await JsonlSessionStorage.create(
      _fs,
      forkPath,
      cwd: cwd,
      sessionId: sessionId,
      parentSessionPath: parentSessionPath ?? source.path,
      metadata: metadata ?? source.metadata,
      ioRetry: _ioRetry,
      onMutated: _onSegmentsMutated,
    );
    // Issue #2053 AC6: same writer-path index maintenance as create.
    await _indexUpsertCreated(
      forkPath,
      id: sessionId,
      cwd: cwd,
      createdAt: createdAt,
      parentSessionPath: parentSessionPath ?? source.path,
      metadata: metadata ?? source.metadata,
    );
    for (final entry in forkedEntries) {
      await storage.appendEntry(entry);
    }
    return Session(storage, persistTransform: persistTransform);
  }

  /// The session's display name WITHOUT a full open (issue #199): the
  /// newest `session_info` record — the same record `(await open(m))
  /// .getSessionName()` reports within the probe cap (an empty or
  /// whitespace newest name clears it). Read-only: never rewrites torn
  /// lines. Issue #369 — the CLI cold start resolves `--session NAME`
  /// across every session file, and named-at-creation sessions
  /// keep their only session_info at the file START, so chunk-paged
  /// parsing made a 400 MB file cost its whole JSON body per scan.
  /// Resolution is two bounded byte probes instead: the file's head
  /// window first (where creation-time names live), then the tail
  /// window, whose record wins whenever present — at most `2 MiB` +
  /// the probed lines' bytes, never a full read, on hosts with ranged
  /// reads (ranged-read support is required; hosts without it cannot
  /// open sessions windowed at all). Throws [SessionException] like
  /// [open] when the file is missing/unreadable — callers already
  /// guard.
  Future<String?> sessionNameQuick(
    SessionMetadata metadata, {
    bool? hasRotatedSegments,
  }) async {
    debugOnNameProbe?.call(metadata);
    // Rotated sessions (gh-1077): probe every segment, newest first —
    // the newest session_info record anywhere in the chain decides,
    // exactly as in a single file (an empty name CLEARS an older one).
    //
    // Issue #2053 AC8: the listing walk already saw every directory —
    // when it recorded NO `.part-` siblings for this primary (explicit
    // [hasRotatedSegments] = false, or the last listing's knowledge), the
    // per-session segment `listDir` is skipped. Null keeps the discovery
    // exactly as before (the CLI `--session` single-session path and any
    // caller without fresh listing knowledge).
    final partsKnown = hasRotatedSegments ?? _lastListingParts?[metadata.path];
    final paths = partsKnown == false
        ? <String>[metadata.path]
        : await listSessionSegmentPaths(_fs, metadata.path);
    for (final path in paths.reversed) {
      final reader = SessionChunkReader(
        fs: _fs,
        path: path,
        parseExecutor: _parseExecutor,
      );
      SessionInfoRecord? info;
      try {
        info = await reader.readNewestSessionInfo();
      } on SessionException {
        if (path == metadata.path) rethrow;
        continue; // an unreadable part must not kill name resolution
      }
      if (info == null) continue;
      final trimmed = info.name?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    }
    return null;
  }

  /// The session's gh-2864 archive flag via bounded probes: the newest
  /// `session_archived` record anywhere in the `.part-NN` chain decides
  /// (gh-1077 — segments newest-first), absent = false (active). A part
  /// that fails to scan is skipped, like [sessionNameQuick].
  Future<bool> sessionArchivedQuick(
    SessionMetadata metadata, {
    bool? hasRotatedSegments,
  }) async {
    final partsKnown = hasRotatedSegments ?? _lastListingParts?[metadata.path];
    final paths = partsKnown == false
        ? <String>[metadata.path]
        : await listSessionSegmentPaths(_fs, metadata.path);
    for (final path in paths.reversed) {
      final reader = SessionChunkReader(
        fs: _fs,
        path: path,
        parseExecutor: _parseExecutor,
      );
      SessionArchivedRecord? record;
      try {
        record = await reader.readNewestSessionArchived();
      } on SessionException {
        if (path == metadata.path) return false;
        continue; // an unreadable part must not kill flag resolution
      }
      if (record != null) return record.archived;
    }
    return false;
  }

  /// Raw file scan for custom records whose `customType` is in [types]
  /// (issue #437). Custom records are side-leaves of the record tree, so
  /// the windowed storage's branch parse never materializes them into
  /// [Session.getEntries] — restart-time scans (e.g. recovered steering)
  /// must read the file instead of trusting the resident window. The
  /// cheap substring gate keeps JSON decodes proportional to the match
  /// count, not the file size. Returns [] for a missing/unreadable file:
  /// a broken session must still boot.
  ///
  /// Ranged-read hosts stream the file in bounded blocks (issue #503 boot
  /// cost): the previous whole-file [FileSystem.readTextLines] pass
  /// materialized a marathon session as one giant string plus a
  /// per-line list — ~2.7s of read+decode+split on a 434MB file, paid on
  /// every boot. The streamed path keeps memory flat and UTF-8-decodes
  /// only lines that pass the byte-level gate (type names are ASCII, so a
  /// byte scan is exact); line boundaries are found on raw bytes, which
  /// is UTF-8-safe (`0x0A` never appears inside a multi-byte sequence).
  ///
  /// With [lastSegmentOnly] only the PRIMARY segment (the live file) is
  /// scanned instead of the whole `.part-NN` chain — O(tail) cost for
  /// boot-path callers whose records are tail-appended during runs
  /// (gh-1449's orphan-report seed). The trade-off is explicit: records
  /// already rotated into an older segment are invisible to the scan, so
  /// such a caller may re-report once after a resume; use it only where
  /// that degradation is acceptable and the chain walk must not sit on
  /// the boot path (the #503 precedent).
  ///
  /// gh-1734 scan memo: the result is memoized per (session path, scan
  /// parameters, chain fingerprint) — the boot/switch path re-scans the
  /// same chain on every open/switch (obligations ledger, orphan
  /// reports, subagent registry, steering), a 95MB-tail read each time
  /// on a marathon file. An unchanged chain (same per-file size+mtime)
  /// is served from the memo without touching the file; any
  /// append/rotation/truncate changes a stat and re-scans. A memo hit
  /// returns a fresh list of SHARED record instances — the codebase
  /// treats custom records as immutable (read-only payload consumers);
  /// mutating them would corrupt future hits.
  Future<List<CustomRecord>> readCustomRecordsOfType(
    SessionMetadata metadata,
    Set<String> types, {
    bool lastSegmentOnly = false,
    // Non-null default so an EXPLICIT `null` is distinguishable from
    // omitting the parameter (review: `?? cap` here made the documented
    // unbounded opt-out a silent no-op — null coalesced to the default).
    int? tailCapBytes = kSessionSegmentHardCapBytes,
  }) async {
    // Rotated sessions (gh-1077) keep older records in `.part-NN`
    // segments: scan the whole chain in order or registry snapshots
    // flushed before the last rotation become invisible to subagent
    // adoption (#488), memory refresh and ttsr. Dedupe by record id:
    // between a failed rotation seed and the next open the archived
    // part and the restored primary hold the SAME records — the open
    // path dedupes (seenRecordIds), the raw scan must too (round 5).
    //
    // Tail cap (the goal_builder 2.7GB incident): the windowed storage
    // never rotates, so a marathon session's PRIMARY grows unbounded
    // (measured 2.7GB against the 80MB rotate / 95MB hard-cap design),
    // and a from-offset-0 scan of it sat on the resume boot path for
    // 10+ seconds (orphan-report seed) and churned post-boot
    // (steering, obligations). Every consumer today is a TAIL consumer
    // (`records.last`, or pending-vs-consumed steering where a pair
    // entirely beyond the cap cancels itself), so the default bounds
    // each FILE to the tail region a properly rotated primary promised
    // ([kSessionSegmentHardCapBytes]); rotated `.part-NN` files are
    // smaller than that and scan in full. Deep-history callers pass an
    // EXPLICIT `tailCapBytes: null` (the parameter defaults to the cap,
    // so only an explicit null is unbounded).
    final cap = tailCapBytes;
    final paths = await listSessionSegmentPaths(_fs, metadata.path);
    final scanned = lastSegmentOnly ? paths.sublist(paths.length - 1) : paths;
    // gh-1734 scan memo: the boot/switch path re-scans the same chain on
    // EVERY open/switch (obligations ledger, orphan reports, subagent
    // registry, steering) — a 95MB-tail read each time on a marathon
    // file. The scan is a pure function of the scanned bytes, so a
    // (path, params, size, mtime)-keyed memo serves an unchanged chain
    // without touching it; any append/rotation/truncate changes a stat
    // and misses. Records are SHARED between callers — the codebase
    // treats them as immutable (read-only payload consumers).
    final fingerprint = await _scanChainFingerprint(scanned);
    if (fingerprint case final fp?) {
      final memo = _scanMemo[metadata.path];
      if (memo != null &&
          memo.matches(
            types: types,
            lastSegmentOnly: lastSegmentOnly,
            tailCapBytes: cap,
            fingerprint: fp,
          )) {
        return List.of(memo.records);
      }
    }
    final records = <CustomRecord>[];
    final seen = <String>{};
    for (final path in scanned) {
      for (final record in await _readCustomRecordsInFile(path, types, cap)) {
        if (seen.add(record.id)) records.add(record);
      }
    }
    // Store only when the chain did not change during the scan — the
    // fingerprint must describe exactly the bytes the records came from.
    if (fingerprint != null) {
      final after = await _scanChainFingerprint(scanned);
      if (after != null && _sameScanFingerprint(fingerprint, after)) {
        _scanMemo[metadata.path] = _CustomRecordScanMemo(
          types: types,
          lastSegmentOnly: lastSegmentOnly,
          tailCapBytes: cap,
          fingerprint: after,
          records: List.of(records),
        );
      }
    }
    return records;
  }

  /// Per-path last-entry memo behind [readCustomRecordsOfType]; one entry
  /// per session path bounds the memory (records are small, the newest
  /// scan wins).
  final Map<String, _CustomRecordScanMemo> _scanMemo = {};

  /// Stats every scanned chain file — the memo key's fingerprint. Null
  /// when any stat fails (missing/unreadable file): no memo then, the
  /// scan runs and returns whatever it finds (unchanged behavior).
  Future<Map<String, FingerprintSpanPair>?> _scanChainFingerprint(
    List<String> paths,
  ) async {
    final stats = <String, (int, int)>{};
    for (final path in paths) {
      try {
        final info = await _fs.fileInfo(path);
        final file = info.valueOrNull;
        if (file == null || file.kind != FileKind.file) return null;
        stats[path] = (file.size, file.mtimeMs);
      } on Object {
        return null;
      }
    }
    return stats;
  }

  static bool _sameScanFingerprint(
    Map<String, FingerprintSpanPair> a,
    Map<String, FingerprintSpanPair> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null || other != entry.value) return false;
    }
    return true;
  }

  /// Single-file scan behind [readCustomRecordsOfType]; see its
  /// docstring. Returns [] for a missing/unreadable file.
  Future<List<CustomRecord>> _readCustomRecordsInFile(
    String path,
    Set<String> types,
    int? tailCapBytes,
  ) async {
    final fs = _fs;
    if (fs case final RangedReadFileSystem ranged) {
      return _readCustomRecordsStreamed(fs, ranged, path, types, tailCapBytes);
    }
    // Non-ranged filesystems (in-memory hosts) carry small sessions;
    // the cap degrades to no-op there rather than approximating byte
    // offsets over decoded lines.
    final read = await fs.readTextLines(path);
    if (read.isErr) return const [];
    final records = <CustomRecord>[];
    for (final line in read.valueOrNull ?? const <String>[]) {
      if (!types.any(line.contains)) continue;
      _decodeCustomRecord(line, types, records);
    }
    return records;
  }

  /// Full-archive search over [metadata]'s session chain (issue #1380
  /// A2): the streamed, bounded scan in `session_search.dart` run against
  /// this repo's file system — the repo exists so hosts never need the
  /// private fs to reach the file.
  Future<SessionSearchOutcome> searchArchive(
    SessionMetadata metadata,
    SessionSearchQuery query,
  ) => searchSessionFile(_fs, metadata.path, query);

  /// Scan block size for [_readCustomRecordsStreamed]; tests shrink it to
  /// exercise the block-seam logic (lines and gates spanning blocks).
  @visibleForTesting
  static var debugCustomRecordScanBlockBytes = 8 << 20;

  /// Blocked scan behind [readCustomRecordsOfType]; see its docstring.
  ///
  /// Per-block pipeline: `latin1.decode` (byte→char identity memcpy —
  /// measured 3x cheaper than validating `utf8.decode`, 322ms vs 941ms
  /// on a 434MB marathon file), then gate-hit scanning via native
  /// `String.indexOf` — hits are as rare as the records themselves (14
  /// on that file), so full lines materialize only around an actual hit
  /// instead of substring-copying every line for a per-line `contains`.
  /// latin1 is byte-exact for the ASCII gate and line feeds, and
  /// `latin1.encode` restores a matching line's original bytes for the
  /// real `utf8.decode` + `jsonDecode` — semantics identical to the
  /// whole-file path.
  Future<List<CustomRecord>> _readCustomRecordsStreamed(
    FileSystem fs,
    RangedReadFileSystem ranged,
    String path,
    Set<String> types,
    int? tailCapBytes,
  ) async {
    final blockBytes = debugCustomRecordScanBlockBytes;
    final info = await fs.fileInfo(path);
    final FileInfo? info0 = info.valueOrNull;
    if (info0 == null || info0.kind != FileKind.file) return const [];
    final size = info0.size;
    final scanner = _CustomRecordBlockScanner(types);
    // Start inside the tail region: a line torn at the boundary simply
    // fails the field-shaped gate (or jsonDecode) and is skipped — the
    // cap trades deep history, never correctness.
    var offset = tailCapBytes == null ? 0 : math.max(0, size - tailCapBytes);
    while (offset < size) {
      final end = (offset + blockBytes).clamp(0, size);
      final read = await ranged.readRange(path, offset, end);
      final Uint8List? block = read.valueOrNull;
      if (block == null) return const [];
      if (block.isEmpty) break;
      offset = end;
      scanner.scanBlock(json_conv.latin1.decode(block));
    }
    return scanner.finish();
  }

  /// Decodes one gated line into [records]; malformed JSON (crash-torn
  /// tail) and non-matching parsed records are skipped.
  static void _decodeCustomRecord(
    String line,
    Set<String> types,
    List<CustomRecord> records,
  ) {
    final Object? json;
    try {
      json = json_conv.jsonDecode(line);
    } on Object {
      return; // torn tail line from a crash — skip.
    }
    if (json is! Map) return;
    final record = SessionRecord.fromJson(json.cast<String, dynamic>());
    if (record is CustomRecord && types.contains(record.customType)) {
      records.add(record);
    }
  }

  /// Batch form of [sessionNameQuick]: bounded 16-way fan-out, results
  /// keyed by session id; a session that fails to scan contributes no
  /// name (the caller's row degrades to the id).
  Future<Map<String, String>> sessionNamesQuick(
    List<SessionMetadata> sessions,
  ) async {
    final names = <String, String>{};
    var next = 0;
    Future<void> worker() async {
      while (next < sessions.length) {
        final metadata = sessions[next++];
        try {
          final name = await sessionNameQuick(metadata);
          if (name != null) names[metadata.id] = name;
        } on Object {
          // Broken or foreign session file: skip, never break the caller.
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _listConcurrency && i < sessions.length; i++)
        worker(),
    ]);
    return names;
  }

  /// Batch form of [sessionArchivedQuick] (gh-2864): bounded fan-out,
  /// flag per session id; a session that fails to scan reports active
  /// (`false` — fail-open, a broken file must never vanish from the
  /// normal lists).
  Future<Map<String, bool>> sessionArchivedBatchQuick(
    List<SessionMetadata> sessions,
  ) async {
    final flags = <String, bool>{};
    var next = 0;
    Future<void> worker() async {
      while (next < sessions.length) {
        final metadata = sessions[next++];
        try {
          flags[metadata.id] = await sessionArchivedQuick(metadata);
        } on Object {
          // Broken or foreign session file: report active, never break
          // the caller.
          flags[metadata.id] = false;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < _listConcurrency && i < sessions.length; i++)
        worker(),
    ]);
    return flags;
  }

  Future<List<SessionMetadata>> _collectRootSessions() async {
    final root = await _getSessionsRoot();
    final exists = _fsOrThrow(
      await _fs.exists(root),
      'Failed to check sessions root $root',
    );
    if (!exists) return [];
    if (persistListingIndex) return _collectSessionsIndexed(root);
    return _collectSessionsInDir(root);
  }

  /// One directory-walk snapshot behind [list]: every `.jsonl` session
  /// file (primary segments only), bucketed per directory, plus the
  /// `.part-` sibling knowledge the same directory listings already
  /// yielded (issue #2053 AC8 — segment discovery without per-session
  /// `listDir` calls).
  ///
  /// The walk is the SAME breadth-first sweep with bounded parallel
  /// [listDir] calls and the same skip-on-failure semantics as the
  /// pre-#2053 cold scan; the listing index only changes what happens
  /// AFTER the walk (header reads vs. index serve).
  Future<_RootWalk> _walkRoot(String dirPath) async {
    final files = <FileInfo>[];
    final filesByDir = <String, List<FileInfo>>{};
    final partPrimaries = <String>{};
    final pending = <String>[dirPath];
    while (pending.isNotEmpty) {
      final level = List.of(pending);
      pending.clear();
      final discovered = await mapBounded(level, _listDirOrNull);
      for (var i = 0; i < discovered.length; i++) {
        final entries = discovered[i];
        // A directory that failed to list is skipped (logged) — the walk
        // continues with the rest of the tree.
        if (entries == null) continue;
        final dir = level[i];
        final bucket = filesByDir.putIfAbsent(dir, () => <FileInfo>[]);
        for (final entry in entries) {
          if (entry.kind == FileKind.directory) {
            // Trash (issue #522) never surfaces as live sessions.
            if (entry.name == trashDirName) continue;
            pending.add(entry.path);
          } else if (entry.name.endsWith('.jsonl')) {
            files.add(entry);
            bucket.add(entry);
          } else {
            // Rotated segment sibling (gh-1077): remember its primary so
            // name resolution and consumers skip re-listing this
            // directory per session.
            final primary = primaryOfPartName(entry.name);
            if (primary != null) {
              partPrimaries.add(_sessionPathKey('$dir/$primary'));
            }
          }
        }
      }
    }
    return _RootWalk(
      files: files,
      filesByDir: filesByDir,
      partPrimaries: partPrimaries,
    );
  }

  /// The primary session filename of a `.part-NN` sibling basename
  /// (`foo.jsonl.part-0001` → `foo.jsonl`); null for anything else.
  @visibleForTesting
  static String? primaryOfPartName(String name) {
    final match = _partSuffixPattern.firstMatch(name);
    if (match == null) return null;
    final primary = name.substring(0, name.length - match.group(0)!.length);
    return primary.endsWith('.jsonl') ? primary : null;
  }

  static final RegExp _partSuffixPattern = RegExp(r'\.part-\d+$');

  static bool _reusableListingEntry(
    SessionListingIndexEntry entry,
    FileInfo file,
  ) => entry.sizeBytes == file.size && entry.mtimeMs == file.mtimeMs;

  /// Issue #2053: the indexed listing — the walk validates the persisted
  /// sidecar, and warm boots serve rows from it with ZERO per-file header
  /// reads (AC1). Cold (no index / foreign shape) falls back to today's
  /// full scan and writes a fresh index (AC2/AC7); anything in between is
  /// an incremental refresh: entries whose stats still match the walk are
  /// reused, every created/deleted/rotated/moved file is re-read (AC3).
  ///
  /// Correctness does not rest on the fingerprint alone: served entries
  /// are cross-checked per file against the walk's own stat data and
  /// served only for files the walk still sees — a stale entry can never
  /// hide or resurrect a session even when the directory fingerprint
  /// happens to match (the gh-1734 residual, caught one level deeper).
  Future<List<SessionMetadata>> _collectSessionsIndexed(String root) async {
    final walk = await _walkRoot(root);
    _lastListingParts = {
      for (final file in walk.files)
        file.path: walk.partPrimaries.contains(_sessionPathKey(file.path)),
    };
    final index = await _listingIndexStore.read(_fs, root);
    if (index == null) {
      // Cold / corrupt / foreign-version index: today's full scan, then a
      // fresh sidecar. The gh-2864 archive flags ride the SAME write —
      // probed here, learned into the entries, never a second pass.
      final sessions = await _loadSessionMetadataBatch(walk.files);
      final entries = [
        for (final session in sessions) _entryFromMetadata(session),
      ];
      final flags = await _archivedFlagsQuick(sessions);
      _learnArchivedFlags(entries, flags);
      await _writeIndexSnapshot(root, walk, entries);
      return sessions;
    }
    final byPath = {for (final entry in index.entries) entry.path: entry};
    final stale = <FileInfo>[];
    for (final file in walk.files) {
      final entry = byPath[file.path];
      // No entry (created since the index) or changed stats (appended /
      // rotated / touched): the header is re-read — AC3's incremental
      // refresh. Everything else is served from the index (AC1).
      if (entry == null || !_reusableListingEntry(entry, file)) {
        stale.add(file);
      }
    }
    final fresh = await mapBounded<FileInfo, SessionMetadata?>(
      stale,
      _tryLoadSessionMetadata,
    );
    final freshByPath = <String, SessionMetadata>{};
    for (var i = 0; i < stale.length; i++) {
      final metadata = fresh[i];
      if (metadata != null) freshByPath[stale[i].path] = metadata;
    }
    final merged = _mergeIndexedSessions(
      walk: walk,
      byPath: byPath,
      freshByPath: freshByPath,
    );
    // gh-2864: probed archive flags ride the listing's OWN snapshot
    // write — a learn never costs a second pass (gh-2321 one-write
    // settle, AC1's zero-write steady state).
    final flags = await _archivedFlagsQuick(merged.sessions);
    final learnedFlags = _learnArchivedFlags(merged.entries, flags);
    // Skip the rewrite when the walk agreed with the sidecar completely —
    // repeated warm boots must not churn the root (AC1's zero-write
    // steady state; the file's own mtime is then stable too).
    if (merged.mutated ||
        learnedFlags ||
        !_sameDirStats(root, walk, index.dirStats)) {
      await _writeIndexSnapshot(root, walk, merged.entries);
    }
    return merged.sessions;
  }

  /// Merges stat-validated index rows with freshly read headers. Keeping
  /// this per-file decision out of the orchestration makes the cold,
  /// incremental, and warm paths independently reviewable.
  EntriesSessionsMutated _mergeIndexedSessions({
    required _RootWalk walk,
    required Map<String, SessionListingIndexEntry> byPath,
    required Map<String, SessionMetadata> freshByPath,
  }) {
    final entries = <SessionListingIndexEntry>[];
    final sessions = <SessionMetadata>[];
    var mutated = false;
    for (final file in walk.files) {
      final entry = byPath[file.path];
      final hasParts = walk.partPrimaries.contains(_sessionPathKey(file.path));
      if (entry != null && _reusableListingEntry(entry, file)) {
        final settled = entry.hasParts == hasParts
            ? entry
            : entry.withStats(
                sizeBytes: entry.sizeBytes,
                mtimeMs: entry.mtimeMs,
                hasParts: hasParts,
              );
        if (!identical(settled, entry)) mutated = true;
        entries.add(settled);
        sessions.add(_metadataFromEntry(settled));
        continue;
      }
      final metadata = freshByPath[file.path];
      if (metadata == null) continue; // unreadable/foreign header: skipped
      entries.add(
        SessionListingIndexEntry(
          id: metadata.id,
          path: metadata.path,
          sizeBytes: metadata.sizeBytes ?? file.size,
          mtimeMs: file.mtimeMs,
          createdAtIso: metadata.createdAt.toIso8601String(),
          cwd: metadata.cwd,
          lastUpdatedAtMs: metadata.lastUpdatedAt?.millisecondsSinceEpoch,
          parentSessionPath: metadata.parentSessionPath,
          metadata: metadata.metadata,
          hasParts: hasParts,
        ),
      );
      sessions.add(metadata);
      mutated = true;
    }
    return (entries: entries, sessions: sessions, mutated: mutated);
  }

  /// The pre-#2053 cold scan: walk + one bounded header-read fan-out.
  /// Kept verbatim for [persistListingIndex] = false hosts and as the
  /// semantic reference the indexed path must be byte-comparable to
  /// (issue #2053 AC2).
  Future<List<SessionMetadata>> _collectSessionsInDir(String dirPath) async {
    final walk = await _walkRoot(dirPath);
    _lastListingParts = {
      for (final file in walk.files)
        file.path: walk.partPrimaries.contains(_sessionPathKey(file.path)),
    };
    return _loadSessionMetadataBatch(walk.files);
  }

  /// The bounded header-read fan-out shared by the cold and incremental
  /// paths (issue #199 AC3 — one pool for the whole listing).
  Future<List<SessionMetadata>> _loadSessionMetadataBatch(
    List<FileInfo> files,
  ) async {
    final loaded = await mapBounded<FileInfo, SessionMetadata?>(
      files,
      _tryLoadSessionMetadata,
    );
    return [for (final m in loaded) ?m];
  }

  /// Builds the listing-index entry of a freshly read session (no name —
  /// names are learned lazily and persisted by [rememberSessionNames]).
  /// hasParts rides the walk's segment knowledge (#2321): the cold write
  /// runs after `_lastListingParts` is populated, so a rotated session's
  /// row is born truthful instead of healing one boot late.
  SessionListingIndexEntry _entryFromMetadata(SessionMetadata metadata) =>
      SessionListingIndexEntry(
        id: metadata.id,
        path: metadata.path,
        sizeBytes: metadata.sizeBytes ?? 0,
        mtimeMs: metadata.lastUpdatedAt?.millisecondsSinceEpoch ?? 0,
        createdAtIso: metadata.createdAt.toIso8601String(),
        cwd: metadata.cwd,
        lastUpdatedAtMs: metadata.lastUpdatedAt?.millisecondsSinceEpoch,
        parentSessionPath: metadata.parentSessionPath,
        metadata: metadata.metadata,
        hasParts: _lastListingParts?[metadata.path] ?? false,
      );

  /// Serves a session's listing metadata straight from an index entry —
  /// the field-for-field equivalent of [loadJsonlSessionMetadata] plus the
  /// walk's stat pair (AC2's byte-comparable metadata).
  SessionMetadata _metadataFromEntry(SessionListingIndexEntry entry) =>
      SessionMetadata(
        // createdAt rides the header's exact ISO string, parsed exactly
        // the way the cold scan parses the header line — a served row is
        // indistinguishable from a re-read one (AC2's byte-comparable
        // metadata). lastUpdatedAt comes from the file stat, which the
        // cold scan serves local — match that too. gh-2178 second tier:
        // a poisoned index row degrades to the placeholder instead of
        // failing the whole listing.
        id: entry.id,
        createdAt: parseRecordTimestamp(entry.createdAtIso).value,
        cwd: entry.cwd,
        path: entry.path,
        lastUpdatedAt: entry.lastUpdatedAtMs == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(entry.lastUpdatedAtMs!),
        parentSessionPath: entry.parentSessionPath,
        metadata: entry.metadata,
        sizeBytes: entry.sizeBytes,
      );

  /// Writes the sidecar snapshot for [root]: per-directory fingerprint
  /// terms from the walk plus the merged entries. Best effort — a failed
  /// write self-heals on the next listing (cache-only concern).
  Future<void> _writeIndexSnapshot(
    String root,
    _RootWalk walk,
    List<SessionListingIndexEntry> entries,
  ) async {
    try {
      final dirStats = <String, ListingDirStats>{};
      for (final entry in walk.filesByDir.entries) {
        dirStats[_dirKey(root, entry.key)] = _dirStatsOf(entry.value);
      }
      final index = SessionListingIndex(
        dirStats: dirStats,
        entries: entries,
        writtenAtMs: now().millisecondsSinceEpoch,
      );
      await _listingIndexStore.write(_fs, root, index);
    } on Object {
      // Cache-only: never fail (or even log) a listing for its cache.
    }
  }

  /// Fingerprint terms of one walked directory.
  ListingDirStats _dirStatsOf(List<FileInfo> files) => ListingDirStats(
    fileCount: files.length,
    totalBytes: files.fold(0, (sum, file) => sum + file.size),
    maxMtimeMs: files.isEmpty
        ? 0
        : files.map((file) => file.mtimeMs).reduce(math.max),
  );

  /// Directory key relative to [root] ('' = the root itself) — stable
  /// across absolute-root moves, so an index written under one mount
  /// path validates against the same tree under another.
  String _dirKey(String root, String dir) {
    if (dir == root) return '';
    if (dir.length > root.length &&
        dir.startsWith(root) &&
        (dir[root.length] == '/' || dir[root.length] == r'\')) {
      return dir.substring(root.length + 1);
    }
    // Foreign prefix (root re-resolved differently): degrade to the full
    // path — the fingerprint still compares, just less portably.
    return dir;
  }

  /// Whether the walk's per-directory terms match the index's snapshot.
  bool _sameDirStats(
    String root,
    _RootWalk walk,
    Map<String, ListingDirStats> indexStats,
  ) {
    if (walk.filesByDir.length != indexStats.length) return false;
    for (final entry in walk.filesByDir.entries) {
      final other = indexStats[_dirKey(root, entry.key)];
      if (other == null || other != _dirStatsOf(entry.value)) return false;
    }
    return true;
  }

  // --- Writer-path index maintenance (issue #2053 AC6). -------------------

  /// Segment-chain mutation notification from a storage this repo created
  /// (rotation / failed-rotation restore). Awaited by the storage so the
  /// index update lands IN the same operation (AC6); every failure is
  /// swallowed here — the append path must never fail for its cache.
  Future<void> _onSegmentsMutated(String primaryPath) async {
    _lastListingParts = null;
    try {
      await _indexAfterSegmentMutation(primaryPath);
    } on Object {
      // Cache-only: never fail an append for its cache.
    }
  }

  /// Refreshes the primary's entry (stats + hasParts, name kept — a
  /// rotation moves older records into a part and cannot change the
  /// newest session_info) in the same operation as the rotation.
  Future<void> _indexAfterSegmentMutation(String primaryPath) async {
    try {
      if (!persistListingIndex) return;
      final root = await _getSessionsRoot();
      final index = await _listingIndexStore.read(_fs, root);
      final entry = index?.entryFor(primaryPath);
      if (index == null || entry == null) return;
      final info = await _fs.fileInfo(primaryPath);
      final file = info.valueOrNull;
      if (file == null || file.kind != FileKind.file) return;
      final updated = entry.withStats(
        sizeBytes: file.size,
        mtimeMs: file.mtimeMs,
        hasParts: true,
      );
      await _persistMutatedIndex(root, index, [
        for (final e in index.entries) e.path == primaryPath ? updated : e,
      ]);
    } on Object {
      // Cache-only: never fail (or even log) an append for its cache.
    }
  }

  /// Adds/refreshes the entry of a session this repo just created (or
  /// forked) — the new file enters the sidecar in the same operation.
  /// No-op when no index exists yet: the next listing writes a complete
  /// one from a full scan (a create must not cost a scan).
  Future<void> _indexUpsertCreated(
    String filePath, {
    required String id,
    required String cwd,
    required DateTime createdAt,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
  }) async {
    try {
      if (!persistListingIndex) return;
      _lastListingParts = null;
      final root = await _getSessionsRoot();
      final index = await _listingIndexStore.read(_fs, root);
      if (index == null) return;
      final info = await _fs.fileInfo(filePath);
      final file = info.valueOrNull;
      if (file == null || file.kind != FileKind.file) return;
      final entry = SessionListingIndexEntry(
        id: id,
        path: filePath,
        sizeBytes: file.size,
        mtimeMs: file.mtimeMs,
        createdAtIso: createdAt.toIso8601String(),
        cwd: cwd,
        lastUpdatedAtMs: file.mtimeMs,
        parentSessionPath: parentSessionPath,
        metadata: metadata,
      );
      await _persistMutatedIndex(root, index, [
        for (final e in index.entries)
          if (e.path != filePath) e,
        entry,
      ]);
    } on Object {
      // Cache-only: never fail a create for its cache.
    }
  }

  /// Drops the entry of a removed (soft-deleted) session file in the same
  /// operation as the removal.
  Future<void> _indexAfterRemoval(String path) async {
    try {
      if (!persistListingIndex) return;
      _lastListingParts = null;
      final root = await _getSessionsRoot();
      final index = await _listingIndexStore.read(_fs, root);
      if (index == null || index.entryFor(path) == null) return;
      await _persistMutatedIndex(root, index, [
        for (final e in index.entries)
          if (e.path != path) e,
      ]);
    } on Object {
      // Cache-only: never fail a delete for its cache.
    }
  }

  /// Shared tail of the writer-path mutations: rewrite the sidecar with
  /// [entries] and refresh the fingerprint terms of the one directory the
  /// mutation touched (a fresh `listDir` of it — everything else stays as
  /// the snapshot recorded it).
  Future<void> _persistMutatedIndex(
    String root,
    SessionListingIndex index,
    List<SessionListingIndexEntry> entries,
  ) async {
    // The mutated file lives in exactly one directory; refresh only that
    // directory's terms so the next warm boot still validates cleanly.
    final dirs = <String>{for (final entry in entries) _dirOf(entry.path)};
    final dirStats = Map.of(index.dirStats);
    for (final dir in dirs) {
      final refreshed = await _refreshDirStats(dir);
      if (refreshed != null) dirStats[_dirKey(root, dir)] = refreshed;
    }
    await _listingIndexStore.write(
      _fs,
      root,
      index.withEntries(entries).withDirStats(dirStats),
    );
  }

  /// Re-stats one directory's `.jsonl` files for the fingerprint refresh;
  /// null when the directory cannot be listed (the stale terms survive —
  /// the next listing's walk revalidates anyway).
  Future<ListingDirStats?> _refreshDirStats(String dir) async {
    try {
      final listed = await _fs.listDir(dir);
      if (listed.isErr) return null;
      final files = [
        for (final entry in listed.valueOrNull ?? const <FileInfo>[])
          if (entry.kind == FileKind.file && entry.name.endsWith('.jsonl'))
            entry,
      ];
      return _dirStatsOf(files);
    } on Object {
      return null;
    }
  }

  /// The directory part of [path] (both separators, matching the storage
  /// path helpers).
  static String _dirOf(String path) {
    final slash = path.lastIndexOf('/');
    final backslash = path.lastIndexOf(r'\');
    final cut = math.max(slash, backslash);
    return cut <= 0 ? path : path.substring(0, cut);
  }

  // --- Lazy names (issue #2053 AC4). --------------------------------------

  /// Segment-presence knowledge from the last listing walk: primary path
  /// → whether `.part-` siblings were seen in the very directory listing
  /// that found the primary. [sessionNamesQuick] skips its per-session
  /// segment `listDir` for `false` entries (AC8 — one directory read per
  /// session gone); a writer mutation clears the map so a hint can never
  /// outlive the state it was derived from.
  Map<String, bool>? _lastListingParts;

  /// Display names known WITHOUT any name-probe window read: the
  /// persisted listing index's learned names. Boot surfaces render these
  /// immediately and fill the rest in lazily (issue #2053 AC4).
  ///
  /// Each named entry is stat-validated first (a few files — names are
  /// rare): a file whose stats moved since the name was learned has had
  /// records appended (a `/rename` writes a new `session_info`), so its
  /// learned name may be stale and is withheld until the lazy fill
  /// re-learns it. The listing itself heals the entry.
  Future<Map<String, String>> knownSessionNames() async {
    try {
      if (!persistListingIndex) return const {};
      final index = await _listingIndexStore.read(
        _fs,
        await _getSessionsRoot(),
      );
      if (index == null) return const {};
      final names = <String, String>{};
      for (final entry in index.entries) {
        final name = entry.name;
        if (name == null || name.trim().isEmpty) continue;
        final info = await _fs.fileInfo(entry.path);
        final file = info.valueOrNull;
        final unchanged =
            file != null &&
            file.kind == FileKind.file &&
            file.size == entry.sizeBytes &&
            file.mtimeMs == entry.mtimeMs;
        if (unchanged) names[entry.id] = name;
      }
      return names;
    } on Object {
      return const {};
    }
  }

  /// Persists lazily probed display names into the listing index (the
  /// writer side of AC4): the NEXT boot renders those names without a
  /// single name probe. Guarded per name — the file must still carry the
  /// stat pair the index recorded, so an appended rename record (new
  /// stats) invalidates the learned name instead of freezing it. Best
  /// effort: never throws, skips ids the index does not know.
  Future<void> rememberSessionNames(Map<String, String> namesById) async {
    if (!persistListingIndex || namesById.isEmpty) return;
    try {
      final root = await _getSessionsRoot();
      final index = await _listingIndexStore.read(_fs, root);
      if (index == null) return;
      var changed = false;
      final entries = <SessionListingIndexEntry>[];
      for (final entry in index.entries) {
        final learned = await _learnSessionName(entry, namesById[entry.id]);
        if (learned == null) {
          entries.add(entry);
        } else {
          entries.add(learned);
          changed = true;
        }
      }
      if (changed) {
        await _listingIndexStore.write(_fs, root, index.withEntries(entries));
      }
    } on Object {
      // Cache-only: never fail a name probe for its cache.
    }
  }

  /// Returns [entry] with a newly learned [name], or null when the name is
  /// absent/unchanged or the session file moved past the indexed stat pair.
  Future<SessionListingIndexEntry?> _learnSessionName(
    SessionListingIndexEntry entry,
    String? name,
  ) async {
    if (name == null || name.trim().isEmpty || entry.name == name) {
      return null;
    }
    final info = await _fs.fileInfo(entry.path);
    final file = info.valueOrNull;
    final unchanged =
        file != null &&
        file.kind == FileKind.file &&
        file.size == entry.sizeBytes &&
        file.mtimeMs == entry.mtimeMs;
    if (!unchanged) return null;
    return entry.withName(name);
  }

  /// Archive flags known WITHOUT any probe (gh-2864): the persisted
  /// listing index's learned flags, validated against the metadata this
  /// same listing pass collected ([sessions]) — zero extra IO. The index
  /// entries were already cross-checked per file against the walk's stat
  /// data upstream (issue #2053), so an entry whose stat pair still
  /// matches its served metadata is exactly "unchanged since the flag
  /// was learned"; a mismatch means the file moved past the index (or
  /// the index write failed and a stale row disagrees with the fresh
  /// header) and the flag is withheld until the probe re-learns it.
  /// Absent ids mean "unknown", never "active".
  Future<Map<String, bool>> knownSessionArchived(
    List<SessionMetadata> sessions,
  ) async {
    try {
      if (!persistListingIndex) return const {};
      final index = await _listingIndexStore.read(
        _fs,
        await _getSessionsRoot(),
      );
      if (index == null) return const {};
      final byId = {for (final metadata in sessions) metadata.id: metadata};
      final flags = <String, bool>{};
      for (final entry in index.entries) {
        final flag = entry.archived;
        if (flag == null) continue;
        final metadata = byId[entry.id];
        final unchanged =
            metadata != null &&
            metadata.sizeBytes == entry.sizeBytes &&
            (metadata.lastUpdatedAt?.millisecondsSinceEpoch ?? -1) ==
                entry.mtimeMs;
        if (unchanged) flags[entry.id] = flag;
      }
      return flags;
    } on Object {
      return const {};
    }
  }

  /// Runs [task] over [items] with at most [_listConcurrency] in flight;
  /// results keep input order. A failing task fails the whole batch (the
  /// caller's error text names its item).
  Future<List<R>> mapBounded<T, R>(
    List<T> items,
    Future<R> Function(T) task,
  ) async {
    final results = List<R?>.filled(items.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= items.length) return;
        results[i] = await task(items[i]);
      }
    }

    await Future.wait([
      for (var i = 0; i < _listConcurrency && i < items.length; i++) worker(),
    ]);
    return [for (final r in results) r as R];
  }

  /// [_listDir] that skips a failing directory instead of failing the
  /// whole walk: the listing degrades to the readable part of the tree.
  Future<List<FileInfo>?> _listDirOrNull(String dir) async {
    try {
      return await _listDir(dir);
    } on SessionException catch (error) {
      _logListSkip(dir, error);
      return null;
    }
  }

  Future<List<FileInfo>> _listDir(String dir) async => _fsOrThrow(
    await _fs.listDir(dir),
    'Failed to list session directory $dir',
  );

  /// Newest real chat timestamp near the file tail. Bounded to eight
  /// blocks: huge tool/ledger tails must not turn listing into a full scan.
  Future<DateTime?> readLastMessageAt(
    String path, {
    int blockBytes = defaultChunkBytes,
  }) async {
    try {
      final reader = SessionChunkReader(fs: _fs, path: path);
      var chunk = await reader.readTail(maxBytes: blockBytes);
      for (var pass = 0; pass < 8; pass++) {
        for (final entry in chunk.entries.reversed) {
          if (entry.record case MessageRecord(:final message)) {
            if (message.role == 'user' || message.role == 'assistant') {
              return entry.record.timestamp;
            }
          }
        }
        if (!chunk.hasOlder) return null;
        chunk = await reader.readBlockBefore(
          chunk.firstOffset,
          maxBytes: blockBytes,
        );
      }
    } on Object {
      // A timestamp is an optional sort hint, never a reason to drop the
      // session itself from the listing.
    }
    return null;
  }

  Future<SessionMetadata?> _tryLoadSessionMetadata(FileInfo entry) async {
    try {
      return await loadJsonlSessionMetadata(
        _fs,
        entry.path,
        lastUpdatedAt: DateTime.fromMillisecondsSinceEpoch(entry.mtimeMs),
        sizeBytes: entry.size,
      );
    } on SessionException catch (error) {
      // A header that parses but is not a session (receipts, foreign
      // jsonl) is expected noise — silent skip, as before. An unreadable
      // file (transient ENOENT, permission, torn mid-write) is also a
      // skip — but a logged one, so the post-mortem sees what dropped
      // out of the listing instead of a silently shrinking sidebar.
      // Invalid sessions were dropped SILENTLY (no log at all): a cloud
      // file that does not parse simply never reaches the list, which is
      // exactly the «3 chats instead of 4+» the owner keeps hitting.
      _logListSkip(entry.path, error);
      return null;
    }
  }

  /// One `session_list_skip` diagnostic line through the ioRetry logger
  /// (the sink hosts already wire for `session_io_retry`). Silent when
  /// no logger is configured. Issue #2248 (border case): after the FIRST
  /// line of a [list] pass, further skips in the same sweep are counted
  /// and summarized in one `session_list_skips` line at pass end — the
  /// wholesale-failure flood (80+ per sweep) must not bury the log.
  /// Concurrent [list] passes would split the accounting across both;
  /// acceptable for a log summary.
  void _logListSkip(String path, SessionException error) {
    if (!_listSkipLogged) {
      _listSkipLogged = true;
      _ioRetry.logger?.call(
        'session_list_skip path=$path error=${error.message}',
      );
      return;
    }
    _listSkipSuppressed++;
    _listSkipLastPath = path;
    _listSkipLastError = error.message;
  }

  bool _listSkipLogged = false;
  int _listSkipSuppressed = 0;
  String? _listSkipLastPath;
  String? _listSkipLastError;

  Future<List<SessionRecord>> _entriesToFork(
    SessionStorage storage,
    String? entryId,
    ForkPosition position,
  ) async {
    if (entryId == null) return storage.getEntries();
    final target = await storage.getEntry(entryId);
    if (target == null) {
      throw SessionException(
        'Entry $entryId not found',
        code: SessionErrorCode.invalidForkTarget,
      );
    }
    String? effectiveLeafId;
    if (position == ForkPosition.at) {
      effectiveLeafId = target.id;
    } else {
      if (target is! MessageRecord || target.message.role != 'user') {
        throw SessionException(
          'Entry $entryId is not a user message',
          code: SessionErrorCode.invalidForkTarget,
        );
      }
      effectiveLeafId = target.parentId;
    }
    return storage.getPathToRoot(effectiveLeafId);
  }
}

/// Blocked scanner behind [JsonlSessionRepo._readCustomRecordsStreamed];
/// see its docstring. Stateful over the block stream: [scanBlock] feeds
/// latin1-decoded blocks in file order, [finish] returns the decoded
/// records (gating the crash-torn tail, if any).
///
/// Per-block pipeline: `latin1.decode` (byte→char identity memcpy —
/// measured 3x cheaper than validating `utf8.decode`, 322ms vs 941ms
/// on a 434MB marathon file), then gate-hit scanning via native
/// `String.indexOf` — hits are as rare as the records themselves (14
/// on that file), so full lines materialize only around an actual hit
/// instead of substring-copying every line for a per-line `contains`.
/// latin1 is byte-exact for the ASCII gate and line feeds, and
/// `latin1.encode` restores a matching line's original bytes for the
/// real `utf8.decode` + `jsonDecode` — semantics identical to the
/// whole-file path.
final class _CustomRecordBlockScanner {
  _CustomRecordBlockScanner(Set<String> types)
    : _types = types,
      // Gate on the serialized field shape, not the bare type word: a
      // loose substring gate passes every content line merely MENTIONING
      // the type (1206 giant tool-result lines on a real marathon
      // session, ~1.5s of pointless jsonDecode); the field-shaped gate
      // passes the 14 real records. The writer is our own compact
      // jsonEncode — the no-space shape is deterministic; the
      // parsed-record check in _gateLine still decides correctness, the
      // gate only prunes.
      _gates = [for (final t in types) '"customType":"$t"'];

  final Set<String> _types;
  final List<String> _gates;
  final _records = <CustomRecord>[];

  /// Open line fragment carried across block boundaries (a line can
  /// exceed one block, e.g. a 32KB message line).
  final _carry = StringBuffer();

  /// Pre-filter probe: the common prefix of all gates (for the boot-time
  /// steering scan that is `"customType":"steering`) collapses the block
  /// pre-filter to ONE contains pass — pure-Dart string search tops out
  /// near 1.3GB/s on this VM, so two passes over a marathon file cost a
  /// visible ~0.7s on their own. Too-short prefixes (degenerate type
  /// sets) fall back to per-gate contains.
  late final String _probe = _commonPrefix(_gates);

  bool _blockMayMatch(String text) =>
      _probe.length >= 6 ? text.contains(_probe) : _gates.any(text.contains);

  void _gateLine(String line) {
    if (_gates.any(line.contains)) {
      JsonlSessionRepo._decodeCustomRecord(
        json_conv.utf8.decode(json_conv.latin1.encode(line)),
        _types,
        _records,
      );
    }
  }

  /// Feeds one latin1-decoded block (file order).
  void scanBlock(String text) {
    // Complete the carried open line first, in EVERY path: a gate can
    // span a block boundary (half in the carry, half in this block's
    // head), so neither block's own scan sees it whole.
    final firstNl = text.indexOf('\n');
    if (firstNl < 0) {
      _carry.write(text); // the whole block is inside one open line
      return;
    }
    final hadCarry = _carry.isNotEmpty;
    if (hadCarry) {
      _gateLine(_carry.toString() + text.substring(0, firstNl));
      _carry.clear();
    }
    // Block pre-filter: gate hits are as rare as the records themselves
    // (14 on a real 434MB marathon file), and native `String.contains`
    // over the block is ~12x faster than an `indexOf` hit-walk
    // (measured), so most blocks cost two memchr passes and no line
    // work at all.
    if (_blockMayMatch(text)) {
      // Hit-scan inside the matching block: only a real gate occurrence
      // materializes its line. When nothing was carried, text[0..firstNl]
      // is a COMPLETE line (the previous block ended exactly on '\n') and
      // must be scanned too — starting at firstNl + 1 would silently skip
      // a block-boundary-aligned record.
      _scanGateHits(hadCarry ? firstNl + 1 : 0, text);
    }
    // Carry the trailing open fragment (after the last newline); a line
    // may span into a later matching block.
    final lastNl = text.lastIndexOf('\n');
    if (lastNl + 1 < text.length) _carry.write(text.substring(lastNl + 1));
  }

  /// Gates every line in [text] at or after [scanFrom] that contains one
  /// of the gates. A line can hit several gates (or one gate twice) —
  /// each distinct line is decoded once.
  void _scanGateHits(int scanFrom, String text) {
    final decodedLines = <(int, int)>{};
    for (final gate in _gates) {
      var from = scanFrom;
      for (;;) {
        final hit = text.indexOf(gate, from);
        if (hit < 0) break;
        from = hit + 1;
        final lineStart = text.lastIndexOf('\n', hit) + 1;
        final lineEnd = text.indexOf('\n', hit);
        if (lineEnd < 0) break; // runs past the block — the carry ends it
        if (decodedLines.add((lineStart, lineEnd))) {
          _gateLine(text.substring(lineStart, lineEnd));
        }
      }
    }
  }

  /// Gates the crash-torn tail (a final line without a trailing newline —
  /// a half-written line fails jsonDecode and is skipped) and returns the
  /// decoded records.
  List<CustomRecord> finish() {
    if (_carry.isNotEmpty) _gateLine(_carry.toString());
    return _records;
  }

  /// Longest common prefix of [strings] ('' when empty input).
  static String _commonPrefix(List<String> strings) {
    if (strings.isEmpty) return '';
    var prefix = strings.first;
    for (final s in strings.skip(1)) {
      while (!s.startsWith(prefix)) {
        prefix = prefix.substring(0, prefix.length - 1);
        if (prefix.isEmpty) return '';
      }
    }
    return prefix;
  }
}

/// One memoized custom-record scan (gh-1734): the exact scan parameters
/// plus the stat fingerprint of every scanned chain file. Any parameter
/// or stat difference misses.
final class _CustomRecordScanMemo {
  _CustomRecordScanMemo({
    required this.types,
    required this.lastSegmentOnly,
    required this.tailCapBytes,
    required this.fingerprint,
    required this.records,
  });

  final Set<String> types;
  final bool lastSegmentOnly;
  final int? tailCapBytes;
  final Map<String, (int, int)> fingerprint;
  final List<CustomRecord> records;

  bool matches({
    required Set<String> types,
    required bool lastSegmentOnly,
    required int? tailCapBytes,
    required Map<String, FingerprintSpanPair> fingerprint,
  }) {
    if (this.lastSegmentOnly != lastSegmentOnly) return false;
    if (this.tailCapBytes != tailCapBytes) return false;
    if (this.types.length != types.length) return false;
    if (!this.types.containsAll(types)) return false;
    if (this.fingerprint.length != fingerprint.length) return false;
    for (final entry in this.fingerprint.entries) {
      if (fingerprint[entry.key] != entry.value) return false;
    }
    return true;
  }
}
