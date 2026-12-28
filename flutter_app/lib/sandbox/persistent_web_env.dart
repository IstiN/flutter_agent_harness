// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

// `package:meta`'s `@protected`, NOT flutter's foundation re-export: this
// file must stay compilable by plain dart2js (no flutter SDK) so the chrome
// drive E2E harness (test/browser_ext/drive_web_e2e_test.dart) can compile
// the REAL web sandbox persistence layer for the browser. The annotation is
// the identical meta class foundation re-exports.
import 'package:meta/meta.dart' show protected;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/services/web_cpu/cpu_codec.dart';

typedef ListListPair = (List<String>, List<(String, Uint8List)>);

/// An [ExecutionEnv] wrapper that mirrors the delegate's filesystem into an
/// [FsSnapshotStore] so the web sandbox (an in-memory FS) survives page
/// reloads.
///
/// Non-session mutations (`write*`, `appendFile`, `createDir`, `remove`) and
/// every [exec] — the shell operates on the delegate's memory FS directly,
/// so any command may have changed the tree — schedule a debounced full-tree
/// snapshot. On an already-v2 store, a direct session-file mutation instead
/// saves just that per-path record eagerly. Recursive session changes and v1
/// migration retain the full-tree path, whose synchronous export remains the
/// point-in-time boundary for non-session data and migration consistency.
///
/// Mirroring the extension twin's #228/#236 fix, the store is a record map,
/// not one blob (issue #237):
///
///  * the versioned JSON envelope under [storageKey] holds the whole tree
///    EXCEPT session files, so it stays small and an oversized session can
///    never take unrelated saves down with it (quota isolation);
///  * one record per session file under [sessionKeyPrefix] — the
///    `JsonlSessionRepo` transcripts under `/sessions/`. Session records
///    are version-independent (an envelope schema bump can no longer wipe
///    chat history) and fail one-at-a-time: a torn or over-quota record
///    damages at most that session.
///
/// A v1 envelope (sessions inline) is migrated on restore, never wiped; an
/// unreadable or newer-version envelope is copied to [backupKey] before
/// any save may overwrite it. Snapshots still encode from the synchronous
/// point-in-time export (#201 — the session path rides that fix), and the
/// unload flush carries session records like everything else. Persistence
/// problems never crash boot; post-boot save failures stay dirty and retry
/// on the next mutation or [flush].
///
/// Restore happens in [restore], awaited by `createPlatformEnv` before the
/// `AgentService` is built.
///
/// Two ordering guarantees pin the migration promise (issue #238, ported
/// with #240): the v1 envelope is replaced by the session-stripped v2
/// shape only in a pass that wrote EVERY session record — until then it
/// is the only durable copy of the sessions, so a failed record write
/// leaves it untouched — and stale-record eviction runs FIRST, so a later
/// failure in the pass cannot resurrect a deleted session. Residual: a
/// crash between the fs removal and the eviction step resurrects that
/// one session on next boot — deletion metadata, never chat data.
base class PersistentWebExecutionEnv extends ForwardingFs
    with ForwardingBackgroundShell, ForwardingRangedReadFs {
  PersistentWebExecutionEnv._(super.delegate, this._store, this._persistDelay)
    : _cpuCodec = WebCpuCodec(workerIdleTimeout: const Duration(seconds: 15));

  /// Shared with mobile's mount/persistence composition (gh-2052).
  @protected
  PersistentWebExecutionEnv.shared(
    super.delegate,
    this._store,
    this._persistDelay,
  ) : _cpuCodec = WebCpuCodec(workerIdleTimeout: const Duration(seconds: 15));

  /// Restores a subtype before exposing it to boot.
  @protected
  static Future<T> restoreSubtype<T extends PersistentWebExecutionEnv>(
    ExecutionEnv delegate,
    FsSnapshotStore store,
    T Function(
      ExecutionEnv delegate,
      FsSnapshotStore store,
      Duration persistDelay,
    )
    create, {
    Duration persistDelay = const Duration(milliseconds: 800),
  }) async {
    final env = create(delegate, store, persistDelay);
    await env._restore();
    return env;
  }

  /// Store key holding the versioned JSON envelope (the whole tree EXCEPT
  /// session files).
  static const storageKey = 'sandbox';

  /// Store key an unreadable envelope is preserved under (issue #237).
  static const backupKey = '$storageKey.bak';

  /// Per-session-file record key prefix: `sandbox.session<path>` (issue
  /// #237, mirroring the extension twin's `faFs.session`).
  static const sessionKeyPrefix = '$storageKey.session';

  /// Per-file record key prefix for large/Drive-mounted/voice-archive files:
  /// `sandbox.file<path>`. Keeping `/drive/...` and `/generated/voice/...`
  /// files in their own records prevents a single 1 KB edit from re-encoding
  /// 600+ files (~120 MB) into a monolithic JSON envelope.
  static const fileKeyPrefix = '$storageKey.file';

  /// Envelope schema version. v2 moves session files out of the envelope
  /// into [sessionKeyPrefix] records (issue #237). v1 envelopes restore
  /// (migration); anything else is backed up under [backupKey], never
  /// silently discarded.
  static const snapshotVersion = 2;

  /// Session files under the app's sessions root (see `sessions_root.dart`
  /// + `JsonlSessionRepo`: `/sessions/<encoded-cwd>/<ts>_<id>.jsonl`).
  /// Keep in sync with that layout.
  static final _sessionPathPattern = RegExp(r'^(/drive)?/sessions/.+\.jsonl$');

  static bool _isSessionPath(String path) => _sessionPathPattern.hasMatch(path);

  static bool _isDiagnosticLogPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.endsWith('/logs/app.log') || normalized == 'logs/app.log';
  }

  /// Ephemeral liveness markers written periodically by the messaging fabric
  /// (every few seconds during live voice/inbox loops). Persisting them into
  /// the monolithic non-session envelope forced a full-tree base64 + JSON
  /// rewrite of the entire sandbox on every heartbeat tick.
  static bool _isEphemeralPresencePath(String path) {
    final normalized = path.replaceAll('\\', '/');
    return normalized.endsWith('/.heartbeat') ||
        normalized.endsWith('/.presence') ||
        normalized.contains('/.presence/') ||
        normalized.startsWith('.presence/') ||
        normalized.endsWith('.lease.json') ||
        normalized == '.heartbeat' ||
        normalized == '.presence';
  }

  static bool _isExcludedFromEnvelope(String path) =>
      _isEphemeralPresencePath(path) || _isDiagnosticLogPath(path);

  /// Files at or above this size are stored as individual [fileKeyPrefix]
  /// records even outside the known high-churn subtrees.
  static const int kPerFileThresholdBytes = 64 * 1024;

  static bool _isPerFilePath(String path, [int? byteLength]) {
    if (_isSessionPath(path) || _isExcludedFromEnvelope(path)) return false;
    final normalized = path.replaceAll('\\', '/');
    if (normalized.startsWith('/drive/generated/voice/') ||
        normalized.startsWith('/generated/voice/') ||
        normalized.startsWith('/drive/apps/')) {
      return true;
    }
    return byteLength != null && byteLength >= kPerFileThresholdBytes;
  }

  static String? _filePathOfKey(String key) {
    if (!key.startsWith(fileKeyPrefix)) return null;
    final path = key.substring(fileKeyPrefix.length);
    if (!path.startsWith('/') ||
        _isSessionPath(path) ||
        _isExcludedFromEnvelope(path)) {
      return null;
    }
    return path;
  }

  /// True when a mutation at [path] touches session data: the session
  /// files themselves, the sessions root (a recursive wipe takes the
  /// sessions with it), or the fs root. Session-affecting mutations
  /// persist eagerly (skip the debounce).
  static bool _affectsSessions(String path) =>
      _isSessionPath(path) ||
      path == '/' ||
      path.isEmpty ||
      path == '/sessions' ||
      path == '/drive/sessions';

  /// Maps a store key back to its session path, or null when the key is
  /// not a session record (validated against the session path shape so a
  /// foreign `sandbox.session…`-ish key can't inject arbitrary paths).
  static String? _sessionPathOfKey(String key) {
    if (!key.startsWith(sessionKeyPrefix)) return null;
    final path = key.substring(sessionKeyPrefix.length);
    return _isSessionPath(path) ? path : null;
  }

  final FsSnapshotStore? _store;
  final Duration _persistDelay;
  final WebCpuCodec _cpuCodec;

  Timer? _timer;
  int _fullPersists = 0;

  /// Last content hash per path. Encoded base64 is NOT retained: the
  /// previous cache held a second copy of the whole sandbox (about 113 MB
  /// in the scroll heap, including a 23 MB session payload).
  final Map<String, String> _contentSha = {};

  /// Fingerprint of the last envelope written (dirs + non-session files).
  String? _envelopeFingerprint;

  /// Last written envelope entries (`d:<dir>` / `f:<path>` -> sha) for
  /// attributing envelope-fingerprint invalidations in perf logs.
  Map<String, String> _lastEnvelopeEntries = const {};

  /// Envelope JSON writes skipped because non-session content was unchanged.
  int debugSkippedEnvelopeWrites = 0;

  /// Session-record writes skipped because that file was unchanged.
  int debugSkippedSessionWrites = 0;

  /// Files actually base64-encoded by full-tree saves (test observability).
  int debugEncodedFiles = 0;

  /// Files reused from [_encodedCache] (test observability).
  int debugReusedEncodings = 0;

  /// Files hashed with SHA-256 by full-tree saves (test observability).
  int debugHashedFiles = 0;

  /// Files whose SHA-256 was reused because the delegate reported the same
  /// content revision as the previous full-tree save (test observability).
  int debugReusedHashes = 0;

  /// Content revision each [_contentSha] entry was computed at, when the
  /// delegate exports revisions ([MemoryFsSnapshot.revisions]).
  final Map<String, int> _contentRevision = {};
  bool _dirty = false;

  /// A non-session mutation, shell exec, recursive session mutation, or v1
  /// migration needs the atomic whole-tree fallback. A direct session-file
  /// mutation on an already-v2 store does not: it uses the per-path set.
  bool _fullSnapshotDirty = false;
  final Set<String> _dirtySessionPaths = <String>{};
  final Set<String> _dirtyFilePaths = <String>{};

  bool _disposed = false;
  Future<void>? _saving;

  /// Session-record keys currently present in the store (seeded at
  /// restore, rewritten after each successful save). Saves remove ONLY
  /// keys whose session file the user deleted — never live session data
  /// (issue #237, eviction vector).
  Set<String> _knownSessionKeys = {};
  Set<String> _knownFileKeys = {};

  /// True while the stored envelope is still the pre-migration v1
  /// (sessions inline): the only durable copy of the chat history until a
  /// save pass writes every session record and replaces it with v2
  /// (issue #238 F1, ported with #240).
  bool _envelopeIsV1 = false;

  /// One console warning per failure burst; reset by the next successful
  /// save so a NEW outage is reported again.
  bool _persistErrorLogged = false;

  /// Creates the wrapper and replays the stored snapshot into [delegate].
  static Future<PersistentWebExecutionEnv> restore(
    ExecutionEnv delegate,
    FsSnapshotStore store, {
    Duration persistDelay = const Duration(milliseconds: 800),
  }) async {
    final env = PersistentWebExecutionEnv._(delegate, store, persistDelay);
    await env._restore();
    return env;
  }

  Future<void> _restore() async {
    final store = _store;
    if (store == null) return;
    Map<String, String> all;
    try {
      all = await store.load();
    } on Object {
      return; // Storage unavailable (blocked, private mode) → clean start.
    }
    // 1. The envelope: the non-session tree. v1 (sessions inline)
    //    migrates; anything unreadable or newer-version is backed up
    //    BEFORE the first save could overwrite it — version bumps must
    //    never wipe (issue #237 vector 2).
    final raw = all[storageKey];
    if (raw != null && raw.isNotEmpty) {
      final restoredV1 = await restoreSnapshotEnvelope(
        delegate,
        raw,
        snapshotVersion,
      );
      if (restoredV1 == null) {
        try {
          await store.save({backupKey: raw});
        } on Object {
          // Backup failed (blocked storage): boot continues clean either
          // way.
        }
      } else {
        // A v1 envelope just came back to life: until a save pass has
        // written every session record and replaced it, it stays the only
        // durable copy of the sessions (issue #238 F1).
        _envelopeIsV1 = restoredV1;
      }
    }
    // 2. Per-file records (/drive/*, /generated/voice/*) overlay the
    //    envelope and seed their eviction set.
    _knownFileKeys.addAll(
      await restoreSessionRecords(delegate, all, _filePathOfKey),
    );
    // 3. Session records overlay the envelope (version-independent keys,
    //    newer-or-equal truth) and seed the eviction set (#237).
    _knownSessionKeys.addAll(
      await restoreSessionRecords(delegate, all, _sessionPathOfKey),
    );
  }

  /// Point-in-time copy of the delegate tree: dirs and file bytes. Memory
  /// delegates go through [FsSnapshotExporter.exportSnapshot] — a
  /// synchronous deep copy with no yield points (#201); anything else
  /// keeps the historical async walk.
  Future<_ExportedSnapshotTree> _exportTree() async {
    if (delegate case final FsSnapshotExporter exporter) {
      final snapshot = exporter.exportSnapshot();
      return (
        dirs: snapshot.dirs,
        files: [
          for (final file in snapshot.files.entries) (file.key, file.value),
        ],
        revisions: snapshot.revisions,
      );
    }
    final dirs = <String>[];
    final files = <(String, Uint8List)>[];
    Future<void> walk(String dir) async {
      final entries = (await delegate.listDir(dir)).valueOrNull;
      if (entries == null) return;
      for (final entry in entries) {
        if (entry.kind == FileKind.directory) {
          dirs.add(entry.path);
          await walk(entry.path);
        } else {
          final bytes = (await delegate.readBinaryFile(entry.path)).valueOrNull;
          if (bytes != null) files.add((entry.path, bytes));
        }
      }
    }

    await walk(delegate.cwd);
    return (dirs: dirs, files: files, revisions: const <String, int>{});
  }

  void _schedulePersist({bool session = false, bool fullSnapshot = true}) {
    if (_disposed) return;
    _dirty = true;
    _fullSnapshotDirty |= fullSnapshot;
    _timer?.cancel();
    _timer = Timer(_persistDelay, () => unawaited(_persistNow()));
    if (session) {
      // Session mutations skip the debounce (issue #228 vector 3, ported
      // with #240): the page can crash at any moment and
      // beforeunload/visibilitychange only cover graceful unloads — a
      // pending window is how a transcript tail vanishes. Saves serialize
      // through _persistNow, so a burst of appends coalesces into the
      // in-flight loop's next pass; the timer stays armed as the
      // backstop for the join-a-dying-save race.
      unawaited(_persistNow());
    }
  }

  /// Persists immediately when changes are pending. Awaits any in-flight
  /// save (an eager session save may already hold the loop with [_dirty]
  /// cleared) — and since a mutation racing that pass re-arms [_dirty],
  /// gives the re-armed pass one turn too, so after [flush] returns all
  /// mutations so far are stored (a failed pass stays dirty for the next
  /// mutation or flush retry).
  Future<void> flush() async {
    _timer?.cancel();
    if (_dirty) {
      final joined = _saving;
      if (joined != null) {
        await joined;
        if (_dirty) {
          _timer?.cancel();
          await _persistNow();
        }
      } else {
        await _persistNow();
      }
    }
    final inFlight = _saving;
    if (inFlight != null) await inFlight;
  }

  /// Serializes saves: concurrent callers share one in-flight loop.
  Future<void> _persistNow() {
    if (_disposed) return Future.value();
    return _saving ??= _persistLoop().whenComplete(() => _saving = null);
  }

  Future<void> _persistLoop() async {
    while (_dirty && !_disposed) {
      _dirty = false;
      final fullSnapshot =
          _fullSnapshotDirty ||
          _envelopeIsV1 ||
          (_dirtySessionPaths.isEmpty && _dirtyFilePaths.isEmpty);
      if (fullSnapshot) _fullSnapshotDirty = false;
      try {
        if (fullSnapshot) {
          await _saveOnce();
        } else {
          await _saveDirtyRecordsOnce();
        }
        _persistErrorLogged = false;
      } on Object catch (error) {
        // Save failed (quota, blocked storage): stay dirty so the next
        // mutation or flush retries; never break the sandbox over it.
        // Log once per failure burst — a silent permanent failure here is
        // how sessions "disappeared" (nothing ever reached storage).
        if (!_persistErrorLogged) {
          _persistErrorLogged = true;
          // ignore: avoid_print
          print('[fah] sandbox persist failed (changes NOT saved): $error');
        }
        if (fullSnapshot) _fullSnapshotDirty = true;
        _dirty = true;
        return;
      }
    }
  }

  /// Saves only session files touched since the last pass. The delegate's
  /// binary read is the per-file point-in-time copy; large records then
  /// Base64-encode in the trusted browser worker (small records stay local),
  /// and independent records yield to the event loop between saves. A
  /// mutation racing a store write re-adds its path,
  /// so the serialized loop persists that newer value before [flush] ends.
  Future<void> _saveDirtyRecordsOnce() async {
    final store = _store;
    if (store == null) {
      _dirtySessionPaths.clear();
      _dirtyFilePaths.clear();
      return;
    }
    final sessionPaths = _dirtySessionPaths.toList();
    _dirtySessionPaths.clear();
    final filePaths = _dirtyFilePaths.toList();
    _dirtyFilePaths.clear();
    var failed = false;
    var idx = 0;
    Future<void> persistOne(
      String path,
      String prefix,
      Set<String> knownKeys,
      Set<String> retrySet,
    ) async {
      if (idx++ > 0) await Future<void>.delayed(Duration.zero);
      final key = '$prefix$path';
      try {
        final result = await delegate.readBinaryFile(path);
        final bytes = result.valueOrNull;
        if (bytes != null) {
          await store.save({key: await _cpuCodec.encodeBase64(bytes)});
          knownKeys.add(key);
          _contentSha[path] = cryptoSha256(bytes);
          _contentRevision.remove(path);
        } else {
          final error = result.errorOrNull!;
          if (error.code != FileErrorCode.notFound &&
              error.code != FileErrorCode.isDirectory) {
            throw StateError('could not read $path for persistence: $error');
          }
          if (knownKeys.contains(key)) {
            await store.remove([key]);
            knownKeys.remove(key);
          }
          _contentSha.remove(path);
          _contentRevision.remove(path);
        }
      } on Object {
        failed = true;
        retrySet.add(path);
      }
    }

    for (final path in sessionPaths) {
      await persistOne(
        path,
        sessionKeyPrefix,
        _knownSessionKeys,
        _dirtySessionPaths,
      );
    }
    for (final path in filePaths) {
      await persistOne(path, fileKeyPrefix, _knownFileKeys, _dirtyFilePaths);
    }
    if (failed) {
      throw StateError('a per-file record could not be saved (quota?)');
    }
  }

  /// One save pass: eviction of records whose session file was deleted
  /// FIRST (issue #238 F2 — a later failure in the pass must not
  /// resurrect a deleted session), then session records (each its own
  /// store record, so an over-quota session fails ALONE and
  /// previously-saved records are never touched), then the session-free
  /// envelope — but never while the stored envelope is still the v1
  /// migration source and a record write failed: until every session
  /// record is durable, that envelope is the only durable copy of the
  /// sessions (issue #237 vector 2 × #238 F1). Throws when anything
  /// failed — the caller re-arms the retry.
  Future<void> _saveOnce() async {
    final store = _store;
    if (store == null) return;
    // This pass writes every session record, so paths dirtied before the
    // atomic export are covered. Mutations during the save re-add their
    // paths and remain for the serialized loop's next pass.
    _dirtySessionPaths.clear();
    _dirtyFilePaths.clear();
    final (dirs: dirs, files: treeFiles, revisions: revisions) =
        await _exportTree();
    final pass = _SnapshotSavePass(store, dirs, treeFiles, revisions);
    _hashSnapshotFiles(pass);
    _fingerprintSnapshotEnvelope(pass);
    await _encodeSnapshotFiles(pass);
    _logSnapshotPersist(pass);
    _classifySnapshotFiles(pass);
    await _writeSnapshotPass(pass);
  }

  void _hashSnapshotFiles(_SnapshotSavePass pass) {
    for (var i = 0; i < pass.treeFiles.length; i++) {
      _hashSnapshotFile(pass, i);
    }
  }

  void _hashSnapshotFile(_SnapshotSavePass pass, int i) {
    final (path, bytes) = pass.treeFiles[i];
    final sha = _snapshotFileHash(path, bytes, pass.revisions[path]);
    pass.shas[i] = sha;
    if (_belongsInSnapshotEnvelope(path, bytes)) {
      pass.envelopeParts.add('f:$path:$sha');
      pass.currentEnvelopeEntries['f:$path'] = sha;
    }
  }

  String _snapshotFileHash(String path, Uint8List bytes, int? revision) {
    // Hashing the whole tree (every session file included) on the main
    // thread froze session switches for ~1.7 s. A file whose delegate
    // revision is unchanged since its cached hash was computed cannot
    // have different bytes, so reuse that hash instead of re-reading it.
    final cachedSha = _contentSha[path];
    final String sha;
    if (revision != null &&
        cachedSha != null &&
        _contentRevision[path] == revision) {
      sha = cachedSha;
      debugReusedHashes++;
    } else {
      sha = cryptoSha256(bytes);
      debugHashedFiles++;
    }
    if (revision != null) {
      _contentRevision[path] = revision;
    } else {
      _contentRevision.remove(path);
    }
    return sha;
  }

  bool _belongsInSnapshotEnvelope(String path, Uint8List bytes) {
    return !_isSessionPath(path) &&
        !_isPerFilePath(path, bytes.length) &&
        !_isExcludedFromEnvelope(path);
  }

  void _fingerprintSnapshotEnvelope(_SnapshotSavePass pass) {
    pass.envelopeParts.sort();
    pass.envelopeFingerprint = pass.envelopeParts.join('\n');
    pass.envelopeUnchanged =
        _envelopeFingerprint != null &&
        _envelopeFingerprint == pass.envelopeFingerprint &&
        !_envelopeIsV1;
    if (pass.envelopeUnchanged) return;
    if (_envelopeFingerprint == null) {
      pass.changedEnvelopePaths = const ['<initial>'];
      return;
    }
    final diffs = _changedSnapshotEntries(pass.currentEnvelopeEntries);
    if (diffs.length < 3) {
      _addRemovedSnapshotEntries(pass.currentEnvelopeEntries, diffs);
    }
    pass.changedEnvelopePaths = diffs;
  }

  List<String> _changedSnapshotEntries(Map<String, String> current) {
    final diffs = <String>[];
    for (final entry in current.entries) {
      final prev = _lastEnvelopeEntries[entry.key];
      if (prev == null) {
        diffs.add('+${entry.key}');
      } else if (prev != entry.value) {
        diffs.add('~${entry.key}');
      }
      if (diffs.length >= 3) break;
    }
    return diffs;
  }

  void _addRemovedSnapshotEntries(
    Map<String, String> current,
    List<String> diffs,
  ) {
    for (final key in _lastEnvelopeEntries.keys) {
      if (!current.containsKey(key)) {
        diffs.add('-$key');
        if (diffs.length >= 3) break;
      }
    }
  }

  bool _needsSnapshotEncoding(_SnapshotSavePass pass, int i) {
    final (path, bytes) = pass.treeFiles[i];
    final isSession = _isSessionPath(path);
    final isPerFile = _isPerFilePath(path, bytes.length);
    if (_isExcludedFromEnvelope(path)) return false;
    if (isSession) {
      return !_isUnchangedSnapshotRecord(
        path,
        pass.shas[i],
        '$sessionKeyPrefix$path',
        _knownSessionKeys,
      );
    }
    if (isPerFile) {
      return !_isUnchangedSnapshotRecord(
        path,
        pass.shas[i],
        '$fileKeyPrefix$path',
        _knownFileKeys,
      );
    }
    return !pass.envelopeUnchanged;
  }

  bool _isUnchangedSnapshotRecord(
    String path,
    String sha,
    String key,
    Set<String> known,
  ) {
    return _contentSha[path] == sha && known.contains(key);
  }

  Future<void> _encodeSnapshotFiles(_SnapshotSavePass pass) async {
    for (var i = 0; i < pass.treeFiles.length; i++) {
      if (_needsSnapshotEncoding(pass, i)) {
        final (_, bytes) = pass.treeFiles[i];
        pass.pendingIndexes.add(i);
        pass.pendingBytes.add(bytes);
      } else {
        debugReusedEncodings++;
      }
    }
    if (pass.pendingBytes.isEmpty) return;
    final fresh = await _cpuCodec.encodeBase64Batch(pass.pendingBytes);
    for (var j = 0; j < pass.pendingIndexes.length; j++) {
      pass.encodedFiles[pass.pendingIndexes[j]] = fresh[j];
      debugEncodedFiles++;
    }
  }

  void _classifySnapshotFiles(_SnapshotSavePass pass) {
    for (var i = 0; i < pass.treeFiles.length; i++) {
      final (path, bytes) = pass.treeFiles[i];
      final encoded = pass.encodedFiles[i];
      if (_isSessionPath(path)) {
        final key = '$sessionKeyPrefix$path';
        if (encoded == null) {
          pass.unchangedSessionKeys.add(key);
          debugSkippedSessionWrites++;
        } else {
          pass.sessionRecords[key] = encoded;
        }
      } else if (_isPerFilePath(path, bytes.length)) {
        _classifySnapshotPerFile(pass, '$fileKeyPrefix$path', encoded);
      } else if (encoded != null) {
        pass.envelopeFiles.add({'path': path, 'data': encoded});
      }
      _contentSha[path] = pass.shas[i];
    }
    final livePaths = {for (final (path, _) in pass.treeFiles) path};
    _contentSha.removeWhere((path, _) => !livePaths.contains(path));
    _contentRevision.removeWhere((path, _) => !livePaths.contains(path));
    pass.liveSessionKeys = {
      ...pass.sessionRecords.keys,
      ...pass.unchangedSessionKeys,
    };
    pass.liveFileKeys = {...pass.fileRecords.keys, ...pass.unchangedFileKeys};
  }

  void _classifySnapshotPerFile(
    _SnapshotSavePass pass,
    String key,
    String? encoded,
  ) {
    if (encoded == null) {
      pass.unchangedFileKeys.add(key);
    } else {
      pass.fileRecords[key] = encoded;
    }
  }

  Future<void> _evictSnapshotRecords(
    _SnapshotSavePass pass,
    Set<String> known,
    Set<String> live,
  ) async {
    final stale = known.difference(live);
    if (stale.isEmpty) return;
    try {
      await pass.store.remove(stale);
      known.removeAll(stale);
    } on Object {
      pass.failed = true; // retried by the next pass
    }
  }

  Future<bool> _writeSnapshotRecords(
    _SnapshotSavePass pass,
    Map<String, String> records,
  ) async {
    var recordFailed = false;
    for (final record in records.entries) {
      try {
        await pass.store.save({record.key: record.value});
      } on Object {
        pass.failed = true; // This record stays dirty; the rest keep saving.
        recordFailed = true;
      }
    }
    return recordFailed;
  }

  Future<void> _writeSnapshotPass(_SnapshotSavePass pass) async {
    // Evict ONLY records whose session file is gone from the tree (user
    // delete / session reset); live session data is never dropped (issue
    // #237 vector 1). Runs before the writes so nothing later in the
    // pass can skip it.
    await _evictSnapshotRecords(pass, _knownSessionKeys, pass.liveSessionKeys);
    await _evictSnapshotRecords(pass, _knownFileKeys, pass.liveFileKeys);
    await _writeSnapshotRecords(pass, pass.sessionRecords);
    final fileRecordFailed = await _writeSnapshotRecords(
      pass,
      pass.fileRecords,
    );
    if (pass.failed && (_envelopeIsV1 || fileRecordFailed)) {
      // Migration ordering (issue #238 F1): overwriting the v1 envelope
      // with the session-stripped v2 shape while a record write failed
      // would destroy the only durable copy of the sessions. Already-v2
      // envelopes keep flowing below: their sessions live in their own
      // records, so a failed record costs at most that session's
      // unsaved tail.
      throw StateError(
        'a session record could not be saved (quota?); keeping the v1 '
        'envelope as the only durable copy of the sessions',
      );
    }
    if (pass.envelopeUnchanged) {
      debugSkippedEnvelopeWrites++;
    } else {
      await pass.store.save({
        storageKey: await _cpuCodec.encodeJson({
          'version': snapshotVersion,
          'dirs': pass.dirs,
          'files': pass.envelopeFiles,
        }),
      });
      _envelopeFingerprint = pass.envelopeFingerprint;
      _lastEnvelopeEntries = pass.currentEnvelopeEntries;
    }
    if (pass.failed) {
      throw StateError('a session record could not be saved (quota?)');
    }
    _envelopeIsV1 = false;
    _knownSessionKeys = pass.liveSessionKeys;
    _knownFileKeys = pass.liveFileKeys;
  }

  void _logSnapshotPersist(_SnapshotSavePass pass) {
    _fullPersists++;
    if (pass.encodeWatch.elapsedMilliseconds >= 100 ||
        _fullPersists % 10 == 0 ||
        (!pass.envelopeUnchanged && _envelopeFingerprint != null)) {
      final changedSuffix = pass.changedEnvelopePaths.isEmpty
          ? ''
          : ' changed=${pass.changedEnvelopePaths.join(',')}';
      // ignore: avoid_print
      print(
        '[perf] sandbox persist full count=$_fullPersists '
        'files=${pass.treeFiles.length} bytes=${pass.snapshotBytes} '
        'encoded=${pass.pendingBytes.length} skippedEnv=${pass.envelopeUnchanged} '
        'encodeMs=${pass.encodeWatch.elapsedMilliseconds}$changedSuffix',
      );
    }
  }

  /// True when mutations since the last completed save are still
  /// unpersisted (including a save that failed and armed the retry).
  bool get hasPendingChanges => _dirty;

  /// Best-effort persistence for page unload: the web bootstrap binds this
  /// to `beforeunload` and `visibilitychange(hidden)` (see
  /// `bindUnloadFlush` in `unload_flush.dart`). Without it, a panel unload
  /// inside the 800 ms debounce window silently dropped the last mutations
  /// (issue #201 — and the extension side panel unloads on every close).
  /// Returns the flush future so tests can await it; browser event
  /// handlers fire-and-forget it.
  Future<void> onPageUnload() => flush();

  /// Stops the debounce timer. Pending unsaved changes are dropped; call
  /// [flush] first when they matter.
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    unawaited(_cpuCodec.dispose());
  }

  /// Direct session-file mutations on v2 persist just their own records.
  /// Every other mutation keeps the full-tree fallback (debounced except
  /// for recursive/session-root changes); every exec may have changed the
  /// tree behind the wrapper and therefore always takes that fallback.
  @override
  void afterMutation(String path) {
    // Diagnostic log appends happen on every debug line (voice mic peaks,
    // STT sends, drive traces). A full-tree snapshot + IndexedDB rewrite
    // for each burst hitched scrolling. The in-memory ring buffer is the
    // copy the settings screen exports.
    if (_isDiagnosticLogPath(path) || _isEphemeralPresencePath(path)) return;
    if (_isSessionPath(path) && !_envelopeIsV1) {
      _dirtySessionPaths.add(path);
      _schedulePersist(session: true, fullSnapshot: false);
      return;
    }
    if (_isPerFilePath(path) && !_envelopeIsV1) {
      _dirtyFilePaths.add(path);
      _schedulePersist(session: false, fullSnapshot: false);
      return;
    }
    _schedulePersist(session: _affectsSessions(path));
  }

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    final result = await delegate.exec(
      command,
      options: await mergeExecOptions(options),
    );
    // The shell works on the delegate's memory FS directly (it was attached
    // before this wrapper existed), so any command may have mutated the
    // tree — schedule a snapshot regardless of the exit status.
    _schedulePersist();
    return result;
  }
}

/// Data collected and written by one full snapshot save pass.
final class _SnapshotSavePass {
  _SnapshotSavePass(this.store, this.dirs, this.treeFiles, this.revisions)
    : shas = List<String>.filled(treeFiles.length, ''),
      encodedFiles = List<String?>.filled(treeFiles.length, null),
      envelopeParts = [for (final dir in dirs) 'd:$dir'],
      currentEnvelopeEntries = {for (final dir in dirs) 'd:$dir': ''} {
    // One worker request for the whole exported tree, never one request per
    // tiny file. _exportTree owns these deep copies and no buffer is
    // transferred, so concurrent delegate mutations cannot detach/tear them.
    for (final (_, bytes) in treeFiles) {
      snapshotBytes += bytes.length;
    }
  }

  final FsSnapshotStore store;
  final List<String> dirs;
  final List<(String, Uint8List)> treeFiles;
  final Map<String, int> revisions;
  final envelopeFiles = <Map<String, String>>[];
  final sessionRecords = <String, String>{};
  final fileRecords = <String, String>{};
  final encodeWatch = Stopwatch()..start();
  var snapshotBytes = 0;
  final List<String> shas;
  final List<String> envelopeParts;
  final Map<String, String> currentEnvelopeEntries;
  var envelopeFingerprint = '';
  var envelopeUnchanged = false;
  var changedEnvelopePaths = const <String>[];
  final List<String?> encodedFiles;
  final pendingIndexes = <int>[];
  final pendingBytes = <Uint8List>[];
  final unchangedSessionKeys = <String>{};
  final unchangedFileKeys = <String>{};
  var liveSessionKeys = <String>{};
  var liveFileKeys = <String>{};
  var failed = false;
}

typedef _ExportedSnapshotTree = ({
  List<String> dirs,
  List<(String, Uint8List)> files,
  Map<String, int> revisions,
});
