import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// UI-facing state adapter for Files/Recent surfaces. Construction is opt-in
/// by a host product; stock FileBrowser leaves this null and stays local-only.
///
/// gh-2618 lazy-mode contract on top of the engine:
/// - [scheduleFlush] debounces a captured write into one flush (2 s default);
/// - [notifyFilesVisible] pulls on Files-open and every [pullInterval] while
///   Files is visible; [notifyFocus] pulls on window focus;
/// - [signOut] pauses ALL network (state `localOnly('signed out')`), keeps
///   captured writes queued, and [signIn] re-arms the fence + flush.
typedef DriveSyncCounters = ({int files, int local, int pending});

final class DriveSyncController extends ChangeNotifier {
  DriveSyncController({
    required this.engine,
    required this.scope,
    required CloudIdentity initialIdentity,
    bool autoLoad = true,
    this.flushDebounce = const Duration(seconds: 2),
    this.pullInterval = const Duration(seconds: 60),
    this.retryDelay = const Duration(seconds: 5),
    this.maxRetryDelay = const Duration(minutes: 1),
    this.retryJitter,
    this.quotaReader,
  }) : _identity = initialIdentity {
    if (autoLoad) unawaited(refresh());
  }

  final DriveEngineApi engine;
  final DriveMountScope scope;

  /// Product provider's live quota endpoint. Null preserves the stock,
  /// quota-less controller (and renders no used-space UI).
  final Future<DriveQuota> Function()? quotaReader;

  CloudIdentity? _identity;
  DriveWorkspaceSnapshot? _snapshot;
  DriveQuota? _quota;
  Object? lastError;

  /// Last successfully read Drive quota; null until one is available.
  DriveQuota? get quota => _quota;

  /// Changes only when the Files/session-visible snapshot content changes.
  /// The store's CAS revision increments even for a no-op pull, so it cannot
  /// drive UI reloads (an unchanged periodic pull used to reload the chat).
  var _contentVersion = 0;
  String? _contentFingerprint;

  int get contentVersion => _contentVersion;

  /// Drive paths whose actual file metadata/content changed in the latest
  /// pull. Sync timestamps and lease files of OTHER sessions stay visible
  /// to listing consumers but must not reload the active transcript.
  var _lastPulledPaths = <String>{};

  /// Force a full metadata replay (`changes` from cursor 0) on the first
  /// pull after wiring, on window focus when due, and at least every 5 min:
  /// the updated_at cursor can skip a row that was pending/mixed-clock when
  /// another poll advanced past it, leaving a device on stale content with
  /// `changes: []` forever. Metadata replay is cheap and unchanged rows are
  /// no-ops in the engine.
  DateTime? _lastReconcileAt;
  bool _reconcileRequested = true;

  void _requestReconcileIfDue() {
    final last = _lastReconcileAt;
    if (last == null ||
        DateTime.now().difference(last) > const Duration(minutes: 2)) {
      _reconcileRequested = true;
    }
  }

  Set<String> get lastPulledPaths => _lastPulledPaths;

  static Map<String, Object?> _fileContentJson(DriveFileState state) =>
      Map<String, Object?>.from(state.toJson())..remove('lastSyncedAt');

  static Set<String> _changedPaths(
    DriveWorkspaceSnapshot? before,
    DriveWorkspaceSnapshot? after,
  ) {
    final beforeFiles = before?.files ?? const <String, DriveFileState>{};
    final afterFiles = after?.files ?? const <String, DriveFileState>{};
    final keys = <String>{...beforeFiles.keys, ...afterFiles.keys};
    return <String>{
      for (final key in keys)
        if (beforeFiles[key] == null ||
            afterFiles[key] == null ||
            jsonEncode(_fileContentJson(beforeFiles[key]!)) !=
                jsonEncode(_fileContentJson(afterFiles[key]!)))
          key,
    };
  }

  static bool _isUiContentPath(String path) {
    final name = path.substring(path.lastIndexOf('/') + 1);
    // Ownership/presence sidecars still sync for the running agent, but
    // their heartbeat writes are not workspace edits. Rebuilding the chat
    // list for them recreated every glass shader every few seconds.
    return name != '.heartbeat' &&
        name != '.id' &&
        !name.endsWith('.lease.json');
  }

  static bool _hasRemoteStorage(DriveFileState state) =>
      state.remoteRevision != null ||
      state.remoteSha256 != null ||
      state.status == DriveSyncStatus.cloudOnly ||
      (state.status == DriveSyncStatus.synced && !state.dirty);

  /// Only remote storage identity participates in quota invalidation. Local
  /// revisions, pending operations, sync timestamps and hydration state do
  /// not consume Drive storage. In particular, `size` is also overwritten
  /// by a local enqueue, so a real remote size change is represented by its
  /// revision/content hash instead.
  static String _storageFingerprintOf(DriveWorkspaceSnapshot snapshot) {
    final files =
        snapshot.files.entries
            .where((entry) => _hasRemoteStorage(entry.value))
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    return jsonEncode(<String, Object?>{
      for (final entry in files)
        entry.key: <String, Object?>{
          'revision': entry.value.remoteRevision,
          'sha256': entry.value.remoteSha256,
          'directory': entry.value.isDirectory,
        },
    });
  }

  static String _fingerprintOf(DriveWorkspaceSnapshot snapshot) {
    final files =
        snapshot.files.entries
            .where((entry) => _isUiContentPath(entry.key))
            .toList()
          ..sort((a, b) => a.key.compareTo(b.key));
    final pending =
        snapshot.pending
            .where((op) => _isUiContentPath(op.path.absolute))
            .map(
              (op) => <String, Object?>{
                'path': op.path.absolute,
                'delete': op.delete,
              },
            )
            .toList()
          ..sort((a, b) => jsonEncode(a).compareTo(jsonEncode(b)));
    return jsonEncode(<String, Object?>{
      'files': <String, Object?>{
        for (final entry in files) entry.key: _fileContentJson(entry.value),
      },
      'pending': pending,
    });
  }

  void _setSnapshot(DriveWorkspaceSnapshot? next) {
    final fingerprint = next == null ? null : _fingerprintOf(next);
    if (fingerprint != _contentFingerprint) {
      _contentFingerprint = fingerprint;
      _contentVersion++;
    }
    _snapshot = next;
  }

  /// Debounce window for [scheduleFlush] (ticket: 2 s after every captured
  /// write). Injectable so tests run with millisecond windows.
  final Duration flushDebounce;

  /// Pull cadence while Files is visible (ticket: 60 s). Injectable for
  /// deterministic tests.
  final Duration pullInterval;

  /// Minimum delay before retrying a transient failed upload/delete.
  final Duration retryDelay;
  final Duration maxRetryDelay;

  /// Injectable [0,1) jitter source; production defaults to [math.Random].
  final double Function()? retryJitter;

  CloudIdentity? get identity => _identity;

  /// True between [signOut] and [signIn]: every network op is a silent no-op.
  bool get signedOut => _identity == null;

  Timer? _flushTimer;
  Timer? _retryTimer;
  Timer? _pullTimer;
  Future<void>? _drainInFlight;
  var _drainRequested = false;
  var _disposed = false;
  var _retryAttempt = 0;
  String? _retryOperationId;
  final math.Random _random = math.Random();

  /// Non-modal retry state for Drive/Files status surfaces.
  bool get retrying => _retryTimer != null;

  /// The FIRST settled attempt releases boot; later attempts announce only
  /// a real Files/session-visible change. A periodic pull that merely bumps
  /// the store CAS revision must not reload the open chat or Files folder.
  final StreamController<void> _contentPulled =
      StreamController<void>.broadcast();
  var _contentPullAnnounced = false;

  /// Initial answer plus subsequent content-changing pulls.
  Stream<void> get contentPulled => _contentPulled.stream;

  /// Account switch/sign-out advances the fence BEFORE another flush. The
  /// store namespace changes with tenant+subject; old writers cannot mutate
  /// the newly active account.
  void updateIdentity(CloudIdentity next) {
    final current = _identity;
    if (current == null) {
      // Signed out: any identity may sign in (fence cannot regress past
      // null).
      next.validate();
    } else if (next.tenantId != current.tenantId ||
        next.subject != current.subject ||
        next.authGeneration < current.authGeneration) {
      throw ArgumentError('identity switch must advance the auth fence');
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _identity = next;
    _setSnapshot(null);
    _quota = null;
    lastError = null;
    notifyListeners();
    unawaited(refresh());
  }

  /// gh-2618 AC8: signs out — state becomes `localOnly('signed out')`, all
  /// network ops stop (zero calls), captured writes stay queued.
  void signOut() {
    if (signedOut) return;
    _signedOutIdentity = _identity;
    _identity = null;
    _stopPullTimer();
    _flushTimer?.cancel();
    _flushTimer = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _quota = null;
    lastError = null;
    notifyListeners();
    unawaited(refresh());
  }

  /// Re-authenticates after [signOut] (or upgrades the fence). The queued
  /// writes flush right away so the reconnect is invisible to the user.
  void signIn(CloudIdentity next) {
    updateIdentity(next);
    _signedOutIdentity = null;
    // Scheduled (not user-inspected): an unknown store error is recorded
    // and surfaced through [lastError], never rethrown into an unobserved
    // future (gh-2618 review: fire-and-forget arms swallow-and-record).
    unawaited(
      _guarded(() async {
        // Re-fence the writes captured while signed out, then push them.
        await engine.refencePending(scope, next);
        return engine.flush(scope, next);
      }, rethrowUnknown: false),
    );
  }

  /// Pull trigger: Files tab opened / app start.
  /// Synchronous stop of the Files-visible pull cadence — dispose paths
  /// call this so no periodic timer outlives the surface (a widget-test
  /// pending-timer leak otherwise).
  void stopPullCadence() {
    _stopPullTimer();
  }

  Future<void> notifyFilesVisible(bool visible) async {
    if (!visible) {
      _stopPullTimer();
      return;
    }
    // Arm the cadence FIRST (gh-2618 digest): a slow or transiently
    // failing initial pull must not kill the periodic rhythm — every
    // scheduled pull is quiet (errors land in [lastError], listeners
    // refresh), so a thrown StateError can never become an unhandled
    // zone error from a Timer callback.
    _stopPullTimer();
    _pullTimer = Timer.periodic(pullInterval, (_) {
      unawaited(_pullQuiet());
    });
    await _pullQuiet();
  }

  Future<void> _pullQuiet() =>
      _drainSingleFlight(rethrowUnknown: false, respectRetryAt: true);

  /// Pull trigger: window focus.
  Future<void> notifyFocus() {
    _requestReconcileIfDue();
    return pull();
  }

  /// Flush trigger: after every captured write, debounced by [flushDebounce]
  /// so a burst of writes coalesces into one flush.
  void scheduleFlush() {
    if (signedOut) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _flushTimer?.cancel();
    _flushTimer = Timer(flushDebounce, () {
      _flushTimer = null;
      // Timer arm: swallow-and-record — the store failing here (web
      // IndexedDB quota) must not reject an unobserved future.
      unawaited(
        _drainSingleFlight(rethrowUnknown: false, respectRetryAt: true),
      );
    });
  }

  /// The engine persists retryAt, but without this arm a transient upload
  /// failure leaves the outbox parked until another write/manual sync.
  void _scheduleFlushRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    final snapshot = _snapshot;
    if (_disposed || _drainInFlight != null || signedOut || snapshot == null)
      return;
    // Typed transient/rate-limit errors retry; programming/store failures stay
    // visible for diagnosis instead of spinning the same crashing operation.
    if (!_retryErrorRetryable) return;
    if (snapshot.pending.isEmpty) {
      _retryAttempt = 0;
      _retryOperationId = null;
      return;
    }
    final operation = snapshot.pending.first;
    final state = snapshot.files[operation.path.absolute];
    if (!_canRetryOperation(state)) return;
    _bumpRetryAttempt(operation.operationId);
    final delay = _flushRetryDelay(state!);
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(
        _drainSingleFlight(rethrowUnknown: false, respectRetryAt: true),
      );
    });
    notifyListeners();
  }

  bool get _retryErrorRetryable =>
      lastError == null || lastError is DriveProviderException;

  bool _canRetryOperation(DriveFileState? state) =>
      state?.status == DriveSyncStatus.syncing ||
      (engine.autoResolve && state?.status == DriveSyncStatus.conflict);

  void _bumpRetryAttempt(String operationId) {
    if (_retryOperationId != operationId) {
      _retryOperationId = operationId;
      _retryAttempt = 0;
    }
    _retryAttempt++;
  }

  Duration _flushRetryDelay(DriveFileState state) {
    var factor = 1;
    for (var i = 1; i < _retryAttempt && factor < 64; i++) {
      factor *= 2;
    }
    final baseMs = math.min(
      maxRetryDelay.inMilliseconds,
      retryDelay.inMilliseconds * factor,
    );
    final jitter = (retryJitter ?? _random.nextDouble)();
    final jitterMs = math.max(1, (baseMs * (0.8 + jitter * 0.4)).round());
    var delay = Duration(
      milliseconds: math.min(maxRetryDelay.inMilliseconds, jitterMs),
    );
    final retryAt = state.retryAt;
    final earliest = DateTime.now().add(delay);
    if (retryAt != null && retryAt.isAfter(earliest)) {
      delay = retryAt.difference(DateTime.now());
    }
    return delay;
  }

  void _stopPullTimer() {
    _pullTimer?.cancel();
    _pullTimer = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _flushTimer?.cancel();
    _retryTimer?.cancel();
    _stopPullTimer();
    unawaited(_contentPulled.close());
    super.dispose();
  }

  /// Whether the mount has an answer at all (a snapshot exists): false only
  /// while the first pull is in flight. Boot waits for this instead of a
  /// timeout.
  bool get hasAnswer => _snapshot != null;

  /// Diagnostic counters for the sync log: how many files the mount knows,
  /// how many are hydrated locally and how many writes sit in the queue.
  /// Without them a «nothing appeared» report cannot be told apart from a
  /// pull that saw nothing.
  DriveSyncCounters get counters {
    final snapshot = _snapshot;
    if (snapshot == null) return (files: 0, local: 0, pending: 0);
    return (
      files: snapshot.files.length,
      local: snapshot.files.values.where((s) => s.contentLocal).length,
      pending: snapshot.pending.length,
    );
  }

  DriveSyncState get overallState {
    if (signedOut) {
      return const DriveSyncState.localOnly('signed out');
    }
    final snapshot = _snapshot;
    if (snapshot == null) return const DriveSyncState.localOnly('loading');
    final dominant = _dominantStatus(snapshot);
    if (dominant != null) {
      return DriveSyncState(
        status: dominant,
        dirty: snapshot.pending.isNotEmpty,
        operationId: snapshot.pending.isEmpty
            ? null
            : snapshot.pending.first.operationId,
        providerDetails: _detailsFor(dominant),
        autoResolution: _autoResolutionFor(dominant),
      );
    }
    if (snapshot.files.isEmpty) {
      return const DriveSyncState.localOnly('no drive files');
    }
    return DriveSyncState(
      status: DriveSyncStatus.synced,
      dirty: false,
      lastSyncedAt: _latestSyncedAt(snapshot),
      autoResolution: _latestAutoResolution(snapshot),
    );
  }

  /// Severity-ordered first-match scan over the per-file statuses — the
  /// same ranking the Files band's `_driveStatusLabel` table documents.
  static const _overallPriority = [
    DriveSyncStatus.conflict,
    DriveSyncStatus.providerReauthRequired,
    DriveSyncStatus.planInactive,
    DriveSyncStatus.quotaExceeded,
    DriveSyncStatus.permanentError,
    DriveSyncStatus.syncing,
  ];

  static DriveSyncStatus? _dominantStatus(DriveWorkspaceSnapshot snapshot) {
    for (final status in _overallPriority) {
      if (snapshot.files.values.any((file) => file.status == status)) {
        return status;
      }
    }
    return null;
  }

  static DateTime? _latestSyncedAt(DriveWorkspaceSnapshot snapshot) => snapshot
      .files
      .values
      .map((file) => file.lastSyncedAt)
      .whereType<DateTime>()
      .fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a);

  static String? _latestAutoResolution(DriveWorkspaceSnapshot snapshot) {
    for (final file in snapshot.files.values) {
      if (file.autoResolution != null) return file.autoResolution;
    }
    return null;
  }

  DriveSyncState stateFor(DrivePath path) {
    final file = _snapshot?.files[path.absolute];
    if (file == null) return const DriveSyncState.localOnly();
    return DriveSyncState(
      status: file.status,
      dirty: file.dirty,
      localRevision: '${file.localRevision}',
      remoteRevision: file.remoteRevision,
      providerDetails: file.providerDetails,
      autoResolution: file.autoResolution,
      retryAt: file.retryAt,
      lastSyncedAt: file.lastSyncedAt,
    );
  }

  /// Aggregate state for a DIRECTORY row. A folder is not a sync unit: the
  /// snapshot tracks files, so asking [stateFor] about the folder itself
  /// always answered «local-only» — every folder in the browser wore a
  /// cloud-off badge while the header said «Синхронизировано» (owner
  /// report). This reports the dominant status of the tracked descendants
  /// instead, and «local-only» only when nothing under the prefix is
  /// tracked at all.
  DriveSyncState stateForDirectory(DrivePath path) {
    final base = path.absolute.endsWith('/')
        ? path.absolute.substring(0, path.absolute.length - 1)
        : path.absolute;
    final prefix = '$base/';
    return aggregateDriveDirectoryState(<DriveFileState>[
      for (final entry
          in _snapshot?.files.entries ??
              const <MapEntry<String, DriveFileState>>[])
        if (entry.key.startsWith(prefix)) entry.value,
    ]);
  }

  /// Aggregates directory descendants independently of the mounted
  /// controller so every severity and the empty case have direct unit
  /// coverage. Synced is a real terminal state here (unlike the overall
  /// band's error-priority scan): without it a fully synced folder looked
  /// local-only.
  @visibleForTesting
  static DriveSyncState aggregateDriveDirectoryState(
    Iterable<DriveFileState> rows,
  ) {
    if (rows.isEmpty) return const DriveSyncState.localOnly();
    for (final status in [..._overallPriority, DriveSyncStatus.synced]) {
      final hit = rows.where((row) => row.status == status);
      if (hit.isEmpty) continue;
      final first = hit.first;
      return DriveSyncState(
        status: status,
        dirty: hit.any((row) => row.dirty),
        localRevision: '${first.localRevision}',
        remoteRevision: first.remoteRevision,
        providerDetails: first.providerDetails,
        autoResolution: first.autoResolution,
        retryAt: first.retryAt,
        lastSyncedAt: hit
            .map((row) => row.lastSyncedAt)
            .whereType<DateTime>()
            .fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a),
      );
    }
    return const DriveSyncState.localOnly();
  }

  DrivePath? get firstConflict {
    for (final entry
        in _snapshot?.files.entries ??
            const <MapEntry<String, DriveFileState>>[]) {
      if (entry.value.status == DriveSyncStatus.conflict) {
        return DrivePath.parse(entry.key);
      }
    }
    return null;
  }

  int get pendingCount => _snapshot?.pending.length ?? 0;

  Future<void> refresh() async {
    final storageBefore = _snapshot == null
        ? null
        : _storageFingerprintOf(_snapshot!);
    final uiBefore = _snapshot == null ? null : _fingerprintOf(_snapshot!);
    final hadError = lastError != null;
    final revBefore = _snapshot?.storageRevision;
    try {
      _setSnapshot(await engine.store.load(scope.mountKey));
      // The store may have changed outside this engine (another tab);
      // metadata caches keyed on engine saves must reload. An unchanged
      // revision means the cached metadata is still current — dropping it
      // forced the next fileInfo/listDir to reload and decode the snapshot.
      if (_snapshot?.storageRevision != revBefore) {
        engine.notifySnapshotChanged(scope.mountKey);
      }
      lastError = null;
      await _refreshQuotaIfStorageChanged(
        storageBefore,
        allowInitialLoad: true,
      );
    } catch (error) {
      lastError = error;
    }
    final uiAfter = _snapshot == null ? null : _fingerprintOf(_snapshot!);
    if (hadError || uiBefore != uiAfter) notifyListeners();
  }

  /// Reads quota only for the first successful sync snapshot or an actual
  /// remote-storage transition. Local captures and error-path reloads compare
  /// equal and keep the last good reading without another endpoint call.
  Future<void> _refreshQuotaIfStorageChanged(
    String? before, {
    bool allowInitialLoad = false,
  }) async {
    final snapshot = _snapshot;
    if (snapshot == null || (before == null && !allowInitialLoad)) return;
    if (before == _storageFingerprintOf(snapshot) &&
        !(allowInitialLoad && before == null)) {
      return;
    }
    await _refreshQuota();
  }

  /// Quota is supplementary to sync correctness: a quota-less/offline
  /// provider must not fail a pull, flush or local mutation. Keep the last
  /// good reading on a transient failure and never call the endpoint while
  /// signed out (the zero-network contract).
  Future<void> _refreshQuota() async {
    final reader = quotaReader;
    if (reader == null || signedOut) return;
    try {
      _quota = await reader();
    } on Object {
      // Sync status and its typed provider error remain authoritative.
    }
  }

  /// Local capture (no network) — works while signed out too: the write is
  /// queued under the last known fence and re-fenced on sign-in (AC8).
  Future<void> enqueueUpload(DrivePath path, Uint8List bytes) =>
      _run(() => engine.enqueueUpload(scope, _lastIdentity!, path, bytes));

  Future<void> enqueueDelete(DrivePath path) =>
      _run(() => engine.enqueueDelete(scope, _lastIdentity!, path));

  /// The fence of the last signed-in identity — captures keep working while
  /// signed out; [signIn] re-fences the queue onto the new generation.
  CloudIdentity? get _lastIdentity => _identity ?? _signedOutIdentity;
  CloudIdentity? _signedOutIdentity;

  Future<void> flush() =>
      _guarded(() => engine.flush(scope, _identity!), label: 'flush');

  Future<void> pull() => _pull();

  /// Every pull arm funnels here (the user/focus arm, the Files-visible
  /// cadence, [synchronize]). The first answer releases boot; subsequent
  /// no-op pulls stay quiet so hosts do not re-open the active transcript
  /// and Files does not jump out of the folder being browsed.
  Future<void> _pull({bool rethrowUnknown = true}) async {
    if (signedOut) return;
    final snapshotBefore = _snapshot;
    final versionBefore = _contentVersion;
    var pulled = false;
    try {
      final forceReconcile =
          _reconcileRequested ||
          _lastReconcileAt == null ||
          DateTime.now().difference(_lastReconcileAt!) >
              const Duration(minutes: 5);
      await _guarded(
        () => engine.pull(scope, _identity!, forceReconcile: forceReconcile),
        rethrowUnknown: rethrowUnknown,
        label: 'pull',
      );
      pulled = lastError == null;
      if (pulled) {
        _reconcileRequested = false;
        _lastReconcileAt = DateTime.now();
      }
    } finally {
      final changed = pulled && versionBefore != _contentVersion;
      _lastPulledPaths = changed
          ? _changedPaths(snapshotBefore, _snapshot)
          : const <String>{};
      if ((!_contentPullAnnounced || changed) && !_contentPulled.isClosed) {
        _contentPulled.add(null);
      }
      debugPrint(
        '[fah][drive] controller.pull: changed=$changed '
        'paths=${_lastPulledPaths.length} '
        'announce=${!_contentPullAnnounced || changed}',
      );
      _contentPullAnnounced = true;
    }
  }

  /// Network op wrapper honouring the signed-out contract (AC8): signed out
  /// every network op is a silent no-op — zero transport calls, the queue
  /// stays exactly as it was.
  ///
  /// [rethrowUnknown] — user-initiated arms ([flush], [pull],
  /// [synchronize], resolves) keep the rethrow so the caller can inspect
  /// the failure; scheduled arms (timers, sign-in) pass `false` and the
  /// unknown error is recorded ([lastError]) + notified instead, never an
  /// unhandled async exception in the zone (gh-2618 review).
  Future<void> _guarded(
    Future<DriveWorkspaceSnapshot> Function() action, {
    bool rethrowUnknown = true,
    String label = 'action',
  }) async {
    if (signedOut) return;
    final before = _snapshot;
    final state = _GuardedActionState()
      ..hadError = lastError != null
      ..uiBefore = before == null ? null : _fingerprintOf(before);
    final sw = Stopwatch()..start();
    try {
      final next = await action();
      await _applyGuardedSnapshot(before, next, state, sw, label);
    } on DriveStoreConcurrencyException {
      await refresh();
      state.uiChanged = false; // refresh() notifies only when UI state changed
    } on DriveProviderException catch (error) {
      await _recordGuardedError(error, state);
    } on Object catch (error) {
      await _recordGuardedError(error, state);
      if (rethrowUnknown) rethrow;
    } finally {
      _finishGuardedAction(state, label);
    }
  }

  Future<void> _applyGuardedSnapshot(
    DriveWorkspaceSnapshot? before,
    DriveWorkspaceSnapshot next,
    _GuardedActionState state,
    Stopwatch sw,
    String label,
  ) async {
    final revBefore = before?.storageRevision;
    final hadError = state.hadError;
    final uiBefore = state.uiBefore;
    final actionMs = sw.elapsedMilliseconds;
    final unchanged = before != null && next.storageRevision == revBefore;
    lastError = null;
    if (!unchanged) {
      final storageBefore = before == null
          ? null
          : _storageFingerprintOf(before);
      final fp = Stopwatch()..start();
      _setSnapshot(next);
      // Storage revision can advance for bookkeeping the UI does not
      // show. Notifying then rebuilds the chat/transcript for nothing.
      state.uiChanged = hadError || uiBefore != _fingerprintOf(next);
      final fingerprintMs = fp.elapsedMilliseconds;
      await _refreshQuotaIfStorageChanged(
        storageBefore,
        allowInitialLoad: true,
      );
      debugPrint(
        '[fah][drive] controller.$label: action=${actionMs}ms '
        'fingerprint=${fingerprintMs}ms rev=${revBefore ?? -1}->'
        '${next.storageRevision} changed=true',
      );
    } else {
      state.changed = hadError;
      state.uiChanged = hadError;
      debugPrint(
        '[fah][drive] controller.$label: action=${actionMs}ms '
        'rev=$revBefore unchanged — no snapshot/UI update',
      );
    }
  }

  Future<void> _recordGuardedError(
    Object error,
    _GuardedActionState state,
  ) async {
    final previous = lastError?.toString();
    await refresh();
    lastError = error;
    state.uiChanged = previous != error.toString();
  }

  void _finishGuardedAction(_GuardedActionState state, String label) {
    if (_disposed) return;
    if (state.changed && state.uiChanged) {
      notifyListeners();
      debugPrint('[fah][drive] controller.$label: notifyListeners()');
    }
    _scheduleFlushRetry();
  }

  Future<void> synchronize() => _drainSingleFlight();

  /// Background periodic sync: honors per-file retryAt backoff so quota or
  /// transient 409 failures do not hammer the backend or freeze the UI.
  Future<void> synchronizeBackground() =>
      _drainSingleFlight(rethrowUnknown: false, respectRetryAt: true);

  /// One scheduled pending path: FIFO flush (including central auto-resolution)
  /// followed by pull. Calls coalesce instead of building an unbounded chain
  /// behind the engine's serialization tail.
  Future<void> _drainSingleFlight({
    bool rethrowUnknown = true,
    bool respectRetryAt = false,
  }) {
    if (signedOut) return Future<void>.value();
    final running = _drainInFlight;
    if (running != null) {
      _drainRequested = true;
      return running;
    }
    _drainRequested = true;
    final future = () async {
      do {
        _drainRequested = false;
        await _guarded(
          () => engine.flush(scope, _identity!, respectRetryAt: respectRetryAt),
          rethrowUnknown: rethrowUnknown,
          label: 'synchronize.flush',
        );
        if (lastError == null && !signedOut) {
          await _pull(rethrowUnknown: rethrowUnknown);
        }
      } while (_drainRequested && !signedOut);
    }();
    _drainInFlight = future;
    return future.whenComplete(() {
      if (identical(_drainInFlight, future)) _drainInFlight = null;
      _scheduleFlushRetry();
    });
  }

  Future<void> resolveKeepLocal(DrivePath path) =>
      _run(() => engine.resolveConflictKeepLocal(scope, _identity!, path));

  Future<void> resolveAcceptRemote(DrivePath path) =>
      _run(() => engine.resolveConflictAcceptRemote(scope, _identity!, path));

  Future<void> _run(Future<DriveWorkspaceSnapshot> Function() action) async {
    final storageBefore = _snapshot == null
        ? null
        : _storageFingerprintOf(_snapshot!);
    try {
      _setSnapshot(await action());
      lastError = null;
      await _refreshQuotaIfStorageChanged(storageBefore);
    } catch (error) {
      await refresh();
      lastError = error;
      rethrow;
    } finally {
      notifyListeners();
    }
  }

  String? _detailsFor(DriveSyncStatus status) {
    for (final file in _snapshot?.files.values ?? const <DriveFileState>[]) {
      if (file.status == status) return file.providerDetails;
    }
    return null;
  }

  String? _autoResolutionFor(DriveSyncStatus status) {
    for (final file in _snapshot?.files.values ?? const <DriveFileState>[]) {
      if (file.status == status) return file.autoResolution;
    }
    return null;
  }
}

final class _GuardedActionState {
  var hadError = false;
  Object? uiBefore;
  var changed = true;
  var uiChanged = true;
}
