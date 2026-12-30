/// Flutter-facing multi-session manager: owns several [AgentService]
/// instances and switches between them without aborting in-flight work.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_lease_boot_id.dart';
import 'package:fa/services/cloud/drive_lease_registry.dart';
import 'package:fa/services/cloud/drive_session_lease_store.dart';
import 'package:fa/services/cli_session_presence.dart';
import 'package:fa/services/session_parse_factory.dart';
import 'package:fa/services/session_listing.dart';
import 'package:fa/services/session_lease_host_stub.dart'
    if (dart.library.io) 'package:fa/services/session_lease_host_io.dart';
import 'package:fa/services/sessions_root.dart';
import 'package:fa/services/subagent_parent_resolver.dart';

/// One managed chat session: the [AgentService] and the session id.
typedef _RemoteFallbackPick = ({int selection, FlutterManagedSession? loaded, SessionMetadata? persisted});

final class FlutterManagedSession {
  /// Creates a managed session. [createdAt] defaults to now (fresh session);
  /// disk-opened sessions pass their file-header creation time.
  FlutterManagedSession({
    required this.id,
    required this.service,
    DateTime? createdAt,
    DateTime? lastUpdatedAt,
  }) : createdAt = createdAt ?? DateTime.now(),
       lastUpdatedAt = lastUpdatedAt ?? createdAt ?? DateTime.now();

  /// Session id (uuidv7).
  final String id;

  /// The agent service driving this session.
  final AgentService service;

  /// When the session was created (drives the date-derived display title).
  final DateTime createdAt;

  /// When the session was last modified on disk. For live sessions this is
  /// captured from [SessionMetadata] on open, or [createdAt] for fresh ones.
  final DateTime lastUpdatedAt;
}

/// Manages several concurrent [AgentService] sessions for the Flutter chat
/// UI. Shared resources (env, repo) are injected once; per-session resources
/// (the [AgentService]) are created lazily.
///
/// The load budget ([maxSessionLoadBytes], issue #381) is the instant-open
/// ceiling: sessions over it open through the windowed loader (tail window
/// + paged history), including last-active restore at boot — the typed
/// [SessionTooLargeException] survives only as the guard on the one path
/// that would still whole-file read them: a failed windowed open degrading
/// to a FULL open (the 2026-09-10 macOS freeze mode).
final class SessionTooLargeException implements Exception {
  /// Creates the exception.
  SessionTooLargeException(this.metadata, this.limitBytes);

  /// The refused session.
  final SessionMetadata metadata;

  /// The configured load budget in bytes.
  final int limitBytes;

  @override
  String toString() =>
      'Session ${metadata.id} is too large to load '
      '(${metadata.sizeBytes} bytes > $limitBytes limit)';
}

/// A session delete failed (issue #863): the id resolved to nothing (a
/// stale drawer row, deleted elsewhere, or an env/repo mismatch) or the
/// delete did not stick. The UI surfaces this instead of keeping the row
/// silently — a delete is never a silent no-op.
final class SessionDeleteException implements Exception {
  /// Creates the exception.
  SessionDeleteException(
    this.sessionId, {
    this.reason =
        'is not in the '
        'session store (stale row — nothing was deleted)',
  });
  /// The id that could not be deleted.
  final String sessionId;

  /// What went wrong, in user-visible words.
  final String reason;

  @override
  String toString() {
    // Ids are not guaranteed to be ≥ 8 chars; never throw while
    // formatting a failure the sidebar is about to render.
    final short = sessionId.length < 8 ? sessionId : sessionId.substring(0, 8);
    return 'Session $short… $reason';
  }
}

/// A session archive/restore failed (gh-2864): the id resolved to
/// nothing (a stale row, archived elsewhere, or an env/repo mismatch)
/// or the record append did not stick. The UI surfaces this instead of
/// keeping the row silently — like a delete, never a silent no-op.
final class SessionArchiveException implements Exception {
  /// Creates the exception.
  SessionArchiveException(
    this.sessionId, {
    this.reason = 'is not in the session store (stale row — nothing was '
        'archived)',
  });

  /// The id that could not be archived/restored.
  final String sessionId;

  /// What went wrong, in user-visible words.
  final String reason;

  @override
  String toString() {
    final short = sessionId.length < 8 ? sessionId : sessionId.substring(0, 8);
    return 'Session $short… $reason';
  }
}

/// Another host holds the live ownership lease (#428). The manager catches
/// this internally and opens the SAME ordinary chat in input-forwarding
/// mode; no takeover and no separate viewer model exist.
final class SessionDrivenElsewhereException implements Exception {
  /// Creates the exception.
  SessionDrivenElsewhereException(this.lease);
  /// The owner's live lease (banner material).
  final SessionLease lease;

  /// Who drives, human-labeled: `fa CLI (pid 85634)`.
  String get ownerLabel => leaseOwnerLabel(lease.host);

  @override
  String toString() =>
      'Session ${lease.sessionId} is driven by $ownerLabel '
      '(pid ${lease.pid})';
}

/// Opening this session for DRIVE was REFUSED (#2138): on an enforceable
/// backend the lease store could not PROVE the session is free (publish
/// or verify failure) — no owner is known, so there is nobody to attach
/// to; the app refuses loudly instead of becoming a possible second
/// writer. A failed open is recoverable; a two-writer session is not.
final class LeaseRefusedException implements Exception {
  /// Creates the exception.
  LeaseRefusedException(this.reason);
  /// Which enforcement leg failed.
  final LeaseRefuseReason reason;

  @override
  String toString() =>
      'Session lease could not be verified (${reason.name}) — refusing to '
      'drive';
}

/// The production lease-store policy for an app bootstrap (#2138
/// HOLE-1): desktop/native builds ALWAYS wire the store — a manager
/// without one drives with zero lease interaction, which is exactly how
/// the app became a second writer on a live-leased session. Web has no
/// atomic publish (E5) and stays unenforced by design. Every production
/// construction site must pass `leaseStore: defaultLeaseStore(env)`.
SessionLeaseStore? defaultLeaseStore(ExecutionEnv env) =>
    kIsWeb ? DriveLeaseRegistry.store : FileSessionLeaseStore(env: env);

/// Heartbeat cadence sized to the backing store's staleness budget.
/// File leases expire after 15s; drive leases use a 15s cadence with a 45s
/// stale window so a frozen/throttled hidden tab stops renewing reliably.
Duration sessionLeaseHeartbeatInterval(SessionLeaseStore store) =>
    store is DriveSessionLeaseStore
    ? const Duration(seconds: 15)
    : const Duration(seconds: 5);
enum _LeaseDriveOutcome { acquired, unenforced, invalidated }

final class FlutterSessionManager extends ChangeNotifier {
  /// Creates a session manager.
  FlutterSessionManager({
    required this.env,
    required this.sessionsRoot,
    JsonlSessionRepo? repo,
    this.maxSessionLoadBytes = defaultMaxSessionLoadBytes,
    this.leaseStore,
    this.includeSharedSessionRoots = true,
    List<String> Function(ExecutionEnv env, String defaultRoot)?
    sessionRootsResolver,
    SubagentParentResolver? parentResolver,
    Stream<void>? externalContentChanged,
    Future<void>? driveSettled,
  }) : _sessionRootsResolver = sessionRootsResolver ?? allSessionRootsForEnv,
       _repo =
           repo ??
           // Issue #199: record parsing rides background isolates on IO
           // platforms (null = inline chunked parsing on web).
           JsonlSessionRepo(
             fs: env,
             sessionsRoot: sessionsRoot,
             parseExecutor: createSessionParseExecutor(),
             // Issue #522: the deletion gate reads the shared live-session
             // heartbeats — sidebar deletes refuse sessions a CLI owns.
             presenceStore: FileSessionPresenceStore(
               env: env,
               root: sessionsRoot,
             ),
             // Surface the store's own diagnostics (session_io_retry
             // lines, session_list_skip skips) in the app log — a
             // shrinking listing must leave a trace.
             ioRetry: SessionIoRetryConfig(
               logger: (message) => debugPrint('[fah][sessions] $message'),
             ),
           ),
       _parentResolver = parentResolver ?? SubagentParentResolver() {
    // gh-2699: a producer outside the session store (the Drive wiring's
    // first pull) can materialize session files AFTER boot already listed
    // the raw namespace — each signal drops the cached listing and wakes
    // listeners so the chat list catches up without an app restart.
    _driveSettled = driveSettled;
    if (externalContentChanged != null) {
      _externalContentSub = externalContentChanged.listen((_) {
        // The owner needs to see this line: without it a «nothing appeared
        // on the other device» report cannot be told apart from «the pull
        // never ran» or «it ran but the open chat keeps its own copy».
        final now = DateTime.now();
        if (_lastRemoteLog == null ||
            now.difference(_lastRemoteLog!) > const Duration(minutes: 2)) {
          _lastRemoteLog = now;
          debugPrint(
            '[fah][drive] remote content changed — listing invalidated '
            '(${_sessions.length} loaded); further repeats are logged every '
            'two minutes',
          );
        }
        if (!_firstRemoteContent.isCompleted) _firstRemoteContent.complete();
        invalidateListing();
        notifySessionListeners();
        unawaited(_scheduleRemoteDeletionReconcile());
      });
    }
  }

  /// gh-2699: the external "new session files may exist" signal.
  StreamSubscription<void>? _externalContentSub;

  /// Completes on the FIRST remote-content signal of this process: the boot
  /// session pick waits for it instead of guessing a delay (a fresh device
  /// listed 0 sessions for seconds and minted a new chat).
  final Completer<void> _firstRemoteContent = Completer<void>();
  /// The drive's first ANSWER (an event, not a clock): boot waits for it
  /// before deciding that there is no session to resume.
  Future<void>? _driveSettled;

  /// Throttle for the «remote content changed» line: the pull runs every
  /// 12s and an unthrottled line buries everything else in the console.
  DateTime? _lastRemoteLog;

  /// The default per-session load budget (64 MiB): beyond it the session
  /// file would balloon to many times its size as Dart objects and wedge a
  /// host in a GC storm. Over-budget sessions still OPEN — windowed, only
  /// the tail chunk materializes (issue #381), including at boot — and a
  /// failed windowed open is refused instead of falling back to the
  /// whole-file load.
  static const int defaultMaxSessionLoadBytes = 64 * 1024 * 1024;

  /// Test seam holding a disk open so widget tests can verify immediate
  /// pending-state UX without depending on file size or machine speed.
  @visibleForTesting
  static Future<void> Function(String sessionId)? debugOpenSessionGate;
  /// The execution environment shared by all sessions.
  final ExecutionEnv env;

  /// Root directory for JSONL sessions.
  final String sessionsRoot;

  /// The instant-open budget: sessions whose file exceeds this many bytes
  /// use the windowed loader, and their [openSession] refuses the full-open
  /// fallback of a failed windowed open with [SessionTooLargeException].
  final int maxSessionLoadBytes;

  /// The ownership-lease store (from the shared env); null disables
  /// enforcement (tests, web) — the app then behaves exactly as before.
  final SessionLeaseStore? leaseStore;
  /// Whether the persisted-session listing merges the shared macOS App
  /// Group root with [sessionsRoot]. Tests pass false to stay hermetic —
  /// a dev box that really has the App Group container otherwise leaks
  /// its production sessions into the listing (AgentService has the same
  /// flag for the same reason).
  final bool includeSharedSessionRoots;

  /// Resolves the read roots merged into session listing and boot resume.
  /// Production uses [allSessionRootsForEnv]; tests can inject a hermetic
  /// mobile-style app-root + legacy-root layout on every platform.
  final List<String> Function(ExecutionEnv env, String defaultRoot)
  _sessionRootsResolver;

  /// Sidecar paths by session id. Multiple runs may stream concurrently, so
  /// ownership and retries must never overwrite another session's lease.
  final Map<String, String> _heldLeasePaths = {};

  /// The last known path/header for every loaded session. Releasing a lease
  /// must not forget this: a later activation has to resolve ownership again
  /// without re-listing (and pre-cached sessions have no other manager-side
  /// metadata slot).
  final Map<String, SessionMetadata> _leaseMetadata = {};
  /// Invalidates acquisitions which are still away on the network when a
  /// session is released, closed, or the manager is disposed.
  final Map<String, int> _leaseGenerations = {};
  final Set<String> _retiredSessions = {};

  /// All acquisition callers share one network request per id. In particular,
  /// activation and a background retry must never publish/release competing
  /// claims with the same boot id.
  final Map<String, Future<LeaseAcquire?>> _leaseAcquisitions = {};
  final Map<String, Future<void>> _leaseReleases = {};
  final Map<String, Future<void>> _leaseDrains = {};
  final Map<String, int> _leaseHandoffCounts = {};

  final Map<String, Timer> _leaseRetryTimers = {};
  final Map<String, int> _leaseRetryAttempts = {};
  final Set<String> _leaseRetryInFlight = {};
  bool _leaseRetryDisposed = false;

  /// One listener per managed service releases an inactive lease only at the
  /// real agent-idle boundary, after its final persistence drain.
  final Map<String, VoidCallback> _streamingBoundaryListeners = {};
  final Map<String, bool> _sawStreaming = {};
  static const Duration _leaseRetryInitialDelay = Duration(seconds: 1);
  static const Duration _leaseRetryMaxDelay = Duration(seconds: 30);
  static const int _leaseRetryMaxAttempts = 30;

  /// One heartbeat loop refreshes every currently held session lease.
  Timer? _leaseTimer;

  /// Per-manager lease identity (E3): pid recycling cannot impersonate a
  /// dead owner because this differs per app launch.
  late final String _leaseBootId = driveLeaseBootId();

  /// True when [metadata]'s file is over the load budget (unknown size is
  /// allowed — only paths that know the size can guard).
  bool _tooLarge(SessionMetadata metadata) =>
      (metadata.sizeBytes ?? 0) > maxSessionLoadBytes;
  /// Legacy boot-notice payload retained for shell compatibility. Boot now
  /// opens an oversized last-active session windowed and leaves this null.
  SessionMetadata? bootSkippedOversize;

  final JsonlSessionRepo _repo;

  /// Re-links legacy child sessions (header `parent: ""`) to their parents
  /// via the parent transcripts' subagent_registry records (issue #426).
  /// Injectable so tests can pin the tail budget.
  final SubagentParentResolver _parentResolver;

  final Map<String, FlutterManagedSession> _sessions = {};
  /// Serialized remote-deletion reconciliation. Signals can land while a
  /// previous fresh listing is still away; the chain keeps ONE pass at a
  /// time and coalesces queued repeats to the newest signal.
  Future<void> _remoteReconcileChain = Future<void>.value();
  int _remoteReconcileGeneration = 0;
  bool _remoteFallbackSelecting = false;

  /// Same-id disk opens share one service factory + load. Selection intent
  /// still belongs to each caller: the LAST tap activates the shared result,
  /// while an older completion can never leave a freshly loaded session
  /// sitting in the background behind an empty/wrong transcript.
  final Map<String, Future<FlutterManagedSession>> _openingSessions = {};
  String? _activeId;

  /// Selection intent, not load completion, owns the active session. Rapid
  /// A→B→A clicks otherwise let the slowest loader activate a session the
  /// user has already left.
  int _selectionGeneration = 0;

  /// The service worker's live session id on hosted surfaces (the browser
  /// extension) — THE single source of truth for "which session am I in"
  /// for every session UI (wide sidebar, narrow drawer). The manager slot
  /// and per-surface pending hacks all settle against this. Null on local
  /// surfaces (desktop/mobile), where [activeId] stays authoritative.
  final ValueNotifier<String?> hostedLiveId = ValueNotifier<String?>(null);
  /// File (under [ExecutionEnv.cwd]) remembering the last ACTIVE session id
  /// across restarts — boot resumes the chat the user actually worked in,
  /// not just the newest file (which may be a fresh empty one).
  static const String lastActiveFile = 'last_active_session.json';

  String? _restoredLastActiveId;

  /// Path to the global last-active marker, kept inside the shared sessions
  /// root so it survives app-container restarts.
  String get _lastActivePath => '$sessionsRoot/$lastActiveFile';

  /// Persists [id] as the last active session (fire-and-forget, best effort).
  void _rememberActive(String? id) {
    if (id == null || id == _restoredLastActiveId) return;
    _restoredLastActiveId = id;
    unawaited(
      env
          .writeFile(_lastActivePath, '{"version":1,"id":${jsonEncode(id)}}')
          .then((_) {})
          .catchError((Object _) {}),
    );
  }
  /// Reads the persisted last-active session id (null when none/unreadable).
  /// The app-owned marker wins; a pre-upgrade legacy marker is the fallback
  /// and is migrated on the next [_rememberActive] write.
  Future<String?> _readLastActiveId() async {
    for (final root in _sessionReadRoots()) {
      try {
        final result = await env.readTextFile('$root/$lastActiveFile');
        final raw = result.valueOrNull;
        if (raw == null) continue;
        final decoded = jsonDecode(raw);
        final id = decoded is Map ? decoded['id'] : null;
        if (id is String && id.isNotEmpty) return id;
      } on Object {
        // A missing or malformed marker in one root must not hide another.
      }
    }
    return null;
  }

  /// All managed sessions, newest first.
  List<FlutterManagedSession> get sessions =>
      _sessions.values.toList()..sort((a, b) => b.id.compareTo(a.id));

  /// Every session persisted on disk, newest first (live ones included).
  /// Storage failures yield an empty list — a broken sessions dir must not
  /// break the sidebar listing.
  ///
  /// Hosted sessions (extension panel / app tab, the active service is a
  /// relay): the session files live in the SERVICE WORKER's filesystem —
  /// the page-local repo sees an empty tree and the sidebar collapsed to
  /// a single row. The relay service's [AgentService.listSessions]
  /// (sessions_query) is the authority there.
  ///
  /// Issue #2053 AC5 — single-flight: concurrent callers (the chat-list
  /// adapter and the wide-layout shell both load at boot) share ONE
  /// listing pass; the in-flight future is handed to everyone who asks
  /// while it runs. A just-completed pass is reused for one second so
  /// decoration notifications do not cause back-to-back full stat passes.
  /// Mutations call [invalidateListing], so a post-delete load always
  /// re-lists.
  Future<List<SessionMetadata>> listPersistedSessions() {
    final inFlight = _listingInFlight;
    if (inFlight != null) return inFlight;
    final cached = _listingResult;
    final completedAt = _listingCompletedAt;
    if (cached != null &&
        completedAt != null &&
        DateTime.now().difference(completedAt) < _listingResultLifetime) {
      return Future.value(cached);
    }
    final generation = _listingGeneration;
    final future = _listPersistedUncached();
    _listingInFlight = future;
    return future
        .then((rows) {
          if (generation == _listingGeneration) {
            _listingResult = rows;
            _listingCompletedAt = DateTime.now();
          }
          return rows;
        })
        .whenComplete(() {
          if (identical(_listingInFlight, future)) _listingInFlight = null;
        });
  }

  /// Invalidates the cached listing, then reconciles loaded sessions
  /// against a FRESH disk listing. The external Drive content signal and
  /// the shell's pull handler share this serialized chain: a loaded session
  /// whose known persisted file is gone from disk is evicted locally (never
  /// deleted again — it is already gone), while brand-new unsaved chats and
  /// files still on disk are left alone.
  Future<void> reconcileRemoteDeletions() {
    if (_leaseRetryDisposed) return Future<void>.value();
    invalidateListing();
    return _scheduleRemoteDeletionReconcile();
  }
  Future<void> _scheduleRemoteDeletionReconcile() {
    if (_leaseRetryDisposed) return Future<void>.value();
    final generation = ++_remoteReconcileGeneration;
    final next = _remoteReconcileChain.then((_) async {
      // Only the newest queued signal needs a pass: a repeat while the
      // previous pass was away is served by the same fresh listing.
      if (_leaseRetryDisposed || generation != _remoteReconcileGeneration) {
        return;
      }
      try {
        await _reconcileRemoteDeletions();
      } on Object catch (error) {
        debugPrint('[fah][drive] remote reconcile failed: $error');
      }
    });
    _remoteReconcileChain = next;
    return next;
  }

  @visibleForTesting
  Future<void> debugAwaitRemoteReconcile() => _remoteReconcileChain;

  Future<void> _reconcileRemoteDeletions() async {
    if (_leaseRetryDisposed) return;
    final List<SessionMetadata> fresh;
    try {
      fresh = await _listAcrossRoots();
    } on Object catch (error) {
      debugPrint('[fah][drive] remote reconcile: fresh listing failed: $error');
      return;
    }
    if (_leaseRetryDisposed) return;
    final activeHosted = _isHostedListing(active?.service);
    final orphans = await _collectRemoteOrphans(fresh, activeHosted);
    if (orphans.isEmpty) return;
    await _activateRemoteFallback(fresh, orphans);
  }

  Future<List<FlutterManagedSession>> _collectRemoteOrphans(
    List<SessionMetadata> fresh,
    bool activeHosted,
  ) async {
    final freshIds = {for (final row in fresh) row.id};
    final orphans = <FlutterManagedSession>[];
    for (final managed in List<FlutterManagedSession>.of(_sessions.values)) {
      if (freshIds.contains(managed.id)) continue;
      // Hosted rows live in the service worker's storage; a local disk
      // listing cannot prove them deleted.
      if (managed.service.liveSessionId != null || activeHosted) continue;
      final metadata = _leaseMetadata[managed.id];
      final path = metadata?.path ?? managed.service.sessionFile;
      if (path == null || path.isEmpty) continue;
      final exists = await _remoteOrphanStillOnDisk(path);
      if (exists == null) return orphans;
      if (exists) continue;
      if (!identical(_sessions[managed.id], managed)) continue;
      orphans.add(managed);
    }
    return orphans;
  }
  /// null = the probe was interrupted by dispose; true/false when proven.
  Future<bool?> _remoteOrphanStillOnDisk(String path) async {
    try {
      final exists = (await env.exists(path)).valueOrNull ?? false;
      if (_leaseRetryDisposed) return null;
      // A file still on disk is a temporary new-session file (or a listing
      // snapshot racing the materialise) — never evict it.
      return exists;
    } on Object {
      // Cannot prove the file is gone — leave the loaded session alone.
      return true;
    }
  }

  Future<void> _activateRemoteFallback(
    List<SessionMetadata> fresh,
    List<FlutterManagedSession> orphans,
  ) async {
    final orphanIds = {for (final managed in orphans) managed.id};
    final evictedActive = _activeId != null && orphanIds.contains(_activeId);
    final cloneSource = _cloneSourceForOrphans(orphans, evictedActive);
    for (final managed in orphans) {
      _retiredSessions.add(managed.id);
      _leaseMetadata.remove(managed.id);
      _unwatchStreamingBoundary(managed.id);
      _lastMessageCache.remove(managed.id);
      _sessions.remove(managed.id);
    }
    final picked = _pickRemoteFallback(evictedActive, fresh);
    notifyListeners();
    final awaitingFallback = evictedActive && picked.loaded == null;
    if (awaitingFallback) _remoteFallbackSelecting = true;
    try {
      for (final managed in orphans) {
        await _drainEvictedRemoteSession(managed);
      }
      await _completeRemoteFallback(
        evictedActive: evictedActive,
        fallbackSelection: picked.selection,
        loadedFallback: picked.loaded,
        persistedFallback: picked.persisted,
        cloneSource: cloneSource,
      );
    } finally {
      _remoteFallbackSelecting = false;
    }
  }

  AgentService? _cloneSourceForOrphans(
    List<FlutterManagedSession> orphans,
    bool evictedActive,
  ) {
    if (!evictedActive) return null;
    for (final managed in orphans) {
      if (managed.service.configForClone != null) return managed.service;
    }
    return null;
  }

  _RemoteFallbackPick _pickRemoteFallback(
    bool evictedActive,
    List<SessionMetadata> fresh,
  ) {
    if (!evictedActive) {
      return (selection: _selectionGeneration, loaded: null, persisted: null);
    }
    final selection = ++_selectionGeneration;
    final loaded = _pickLoadedFallback(fresh);
    if (loaded != null) {
      _activeId = loaded.id;
      _rememberActive(loaded.id);
      return (selection: selection, loaded: loaded, persisted: null);
    }
    _activeId = null;
    _rememberActive(null);
    return (
      selection: selection,
      loaded: null,
      persisted: fresh.isEmpty ? null : fresh.first,
    );
  }
  Future<void> _completeRemoteFallback({
    required bool evictedActive,
    required int fallbackSelection,
    required FlutterManagedSession? loadedFallback,
    required SessionMetadata? persistedFallback,
    required AgentService? cloneSource,
  }) async {
    if (_leaseRetryDisposed || !evictedActive) return;
    if (fallbackSelection != _selectionGeneration) return;
    if (loadedFallback != null) {
      await _finishRemoteLoadedFallback(loadedFallback, fallbackSelection);
      return;
    }
    if (persistedFallback != null) {
      await _openRemotePersistedFallback(persistedFallback, cloneSource);
      return;
    }
    if (cloneSource != null) await _mintRemoteFallback(cloneSource);
  }

  Future<void> _finishRemoteLoadedFallback(
    FlutterManagedSession loadedFallback,
    int fallbackSelection,
  ) async {
    if (!identical(_sessions[loadedFallback.id], loadedFallback)) return;
    try {
      await _finishOpenSession(loadedFallback, fallbackSelection);
    } on Object catch (error) {
      debugPrint(
        '[fah][drive] remote fallback activation '
        '${loadedFallback.id} failed: $error',
      );
    }
  }

  Future<void> _openRemotePersistedFallback(
    SessionMetadata persistedFallback,
    AgentService? source,
  ) async {
    if (source == null) return;
    try {
      await openSession(
        persistedFallback,
        config: source.configForClone!,
        serviceFactory: () => source.clone(),
      );
    } on Object catch (error) {
      debugPrint(
        '[fah][drive] remote fallback open ${persistedFallback.id} '
        'failed: $error',
      );
      _remoteFallbackSelecting = false;
      if (!_leaseRetryDisposed) notifyListeners();
    }
  }

  Future<void> _mintRemoteFallback(AgentService source) async {
    _remoteFallbackSelecting = false;
    try {
      await ensureActiveSession(
        config: source.configForClone!,
        serviceFactory: () async => source.clone(),
      );
    } on Object catch (error) {
      debugPrint('[fah][drive] remote fallback mint failed: $error');
    }
  }
  Future<void> _drainEvictedRemoteSession(FlutterManagedSession managed) async {
    try {
      managed.service.abort();
    } on Object {
      // An already-disposed service must not stop the eviction.
    }
    try {
      await managed.service.waitForIdle();
    } on Object {
      // Best-effort drain — never resurrect or re-delete.
    }
    try {
      await _releaseDriveLeaseForId(managed.id);
    } on Object catch (error) {
      debugPrint(
        '[fah][drive] remote eviction release ${managed.id} failed: $error',
      );
    }
  }

  /// The remaining loaded session to make active, ordered by the FRESH
  /// listing (newest first). Loaded sessions with no listing row yet
  /// (temporary new-session files) follow in activity order instead of
  /// being dropped.
  FlutterManagedSession? _pickLoadedFallback(List<SessionMetadata>? freshRows) {
    final seen = <String>{};
    for (final row in freshRows ?? const <SessionMetadata>[]) {
      final managed = _sessions[row.id];
      if (managed != null && seen.add(row.id)) return managed;
    }
    final remaining =
        _sessions.values.where((managed) => seen.add(managed.id)).toList()
          ..sort((a, b) {
            final byTime = b.lastUpdatedAt.compareTo(a.lastUpdatedAt);
            if (byTime != 0) return byTime;
            return b.id.compareTo(a.id);
          });
    return remaining.isEmpty ? null : remaining.first;
  }

  /// Drops the shared in-flight listing (and any result it may have
  /// seeded) so the next [listPersistedSessions] re-lists from the repo —
  /// the explicit invalidation point for deletes, closes and refreshes.
  void invalidateListing() {
    _listingGeneration++;
    _listingInFlight = null;
    _listingResult = null;
    _listingCompletedAt = null;
    // An explicit refresh may have brought a new parent registry online.
    // Retry still-unresolved VISIBLE children; ordinary decoration
    // notifications never clear this negative cache and cannot cause a
    // resolve → notify → resolve loop.
    _subagentResolutionAttempted.clear();
  }

  /// The one listing pass behind [listPersistedSessions].
  Future<List<SessionMetadata>> _listPersistedUncached() async {
    final active = this.active?.service;
    if (_isHostedListing(active)) {
      return _listViaHostService(active!);
    }
    try {
      final listed = await _listAcrossRoots();
      // Issue #2053: the first emission is index-priced. Legacy parent
      // resolution scans real transcripts (16 MiB per parent in the worst
      // case), so it runs ONLY for visible rows through
      // [warmSubagentParents]. Previously resolved links ride the listing
      // from this in-memory snapshot; unresolved children render as
      // orphans until their own visible-row request lands.
      final relinked = _resolvedSubagentParents;
      // Issue #2053 AC4: names the persisted listing index already knows
      // ride along for free — zero probes (the lazy fill tops up the
      // rest, see [warmSessionNames]).
      try {
        _sessionNameCache.addAll(await _repo.knownSessionNames());
      } on Object {
        // Name pre-fill is decorative — a broken index must not fail the
        // listing (the broken-sessions-dir rule).
      }
      if (relinked.isEmpty) return listed;
      return relinkSubagentParents(listed, relinked);
    } on Object catch (error) {
      // Storage failures yield an empty list — a broken sessions dir must
      // not break the sidebar listing. But NEVER silently: an empty
      // sidebar with healthy rows on disk is undebuggable without this
      // line (P3: "локальных сессий не видно" with 900+ files listing
      // fine from a shell).
      debugPrint('[fah][sessions] list failed: $error');
      return const [];
    }
  }
  /// The shared in-flight listing plus a one-second completed-result
  /// window. Decoration notifications (preview/name/parent fills)
  /// otherwise launch another full 1000-file stat pass as soon as the
  /// previous one finishes. Generation guards keep stale async results
  /// from crossing an explicit invalidation.
  Future<List<SessionMetadata>>? _listingInFlight;
  List<SessionMetadata>? _listingResult;
  DateTime? _listingCompletedAt;
  int _listingGeneration = 0;
  static const Duration _listingResultLifetime = Duration(seconds: 1);

  /// Resolved legacy child → parent links, applied to every later listing.
  final Map<String, String> _resolvedSubagentParents = {};

  /// Visible legacy children already attempted in this manager lifetime.
  /// Includes misses: 156/312 unresolved children on the real corpus have
  /// no recoverable registry link, and re-scanning every parent on each
  /// repaint was the multi-second boot regression behind #2053.
  final Set<String> _subagentResolutionAttempted = {};

  /// Coalesced on-demand work. The universe supplies parent candidates,
  /// while only [sessions] passed to [warmSubagentParents] are unresolved
  /// children to scan for — never the entire corpus by default.
  final Map<String, SessionMetadata> _subagentResolutionPending = {};
  List<SessionMetadata> _subagentResolutionUniverse = const [];
  Future<void>? _subagentResolutionInFlight;
  /// Resolves legacy parent links for VISIBLE [sessions] only. Calls are
  /// coalesced into one drain; resolved links repaint once and subsequent
  /// listings reuse them. Misses are cached until [invalidateListing].
  Future<void> warmSubagentParents(
    List<SessionMetadata> sessions, {
    List<SessionMetadata>? allSessions,
  }) {
    if (_isHostedListing(active?.service)) return Future.value();
    _updateSubagentResolutionUniverse(sessions, allSessions);
    for (final session in sessions) {
      if (!isSubagentSession(session) ||
          subagentParentId(session) != null ||
          _resolvedSubagentParents.containsKey(session.id) ||
          _subagentResolutionAttempted.contains(session.id)) {
        continue;
      }
      _subagentResolutionPending[session.id] = session;
    }
    final inFlight = _subagentResolutionInFlight;
    if (inFlight != null) return inFlight;
    if (_subagentResolutionPending.isEmpty) return Future.value();
    final future = _drainSubagentParentWarm();
    _subagentResolutionInFlight = future;
    return future.whenComplete(() {
      if (identical(_subagentResolutionInFlight, future)) {
        _subagentResolutionInFlight = null;
      }
    });
  }

  void _updateSubagentResolutionUniverse(
    List<SessionMetadata> sessions,
    List<SessionMetadata>? allSessions,
  ) {
    if (allSessions != null) {
      _subagentResolutionUniverse = allSessions;
    } else if (_subagentResolutionUniverse.isEmpty) {
      _subagentResolutionUniverse = sessions;
    }
  }

  Future<void> _drainSubagentParentWarm() async {
    while (_subagentResolutionPending.isNotEmpty) {
      final batch = _subagentResolutionPending.values.toList();
      _subagentResolutionPending.clear();
      _subagentResolutionAttempted.addAll(batch.map((session) => session.id));
      final candidates = <SessionMetadata>[
        for (final session in _subagentResolutionUniverse)
          if (!isSubagentSession(session)) session,
        ...batch,
      ];
      try {
        final resolved = await _parentResolver.resolve(candidates);
        var changed = false;
        for (final entry in resolved.entries) {
          if (_resolvedSubagentParents[entry.key] == entry.value) continue;
          _resolvedSubagentParents[entry.key] = entry.value;
          changed = true;
        }
        final cached = _listingResult;
        if (cached != null && resolved.isNotEmpty) {
          _listingResult = relinkSubagentParents(cached, resolved);
        }
        if (changed) notifyListeners();
      } on Object catch (error) {
        // Decorative hierarchy repair must never break the visible rows.
        debugPrint('[fah][sessions] lazy parent resolve failed: $error');
      }
    }
  }

  /// Display names learned WITHOUT boot probes: the persisted listing
  /// index's names plus everything [warmSessionNames] has probed so far.
  /// UI surfaces render these synchronously and let the rest fill in.
  final Map<String, String> _sessionNameCache = {};
  /// Ids probed by [warmSessionNames] that carry NO session_info name —
  /// the negative half of the cache. Without it every projection would
  /// re-probe all unnamed tiles (the 883-of-908 majority on the real
  /// corpus). Per manager instance: the next boot re-probes once, so a
  /// name learned mid-run appears after restart.
  final Set<String> _probedWithoutName = {};

  /// Snapshot of the lazily known session names (id → name). Never
  /// touches the disk — safe to call per tile build.
  Map<String, String> get knownSessionNames =>
      Map.unmodifiable(_sessionNameCache);

  /// The known name for one session id, or null (derived title fallback).
  String? sessionNameFor(String id) => _sessionNameCache[id];

  /// In-flight-name generations: a newer warm request supersedes an older
  /// one's remaining probes (the tile that asked may be long gone).
  int _nameWarmGeneration = 0;
  /// Issue #2053 AC4 — the bounded, cancellable lazy name fill. Probes
  /// ONLY the ids missing from [knownSessionNames], 4 at a time, entirely
  /// off the boot path; every landed name updates the cache and a single
  /// [notifyListeners] at completion repaints the tiles (their titles
  /// re-derive through the same listenable). Superseded by any newer
  /// call; persists the learned names into the listing index so the NEXT
  /// boot renders them with zero probes.
  Future<void> warmSessionNames(List<SessionMetadata> sessions) async {
    if (_isHostedListing(active?.service)) return;
    final pending = [
      for (final session in sessions)
        if (!_sessionNameCache.containsKey(session.id) &&
            !_probedWithoutName.contains(session.id))
          session,
    ];
    if (pending.isEmpty) return;
    final generation = ++_nameWarmGeneration;
    final learned = <String, String>{};
    var next = 0;
    Future<void> worker() async {
      while (next < pending.length && generation == _nameWarmGeneration) {
        final metadata = pending[next++];
        try {
          final name = await _repo.sessionNameQuick(metadata);
          if (name != null) {
            learned[metadata.id] = name;
            _sessionNameCache[metadata.id] = name;
          } else {
            _probedWithoutName.add(metadata.id);
          }
        } on Object {
          // Broken or foreign session file: skip, never break the fill.
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 4 && i < pending.length; i++) worker(),
    ]);
    if (learned.isNotEmpty) {
      try {
        await _repo.rememberSessionNames(learned);
      } on Object {
        // Cache-only: the next boot just re-probes those tiles.
      }
    }
    if (generation == _nameWarmGeneration) notifyListeners();
  }

  /// Repaints the session-driven UI without a state mutation — the one
  /// public hook for off-mutation refreshes. The chat-list adapter's lazy
  /// preview fill (issue #2053) lands transcript tails AFTER its
  /// projection returned; rows repaint through this (the same
  /// manager-listener path the lazy name fill uses).
  void notifySessionListeners() => notifyListeners();

  /// Hosted sessions (extension panel / app tab): the session files live
  /// in the SERVICE WORKER's filesystem — the page-local repo sees an
  /// empty tree and the sidebar collapses to a single row. The relay
  /// service's [AgentService.listSessions] (sessions_query) is the
  /// authority there.
  Future<List<SessionMetadata>> _listViaHostService(AgentService active) async {
    try {
      return await active.listSessions();
    } on Object catch (error) {
      debugPrint('[fah][sessions] hosted list failed: $error');
      return const [];
    }
  }
  /// Every root whose sessions and last-active marker participate in boot
  /// continuity. The default root is always first and owns new writes.
  List<String> _sessionReadRoots() => includeSharedSessionRoots
      ? _sessionRootsResolver(env, sessionsRoot)
      : <String>[sessionsRoot];

  /// The local listing: the default repo, or a merge across every session
  /// root (app-owned + mounted legacy; macOS App Group + fallback).
  Future<List<SessionMetadata>> _listAcrossRoots() async {
    final roots = _sessionReadRoots();
    if (roots.length <= 1) {
      final listed = await _repo.list();
      _logListing(roots, listed);
      return listed;
    }
    final merged = await mergeSessionsAcrossRoots(
      roots: roots,
      listRoot: (root) async => root == sessionsRoot
          ? _repo.list()
          : JsonlSessionRepo(fs: env, sessionsRoot: root).list(),
    );
    _logListing(roots, merged);
    return merged;
  }

  /// One compact line per listing pass: the roots and the ids that came
  /// back. Comparing this line between two windows shows the missing
  /// session immediately instead of a «3 vs 4» argument.
  void _logListing(List<String> roots, List<SessionMetadata> sessions) {
    debugPrint(
      '[fah][sessions] list: roots=${roots.join(',')} '
      'count=${sessions.length} '
      'ids=${sessions.map((m) => m.id.length > 13 ? m.id.substring(0, 13) : m.id).join(',')}',
    );
  }

  /// Whether the ACTIVE service is a hosted relay whose listing replaces
  /// the local repo's view.
  bool _isHostedListing(AgentService? active) =>
      active != null && active.liveSessionId != null;
  /// The active session, if any.
  FlutterManagedSession? get active =>
      _activeId == null ? null : _sessions[_activeId];

  /// The `session_info` display names of [sessions], keyed by session id —
  /// the names the CLI writes with `/rename` straight into the session
  /// JSONL. Best-effort: a session that fails to open contributes no name
  /// (its tile falls back to the derived title).
  Future<Map<String, String>> readSessionNames(
    List<SessionMetadata> sessions,
  ) async {
    // Bounded fan-out lives on the repo (issue #199 AC3): quick tail
    // scans, 16 at a time; results key by metadata.id.
    return _repo.sessionNamesQuick(sessions);
  }

  /// Last-real-message cache for the VISIBLE sidebar rows. The repo listing
  /// stays header/stat-only; only the UI asks for this bounded decoration.
  final Map<String, ({int? size, int? mtime, DateTime? at})> _lastMessageCache =
      {};

  @visibleForTesting
  void Function(List<SessionMetadata> sessions)? debugLastMessageRead;
  /// Adds last-user/assistant timestamps without doing work per listing.
  /// A row is re-read only after its size/mtime fingerprint changes.
  Future<List<SessionMetadata>> withLastMessages(
    List<SessionMetadata> sessions,
  ) async {
    debugLastMessageRead?.call(sessions);
    final enriched = await _repo.mapBounded(sessions, _withLastMessage);
    return enriched..sort(compareSessionLastMessage);
  }

  Future<SessionMetadata> _withLastMessage(SessionMetadata session) async {
    final size = session.sizeBytes;
    final mtime = session.lastUpdatedAt?.millisecondsSinceEpoch;
    final cached = _lastMessageCache[session.id];
    if (cached != null && cached.size == size && cached.mtime == mtime) {
      return _sessionWithLastMessage(session, cached.at);
    }
    final at = await _repo.readLastMessageAt(session.path);
    _lastMessageCache[session.id] = (size: size, mtime: mtime, at: at);
    return _sessionWithLastMessage(session, at);
  }

  SessionMetadata _sessionWithLastMessage(
    SessionMetadata session,
    DateTime? at,
  ) => SessionMetadata(
    id: session.id,
    createdAt: session.createdAt,
    cwd: session.cwd,
    path: session.path,
    lastUpdatedAt: session.lastUpdatedAt,
    lastMessageAt: at,
    parentSessionPath: session.parentSessionPath,
    metadata: session.metadata,
    sizeBytes: session.sizeBytes,
  );

  /// The active session id, if any.
  String? get activeId => _activeId;
  /// Whether any session is currently streaming.
  bool get anyStreaming => _sessions.values.any((s) => s.service.isStreaming);

  /// The ids of sessions currently being pre-cached (opened in the
  /// background without switching the active session). Prevents duplicate
  /// speculative loads for the same session.
  final Set<String> _preCaching = {};

  /// Opens a persisted session in the background **without** making it
  /// active. Used for speculative pre-caching of adjacent sessions in the
  /// pager so the user does not see a spinner when swiping to a neighbor.
  ///
  /// Silently skips sessions that are already live or already being
  /// pre-cached. Never throws — a failed pre-cache is a no-op.
  Future<void> preCacheSession(
    SessionMetadata metadata, {
    required AgentConfig config,
    required FutureOr<AgentService> Function() serviceFactory,
  }) async {
    _leaseMetadata[metadata.id] = metadata;
    if (!_preCacheAdmitted(metadata)) return;
    try {
      final service = await serviceFactory();
      await service.loadSession(metadata);
      _installPreCached(metadata, service);
    } on Object {
      // Pre-cache failure is invisible to the user — they will see a
      // spinner when they actually swipe to this session, same as before.
    } finally {
      _preCaching.remove(metadata.id);
    }
  }

  /// The three early-exit guards: already managed, over the load budget
  /// (a speculative background open of a giant must not run — its
  /// windowed failure would degrade to the full-open fallback, the
  /// heap-storm path), already in flight. Admitting claims the
  /// in-flight slot.
  bool _preCacheAdmitted(SessionMetadata metadata) {
    if (_sessions.containsKey(metadata.id)) return false;
    if (_tooLarge(metadata)) return false;
    return _preCaching.add(metadata.id);
  }
  /// Installs a successfully pre-cached service as a managed session.
  /// Does NOT set _activeId or _rememberActive — this is background work.
  void _installPreCached(SessionMetadata metadata, AgentService service) {
    if (_leaseRetryDisposed ||
        _retiredSessions.contains(metadata.id) ||
        _sessions.containsKey(metadata.id)) {
      return; // disposed, closed, or lost a race
    }
    final managed = FlutterManagedSession(
      id: metadata.id,
      service: service,
      createdAt: metadata.createdAt,
      lastUpdatedAt: metadata.lastUpdatedAt ?? metadata.createdAt,
    );
    _sessions[metadata.id] = managed;
    _watchStreamingBoundary(managed);
    notifyListeners();
  }

  int _leaseGeneration(String sessionId) => _leaseGenerations[sessionId] ?? 0;

  void _watchStreamingBoundary(FlutterManagedSession managed) {
    final id = managed.id;
    if (_streamingBoundaryListeners.containsKey(id)) return;
    final service = managed.service;
    service.ensureWriteOwnership = () => _ensureWriteOwnership(id, service);
    void listener() {
      if (_leaseRetryDisposed || !identical(_sessions[id]?.service, service)) {
        return;
      }
      if (service.isStreaming) {
        _sawStreaming[id] = true;
        return;
      }
      final sawStreaming = _sawStreaming[id] == true;
      if (!sawStreaming && _activeId == id) {
        // Never started a turn in this tab: keep the open-time claim.
        return;
      }
      if (sawStreaming) {
        _sawStreaming[id] = false;
        // A turn just ended: release the session even though the tab stays
        // open, so another tab can take over immediately.
        if (_heldLeasePaths.containsKey(id)) {
          unawaited(_releaseLeaseAfterTurnEnd(id));
          return;
        }
      }
      if (_activeId == id) return;
      if (!_heldLeasePaths.containsKey(id) &&
          !_leaseRetryAttempts.containsKey(id)) {
        return;
      }
      unawaited(_releaseInactiveLeaseAfterIdle(id));
    }

    _streamingBoundaryListeners[id] = listener;
    service.addListener(listener);
  }
  void _unwatchStreamingBoundary(String sessionId) {
    final listener = _streamingBoundaryListeners.remove(sessionId);
    final service = _sessions[sessionId]?.service;
    if (listener != null && service != null) {
      service.removeListener(listener);
    }
  }

  bool _leaseEligible(String sessionId) {
    final managed = _sessions[sessionId];
    return managed != null &&
        !_retiredSessions.contains(sessionId) &&
        (_activeId == sessionId || managed.service.isStreaming);
  }

  Future<void> _releaseLeaseAfterTurnEnd(String sessionId) async {
    // Per-turn release everywhere (owner contract): a turn-end frees the
    // lease so another device can open; the next local send re-acquires.
    final generation = _leaseGeneration(sessionId);
    final managed = _sessions[sessionId];
    if (managed == null) return;
    await managed.service.waitForIdle();
    if (_leaseRetryDisposed ||
        generation != _leaseGeneration(sessionId) ||
        managed.service.isStreaming) {
      return;
    }
    await _releaseDriveLeaseForId(sessionId);
  }

  /// Acquires writer ownership right before a user prompt (the lease was
  /// released at the previous turn's end). If a foreign owner is live the
  /// service becomes a viewer/forwarder instead and the caller forwards.
  FutureOr<bool> _ensureWriteOwnership(String sessionId, AgentService service) {
    if (_leaseRetryDisposed) return true;
    if (_heldLeasePaths.containsKey(sessionId)) return true;
    final metadata = _leaseMetadata[sessionId];
    if (metadata == null) return true;
    if (_retiredSessions.contains(sessionId)) return true;
    return _ensureWriteOwnershipAsync(sessionId, service, metadata);
  }
  Future<bool> _ensureWriteOwnershipAsync(
    String sessionId,
    AgentService service,
    SessionMetadata metadata,
  ) async {
    debugPrint(
      '[fah][lease] ${sessionId}: ensure-writer attempt (held=$_heldLeasePaths '
      'retry=${_leaseRetryAttempts[sessionId]} viewer=${service.isRunningAgentAttached})',
    );
    try {
      final outcome = await _acquireDriveLease(metadata);
      debugPrint('[fah][lease] ${sessionId}: ensure-writer outcome=$outcome');
      switch (outcome) {
        case _LeaseDriveOutcome.acquired:
          if (service.isRunningAgentAttached) {
            await service.reloadAsSessionWriter(metadata);
          }
          return true;
        case _LeaseDriveOutcome.unenforced:
        case _LeaseDriveOutcome.invalidated:
          return true;
      }
    } on SessionDrivenElsewhereException catch (error) {
      debugPrint(
        '[fah][lease] ${sessionId}: ensure-writer BLOCKED by '
        '${error.lease.host}/${error.lease.pid}/${error.lease.bootId}/'
        '${error.lease.heartbeatAt} — attaching viewer + scheduling retry',
      );
      service.attachToRunningAgent(
        input: _runningAgentInputFor(metadata, service.env),
        owner: error.lease,
      );
      if (_isPerTurnDriveLease) {
        _scheduleDriveLeaseRetry(metadata);
      }
      return false;
    }
  }

  /// Creates a new session and makes it active.
  Future<FlutterManagedSession> createSession({
    required AgentConfig config,
    required Future<AgentService> Function() serviceFactory,
  }) async {
    // Creation is selection intent too: a slow factory/initialize must not
    // activate over a newer open (and a newer create must beat an old open).
    final selection = ++_selectionGeneration;
    final service = await serviceFactory();
    service.onSessionMaterialised = _onCreatedSessionMaterialised;
    await service.initialize();
    final id = service.currentSessionId;
    if (id == null) {
      throw StateError('AgentService did not initialize a session id');
    }
    SessionMetadata? metadata;
    try {
      metadata = (await _repo.list()).where((m) => m.id == id).firstOrNull;
    } on Object {
      // Lease lookup must never block session creation (fail-open). Once a
      // path IS known, however, ownership itself remains fail-closed.
    }
    if (metadata != null) {
      _leaseMetadata[id] = metadata;
      try {
        await _acquireDriveLease(metadata);
      } on SessionDrivenElsewhereException catch (error) {
        await _attachLoadedSession(service, metadata, error.lease);
      }
    }
    final now = DateTime.now();
    final managed = FlutterManagedSession(
      id: id,
      service: service,
      createdAt: now,
      lastUpdatedAt: now,
    );
    // A stale create still remains available in the manager; only its
    // activation is gated by the intent generation.
    if (!_leaseRetryDisposed && !_retiredSessions.contains(id)) {
      _sessions[id] = managed;
      _watchStreamingBoundary(managed);
    }
    // Issue #2053: the session file now exists on disk (the repo already
    // upserted the listing index) — the next persisted listing must not
    // be served from a pre-create pass.
    invalidateListing();
    return _finishOpenSession(managed, selection, reacquire: false);
  }

  Future<void> _onCreatedSessionMaterialised(SessionMetadata metadata) async {
    _leaseMetadata[metadata.id] = metadata;
    if (!_leaseEligible(metadata.id) ||
        _heldLeasePaths.containsKey(metadata.id)) {
      return;
    }
    final managed = _sessions[metadata.id]!;
    try {
      await _acquireDriveLease(metadata);
    } on SessionDrivenElsewhereException catch (error) {
      await _attachLoadedSession(managed.service, metadata, error.lease);
    }
  }

  /// Adds an existing [AgentService] as a managed session, making it active.
  /// Used in tests where the service is already initialized. [createdAt]
  /// pins the tile subtitle (goldens need deterministic timestamps).
  void addSession(
    String id,
    AgentService service, {
    DateTime? createdAt,
    DateTime? lastUpdatedAt,
  }) {
    _unwatchStreamingBoundary(id);
    _retiredSessions.remove(id);
    final managed = FlutterManagedSession(
      id: id,
      service: service,
      createdAt: createdAt,
      lastUpdatedAt: lastUpdatedAt,
    );
    _sessions[id] = managed;
    _watchStreamingBoundary(managed);
    final selection = ++_selectionGeneration;
    unawaited(_finishOpenSession(managed, selection, reacquire: false));
  }
  /// Re-keys the ACTIVE session slot to [newId] — the hosted equivalent
  /// of a session switch. The relay service adopts the SW's live session
  /// id on every session_new/session_open (from ANY surface, via the
  /// attach broadcast); without a re-key the manager slot keeps its boot
  /// id and every active-dot/tile label in the UI points at a session
  /// that is no longer live.
  void rekeyActiveSession(String newId, {DateTime? createdAt}) {
    final activeSlot = active;
    if (activeSlot == null) return;
    final oldId = activeSlot.id;
    if (oldId == newId) {
      // Same session — still refresh the stamp: the tile shows a time
      // label that would otherwise stay pinned to the slot's boot time.
      return;
    }
    _sessions.remove(oldId);
    _sessions[newId] = FlutterManagedSession(
      id: newId,
      service: activeSlot.service,
      createdAt: createdAt,
    );
    _activeId = newId;
    _rememberActive(newId);
    notifyListeners();
  }

  /// Opens an existing session from disk and makes it active.
  Future<FlutterManagedSession> openSession(
    SessionMetadata metadata, {
    required AgentConfig config,
    required FutureOr<AgentService> Function() serviceFactory,
  }) async {
    final selection = ++_selectionGeneration;
    _retiredSessions.remove(metadata.id);
    _leaseMetadata[metadata.id] = metadata;
    final existing = _sessions[metadata.id];
    if (existing != null) {
      debugPrint(
        '[fah][sessions] open ${metadata.id}: slot already loaded — '
        'activating',
      );
      return _finishOpenSession(existing, selection);
    }
    final pending = _openingSessions[metadata.id];
    if (pending != null) {
      debugPrint(
        '[fah][sessions] open ${metadata.id}: awaiting the in-flight open',
      );
      return _finishOpenSession(await pending, selection, reacquire: false);
    }
    debugPrint(
      '[fah][sessions] open ${metadata.id}: not in memory — loading from '
      'disk (${_sessions.length} loaded)',
    );
    final opening = _loadPersistedSession(
      metadata,
      config: config,
      serviceFactory: serviceFactory,
    );
    _openingSessions[metadata.id] = opening;
    try {
      return await _finishOpenSession(
        await opening,
        selection,
        reacquire: false,
      );
    } finally {
      if (identical(_openingSessions[metadata.id], opening)) {
        _openingSessions.remove(metadata.id);
      }
    }
  }

  /// The shared disk half of [openSession]. It deliberately has no selection
  /// generation: every same-id caller applies its own intent in
  /// [_finishOpenSession] when this one load completes.
  Future<FlutterManagedSession> _loadPersistedSession(
    SessionMetadata metadata, {
    required AgentConfig config,
    required FutureOr<AgentService> Function() serviceFactory,
  }) async {
    final openWatch = Stopwatch()..start();
    // Issue #381: over-budget sessions route through the WINDOWED open —
    // the old refuse-gate sat in front of a loader that only materializes
    // the tail window. The full-open fallback is refused for them: a
    // windowed failure there would degrade to a whole-file read of
    // exactly the file the budget exists for — SessionTooLargeException
    // is that fallback's guard, nothing else.
    final oversized = _tooLarge(metadata);
    // Ownership lease (#428): a live lease means another host is already
    // DRIVING. Open the SAME ordinary AgentService chat in input-forwarding
    // mode — no second writer, no separate viewer model, no popup.
    SessionLease? runningOwner;
    if (_isPerTurnDriveLease) {
      runningOwner = await _liveForeignDriveLease(metadata);
    } else {
      try {
        await _acquireDriveLease(metadata);
      } on SessionDrivenElsewhereException catch (error) {
        runningOwner = error.lease;
      }
    }
    final leaseMs = openWatch.elapsedMilliseconds;
    final service = await serviceFactory();
    final owner = runningOwner;
    if (owner != null) {
      service.attachToRunningAgent(
        input: _runningAgentInputFor(metadata, service.env),
        owner: owner,
      );
    }
    final factoryMs = openWatch.elapsedMilliseconds - leaseMs;
    await debugOpenSessionGate?.call(metadata.id);
    try {
      await service.loadSession(metadata, allowFullOpenFallback: !oversized);
      debugPrint(
        '[fah][sessions] open ${metadata.id}: lease=${leaseMs}ms '
        'factory=${factoryMs}ms '
        'load=${openWatch.elapsedMilliseconds - leaseMs - factoryMs}ms '
        'total=${openWatch.elapsedMilliseconds}ms',
      );
    } on Object catch (error) {
      await _releaseDriveLeaseForId(metadata.id);
      if (!oversized) rethrow;
      debugPrint(
        '[fah][sessions] open ${metadata.id}: windowed open failed '
        '($error) — over the $maxSessionLoadBytes-byte budget, '
        'REFUSING the full open',
      );
      throw SessionTooLargeException(metadata, maxSessionLoadBytes);
    }
    final managed = FlutterManagedSession(
      id: metadata.id,
      service: service,
      createdAt: metadata.createdAt,
      lastUpdatedAt: metadata.lastUpdatedAt ?? metadata.createdAt,
    );
    if (!_leaseRetryDisposed && !_retiredSessions.contains(metadata.id)) {
      _sessions[metadata.id] = managed;
      _watchStreamingBoundary(managed);
    }
    return managed;
  }

  Future<void> _attachLoadedSession(
    AgentService service,
    SessionMetadata metadata,
    SessionLease owner,
  ) async {
    service.attachToRunningAgent(
      input: _runningAgentInputFor(metadata, service.env),
      owner: owner,
    );
    await service.loadSession(metadata);
  }
  SessionInputChannel _runningAgentInputFor(
    SessionMetadata metadata,
    ExecutionEnv inputEnv,
  ) {
    final (root, slug) = sessionRootAndSlugForPath(
      defaultRoot: sessionsRoot,
      sessionPath: metadata.path,
      fallbackCwd: metadata.cwd,
    );
    debugPrint(
      '[fah][attach] ${metadata.id} input path=${metadata.path} '
      'root=$root slug=$slug',
    );
    return FileSessionInputChannel(
      repository: FileMessagingRepository(
        env: inputEnv,
        root: '$root/$slug/messages',
      ),
    );
  }

  Future<FlutterManagedSession> _finishOpenSession(
    FlutterManagedSession managed,
    int selection, {
    bool reacquire = true,
  }) async {
    if (_leaseRetryDisposed) return managed;
    var activate =
        selection == _selectionGeneration &&
        !_retiredSessions.contains(managed.id);
    final metadata = _leaseMetadata[managed.id];
    if (activate && reacquire && metadata != null && leaseStore != null) {
      try {
        activate = await _prepareSessionActivation(
          managed,
          metadata,
          selection,
        );
      } on Object {
        await _reconcileInactiveLeases();
        rethrow;
      }
    }
    if (activate && selection == _selectionGeneration) {
      _activeId = managed.id;
      _rememberActive(managed.id);
    } else {
      debugPrint(
        '[fah][sessions] open ${managed.id}: loaded in background — a '
        'newer selection owns the active session',
      );
    }
    if (!_leaseRetryDisposed) notifyListeners();
    await _reconcileInactiveLeases();
    return managed;
  }

  /// Resolves ownership BEFORE an already-loaded service becomes active.
  /// A foreign owner keeps the service in forwarding mode. A successful
  /// reacquisition of such a service performs a real reload, which rebuilds
  /// the writer mailbox/inbox state instead of merely clearing a flag.
  Future<bool> _prepareSessionActivation(
    FlutterManagedSession managed,
    SessionMetadata metadata,
    int selection,
  ) {
    if (_isPerTurnDriveLease) {
      return _preparePerTurnActivation(managed, metadata, selection);
    }
    return _prepareLeaseHandoffActivation(managed, metadata, selection);
  }

  bool _activationSuperseded(int selection) =>
      selection != _selectionGeneration || _leaseRetryDisposed;

  Future<bool> _preparePerTurnActivation(
    FlutterManagedSession managed,
    SessionMetadata metadata,
    int selection,
  ) async {
    final service = managed.service;
    final owner = await _liveForeignDriveLease(metadata);
    if (_activationSuperseded(selection)) return false;
    if (owner == null) {
      return _activatePerTurnWriter(service, metadata, selection);
    }
    final sameForeignOwner =
        service.isRunningAgentAttached &&
        service.runningAgentOwner != null &&
        service.runningAgentOwner!.bootId == owner.bootId;
    if (sameForeignOwner) return true;
    await _attachLoadedSession(service, metadata, owner);
    return selection == _selectionGeneration;
  }

  Future<bool> _activatePerTurnWriter(
    AgentService service,
    SessionMetadata metadata,
    int selection,
  ) async {
    if (service.isRunningAgentAttached) {
      await service.reloadAsSessionWriter(metadata);
    }
    return selection == _selectionGeneration;
  }

  Future<bool> _prepareLeaseHandoffActivation(
    FlutterManagedSession managed,
    SessionMetadata metadata,
    int selection,
  ) async {
    final id = managed.id;
    final service = managed.service;
    _leaseHandoffCounts[id] = (_leaseHandoffCounts[id] ?? 0) + 1;
    try {
      while (_leaseHandoffLoopActive(id, selection)) {
        if (_heldLeasePaths.containsKey(id)) {
          return _finishHeldLeaseActivation(service, metadata, selection);
        }
        final generation = _leaseGeneration(id);
        final _LeaseDriveOutcome outcome;
        try {
          outcome = await _acquireDriveLease(metadata);
        } on SessionDrivenElsewhereException catch (error) {
          return await _handleForeignLeaseActivation(
            error,
            metadata,
            service,
            selection,
          );
        }
        final result = await _applyLeaseOutcomeActivation(
          outcome,
          service,
          metadata,
          id,
          generation,
          selection,
        );
        if (result != null) return result;
      }
      return false;
    } finally {
      final remaining = (_leaseHandoffCounts[id] ?? 1) - 1;
      if (remaining == 0) {
        _leaseHandoffCounts.remove(id);
      } else {
        _leaseHandoffCounts[id] = remaining;
      }
    }
  }

  bool _leaseHandoffLoopActive(String id, int selection) =>
      !_leaseRetryDisposed &&
      selection == _selectionGeneration &&
      !_retiredSessions.contains(id);

  Future<bool> _finishHeldLeaseActivation(
    AgentService service,
    SessionMetadata metadata,
    int selection,
  ) async {
    if (service.isRunningAgentAttached) {
      await service.reloadAsSessionWriter(metadata);
    }
    return selection == _selectionGeneration;
  }

  Future<bool> _handleForeignLeaseActivation(
    SessionDrivenElsewhereException error,
    SessionMetadata metadata,
    AgentService service,
    int selection,
  ) async {
    if (_activationSuperseded(selection)) return false;
    final previousOwner = service.runningAgentOwner;
    final sameForeignOwner =
        service.isRunningAgentAttached &&
        previousOwner != null &&
        previousOwner.host == error.lease.host &&
        previousOwner.bootId == error.lease.bootId &&
        previousOwner.pid == error.lease.pid;
    if (sameForeignOwner) {
      // Already a viewer attached to THIS owner: switching back to the
      // row must be instant. Re-reading the whole transcript every
      // activation made rapid session clicks take ~0.5s each.
      service.attachToRunningAgent(
        input: _runningAgentInputFor(metadata, service.env),
        owner: error.lease,
      );
      return selection == _selectionGeneration;
    }
    // Ownership moved to a different foreign host (or this service was
    // not attached yet): reload through the ordinary loader so the
    // viewer follows the new writer.
    await _attachLoadedSession(service, metadata, error.lease);
    return selection == _selectionGeneration;
  }

  Future<bool?> _applyLeaseOutcomeActivation(
    _LeaseDriveOutcome outcome,
    AgentService service,
    SessionMetadata metadata,
    String id,
    int generation,
    int selection,
  ) async {
    switch (outcome) {
      case _LeaseDriveOutcome.acquired:
        if (_heldLeasePaths.containsKey(id)) {
          return _finishHeldLeaseActivation(service, metadata, selection);
        }
        return null;
      case _LeaseDriveOutcome.unenforced:
        if (service.isRunningAgentAttached) {
          await service.reloadAsSessionWriter(metadata);
        }
        return selection == _selectionGeneration;
      case _LeaseDriveOutcome.invalidated:
        // A close/reopen may have superseded the request we joined. Retry
        // only when the lifecycle generation actually moved; otherwise a
        // disposed/retired session falls out through the loop guard.
        if (generation == _leaseGeneration(id)) return false;
        return null;
    }
  }

  /// Reconciles claims against the latest settled selection. Streaming work
  /// is left alone here; its service listener waits for the final drain and
  /// then calls the same guarded release path.
  Future<void> _reconcileInactiveLeases() async {
    if (_leaseRetryDisposed) return;
    final ids = <String>{..._heldLeasePaths.keys, ..._leaseRetryAttempts.keys};
    for (final id in ids) {
      final managed = _sessions[id];
      if (_leaseEligible(id) ||
          _leaseHandoffCounts.containsKey(id) ||
          (managed?.service.isStreaming ?? false)) {
        continue;
      }
      await _releaseInactiveLeaseAfterIdle(id);
    }
  }

  Future<void> _releaseInactiveLeaseAfterIdle(String sessionId) {
    final pending = _leaseDrains[sessionId];
    if (pending != null) return pending;
    final drain = _drainInactiveLease(sessionId);
    _leaseDrains[sessionId] = drain;
    return drain.whenComplete(() {
      if (identical(_leaseDrains[sessionId], drain)) {
        _leaseDrains.remove(sessionId);
      }
      // A close/reopen may have replaced the claim while an older idle wait
      // was away. Do not let that replacement strand without its own drain.
      if (!_leaseRetryDisposed &&
          !_leaseHandoffCounts.containsKey(sessionId) &&
          !_leaseEligible(sessionId) &&
          (_heldLeasePaths.containsKey(sessionId) ||
              _leaseRetryAttempts.containsKey(sessionId))) {
        unawaited(_releaseInactiveLeaseAfterIdle(sessionId));
      }
    });
  }

  Future<void> _drainInactiveLease(String sessionId) async {
    final generation = _leaseGeneration(sessionId);
    final managed = _sessions[sessionId];
    if (managed != null) {
      if (_activeId == sessionId || managed.service.isStreaming) return;
      await managed.service.waitForIdle();
    }
    if (_leaseRetryDisposed ||
        generation != _leaseGeneration(sessionId) ||
        _leaseHandoffCounts.containsKey(sessionId) ||
        _leaseEligible(sessionId) ||
        (managed != null && managed.service.isStreaming)) {
      return;
    }
    await _releaseDriveLeaseForId(sessionId);
  }

  /// Picks the persisted session to resume at boot, or null to mint a fresh
  /// one. The newest session wins when it was created today (local time) —
  /// a relaunched app continues the day's chat. Older sessions are reused
  /// only while still empty (no user messages), so every relaunch of an
  /// untouched app does not pile up another empty session file.
  ///
  /// Issue #199: the boot FULL open is gone — the user-message scan runs
  /// over a windowed open (newest chunk only), and an oversized file is
  /// refused without reading it at all. Decision semantics are unchanged.
  ///
  /// [cachedSessionList] avoids a redundant `_repo.list()` call when the
  /// boot path already fetched the list.
  Future<SessionMetadata?> findReusableSession({
    List<SessionMetadata>? cachedSessionList,
  }) async {
    final all = await _listPersistedSessions(cachedSessionList);
    if (all == null || all.isEmpty) return null;
    return _resumableNewestSession(all.first);
  }

  /// The persisted sessions, newest first — the caller's cached list
  /// when provided (a redundant merged-root list walks every session
  /// directory); null when storage itself fails (boot must not die on
  /// it: create fresh).
  Future<List<SessionMetadata>?> _listPersistedSessions(
    List<SessionMetadata>? cachedSessionList,
  ) async {
    if (cachedSessionList != null) return cachedSessionList;
    try {
      return await _listAcrossRoots();
    } on Object {
      // Storage-level failure — boot must not die on it; create fresh.
      return null;
    }
  }

  /// The newest-session reuse rule: resume outright when it was created
  /// today (local time — a relaunched app continues the day's chat);
  /// otherwise reuse only while still EMPTY (no user messages), so
  /// every relaunch of an untouched app does not pile up another empty
  /// session file. Null = do not resume.
  Future<SessionMetadata?> _resumableNewestSession(
    SessionMetadata newest,
  ) async {
    if (_isToday(newest.createdAt.toLocal())) return newest;
    if (_tooLarge(newest)) return null;
    if (await _sessionHasUserMessages(newest)) return null;
    return newest;
  }

  /// Whether [createdAt] falls on today (local time).
  bool _isToday(DateTime createdAt) {
    final now = DateTime.now();
    return createdAt.year == now.year &&
        createdAt.month == now.month &&
        createdAt.day == now.day;
  }

  /// Whether [newest] carries any user message: the scan runs over a
  /// windowed open (newest chunk only — issue #199, the boot FULL open
  /// is gone); a failed windowed open (corrupt tail, IO hiccup) falls
  /// back to the legacy full open, matching loadSession's compatibility
  /// path; an UNREADABLE file is treated as non-empty (do not resume).
  Future<bool> _sessionHasUserMessages(SessionMetadata newest) async {
    try {
      return await _hasUserMessages(
        (await _repo.open(newest, windowed: true)).getStorage(),
      );
    } on Object {
      try {
        return await _hasUserMessages((await _repo.open(newest)).getStorage());
      } on Object {
        // Unreadable session file — do not resume it.
        return true;
      }
    }
  }

  /// Whether any record in [storage] projects a user message.
  Future<bool> _hasUserMessages(SessionStorage storage) async {
    final records = await storage.findEntries('message');
    return records.any((r) => r is MessageRecord && r.message is UserMessage);
  }

  /// Boot entry point: resumes the session picked by [findReusableSession]
  /// when there is one, otherwise creates a fresh session.
  Future<FlutterManagedSession> createOrResumeSession({
    required AgentConfig config,
    required Future<AgentService> Function() createFactory,
    required FutureOr<AgentService> Function() openFactory,
  }) async {
    final lastActiveId = await _readLastActiveId();
    List<SessionMetadata>? cachedList;
    if (lastActiveId != null) {
      try {
        cachedList = await _listAcrossRoots();
        final metadata = cachedList
            .where((m) => m.id == lastActiveId)
            .firstOrNull;
        if (metadata != null) {
          debugPrint(
            '[fah][sessions] boot: resuming last active '
            '$lastActiveId (${cachedList.length} persisted)',
          );
          final opened = await _tryOpenBootCandidate(
            metadata,
            config: config,
            openFactory: openFactory,
          );
          if (opened != null) return opened;
        } else {
          debugPrint(
            '[fah][sessions] boot: last active $lastActiveId is gone '
            '(${cachedList.length} persisted) — picking reusable',
          );
        }
      } on Object catch (error) {
        debugPrint(
          '[fah][sessions] boot: last active $lastActiveId failed to '
          'list ($error) — picking reusable',
        );
      }
    } else {
      debugPrint(
        '[fah][sessions] boot: no last-active marker — picking reusable',
      );
    }
    final reusable = await findReusableSession(cachedSessionList: cachedList);
    return _openReusableOrFresh(
      reusable,
      cachedList: cachedList,
      config: config,
      createFactory: createFactory,
      openFactory: openFactory,
    );
  }

  Future<FlutterManagedSession> _openReusableOrFresh(
    SessionMetadata? reusable, {
    required List<SessionMetadata>? cachedList,
    required AgentConfig config,
    required Future<AgentService> Function() createFactory,
    required FutureOr<AgentService> Function() openFactory,
  }) async {
    if (reusable != null) {
      if (!_tooLarge(reusable)) {
        debugPrint(
          '[fah][sessions] boot: reusable pick ${reusable.id} '
          '(created ${reusable.createdAt.toLocal()})',
        );
        final opened = await _tryOpenBootCandidate(
          reusable,
          config: config,
          openFactory: openFactory,
        );
        if (opened != null) return opened;
      } else {
        debugPrint(
          '[fah][sessions] boot: reusable pick ${reusable.id} is '
          '${reusable.sizeBytes} bytes — over the load budget, creating '
          'a fresh session',
        );
      }
    } else {
      final late = await _openLateCloudSession(
        config: config,
        openFactory: openFactory,
      );
      if (late != null) return late;
    }
    debugPrint(
      '[fah][sessions] boot: no reusable session '
      '(${cachedList?.length ?? 'n/a'} persisted) — creating fresh',
    );
    return createSession(config: config, serviceFactory: createFactory);
  }

  Future<FlutterManagedSession?> _openLateCloudSession({
    required AgentConfig config,
    required FutureOr<AgentService> Function() openFactory,
  }) async {
    if (env is! HydratingEnv) return null;
    final metadata = await _awaitLateSessions();
    if (metadata == null) return null;
    debugPrint(
      '[fah][sessions] boot: cloud sessions arrived — resuming '
      '${metadata.id} instead of creating fresh',
    );
    return _tryOpenBootCandidate(
      metadata,
      config: config,
      openFactory: openFactory,
    );
  }

  Future<FlutterManagedSession?> _tryOpenBootCandidate(
    SessionMetadata metadata, {
    required AgentConfig config,
    required FutureOr<AgentService> Function() openFactory,
  }) async {
    try {
      return await openSession(
        metadata,
        config: config,
        serviceFactory: openFactory,
      );
    } on Object catch (error) {
      debugPrint(
        '[fah][sessions] boot: pick ${metadata.id} failed to load '
        '($error) — creating a fresh session',
      );
      return null;
    }
  }

  @visibleForTesting
  Future<SessionMetadata?> debugAwaitLateSessions({
    Duration initialTimeout = const Duration(milliseconds: 6500),
    Duration pollInterval = const Duration(milliseconds: 700),
    Duration pollWindow = const Duration(seconds: 2),
  }) => _awaitLateSessions(
    initialTimeout: initialTimeout,
    pollInterval: pollInterval,
    pollWindow: pollWindow,
  );

  /// Waits for the first settled pull, then polls inside the remaining
  /// two-second budget. The production cap is 8.5 seconds, below the 10s
  /// boot watchdog; tests inject shorter durations without changing it.
  Future<SessionMetadata?> _awaitLateSessions({
    Duration initialTimeout = const Duration(milliseconds: 6500),
    Duration pollInterval = const Duration(milliseconds: 700),
    Duration pollWindow = const Duration(seconds: 2),
  }) async {
    try {
      await (_driveSettled ?? _firstRemoteContent.future).timeout(
        initialTimeout,
      );
    } on Object {
      // A mount that never answers must not wedge the boot.
    }
    final deadline = DateTime.now().add(pollWindow);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(pollInterval);
      List<SessionMetadata> list;
      try {
        list = await _listAcrossRoots();
      } on Object {
        continue;
      }
      if (list.isEmpty) continue;
      final reusable = await findReusableSession(cachedSessionList: list);
      if (reusable != null && !_tooLarge(reusable)) return reusable;
    }
    return null;
  }

  /// Switches the active session without aborting its run. The returned
  /// future settles after ownership handoff and inactive idle-lease release;
  /// background streaming sessions deliberately do not delay it.
  Future<void> switchTo(String sessionId) async {
    final managed = _sessions[sessionId];
    if (managed == null) return;
    // Even selecting the already-active id is new intent: it must cancel the
    // activation rights of opens started before that click.
    final selection = ++_selectionGeneration;
    await _finishOpenSession(managed, selection);
  }

  /// Closes a session: aborts its run (if any), removes it from the manager,
  /// and optionally deletes the session file.
  ///
  /// When the active session is closed, the most recently created remaining
  /// Claims the ownership lease for a DRIVE-open of [metadata] (#428).
  /// A live lease throws [SessionDrivenElsewhereException] internally —
  /// the loader opens the ordinary chat in input-forwarding mode. Free or
  /// expired: acquired (a dead owner is only noted in the sidecar
  /// history). Since #2138 every branch logs what fired (AC1), a
  /// publish/verify failure on an enforceable backend throws
  /// [LeaseRefusedException] (never a second writer), and a null store —
  /// possible only on web or a test-only construction now that every
  /// bootstrap wires [defaultLeaseStore] — proceeds but LOUDLY.
  bool get _isPerTurnDriveLease => leaseStore is DriveSessionLeaseStore;

  /// Inspects the web drive lease without claiming it: a live foreign owner
  /// (another tab/device currently running a turn) means this opener is a
  /// viewer; an idle session has no claim at all under the per-turn model.
  Future<SessionLease?> _liveForeignDriveLease(SessionMetadata metadata) async {
    final store = leaseStore;
    if (store is! DriveSessionLeaseStore) return null;
    final path = store.sidecarPath(metadata.path);
    final found = await store.inspect(path);
    final lease = found.lease;
    debugPrint(
      '[fah][lease] ${metadata.id}: inspect state=${found.state.name} '
      'owner=${lease == null ? 'none' : '${lease.host}/${lease.pid}/${lease.bootId}/${lease.heartbeatAt}'} '
      'self=$_leaseBootId',
    );
    if (found.state != LeaseState.live || lease == null) return null;
    if (lease.bootId == _leaseBootId) return null;
    return lease;
  }

  Future<_LeaseDriveOutcome> _acquireDriveLease(
    SessionMetadata metadata,
  ) async {
    final store = leaseStore;
    _leaseMetadata[metadata.id] = metadata;
    if (store == null) {
      // #2138 (hole-1): enforcement is ABSENT here. Web = by design (E5);
      // anything else = a construction bug — never silent again.
      debugPrint(
        '[fah][lease] ${metadata.id}: no lease store wired — driving '
        'WITHOUT ownership enforcement'
        '${kIsWeb ? ' (web: no atomic publish, E5)' : ' (CONSTRUCTION BUG)'}',
      );
      return _LeaseDriveOutcome.unenforced;
    }
    if (_heldLeasePaths.containsKey(metadata.id)) {
      return _LeaseDriveOutcome.acquired;
    }
    final result = await _requestDriveLease(metadata, store);
    if (result == null) return _LeaseDriveOutcome.invalidated;
    switch (result) {
      case LeaseAcquired():
        debugPrint('[fah][lease] ${metadata.id}: acquired');
        _leaseRetryTimers.remove(metadata.id)?.cancel();
        return _LeaseDriveOutcome.acquired;
      case LeaseBlocked(:final lease):
        debugPrint(
          '[fah][lease] ${metadata.id}: blocked — live owner '
          '${leaseOwnerLabel(lease.host)} (pid ${lease.pid})',
        );
        throw SessionDrivenElsewhereException(lease);
      case LeaseUnenforced():
        debugPrint(
          '[fah][lease] ${metadata.id}: unenforced — no atomic publish '
          'backend (E5); driving without enforcement',
        );
        // The drive registration lands AFTER boot, so a session resumed at
        // start-up would never take its claim. Retry in the background
        // until the claim is taken (or a foreign claim blocks it).
        _scheduleDriveLeaseRetry(metadata);
        return _LeaseDriveOutcome.unenforced;
      case LeaseRefused(:final reason):
        debugPrint(
          '[fah][lease] ${metadata.id}: REFUSED — lease store cannot '
          'prove the session is free (${reason.name})',
        );
        throw LeaseRefusedException(reason);
    }
  }

  /// Single-flight network half of acquisition. A successful result is
  /// installed exactly once, before any caller resumes; a close/dispose which
  /// landed while the request was away instead awaits its release. This makes
  /// a late retry harmless even when a new activation is already queued.
  Future<LeaseAcquire?> _requestDriveLease(
    SessionMetadata metadata,
    SessionLeaseStore store,
  ) {
    final pending = _leaseAcquisitions[metadata.id];
    if (pending != null) return pending;
    final request = _performDriveLeaseRequest(metadata, store);
    _leaseAcquisitions[metadata.id] = request;
    return request.whenComplete(() {
      if (identical(_leaseAcquisitions[metadata.id], request)) {
        _leaseAcquisitions.remove(metadata.id);
      }
    });
  }

  Future<LeaseAcquire?> _performDriveLeaseRequest(
    SessionMetadata metadata,
    SessionLeaseStore store,
  ) async {
    final previousRelease = _leaseReleases[metadata.id];
    if (previousRelease != null) {
      try {
        await previousRelease;
      } on Object {
        // Atomic acquire below remains the ownership authority.
      }
    }
    if (_leaseRetryDisposed || _retiredSessions.contains(metadata.id)) {
      return null;
    }
    final generation = _leaseGeneration(metadata.id);
    await _releasePreviousSingleProcessLease(store, metadata);
    if (_leaseRetryDisposed ||
        _retiredSessions.contains(metadata.id) ||
        generation != _leaseGeneration(metadata.id)) {
      return null;
    }
    final result = await store.acquire(
      sessionFilePath: metadata.path,
      sessionId: metadata.id,
      host: 'app',
      bootId: _leaseBootId,
      pid: appHostPid(),
    );
    if (result is! LeaseAcquired) return result;
    final path = store.sidecarPath(metadata.path);
    if (_leaseRetryDisposed ||
        _retiredSessions.contains(metadata.id) ||
        generation != _leaseGeneration(metadata.id)) {
      await store.release(path, _leaseBootId);
      return null;
    }
    _heldLeasePaths[metadata.id] = path;
    _startLeaseHeartbeat();
    return result;
  }

  /// Releases only a previous single-process app's lease. Live CLI leases
  /// and other hosts remain strictly non-takeover ownership boundaries.
  Future<void> _releasePreviousSingleProcessLease(
    SessionLeaseStore store,
    SessionMetadata metadata,
  ) async {
    if (!singleProcessAppHost()) return;
    // iOS/Android have one primary app process. A different app bootId
    // therefore belongs to the previous, now-dead process: its fresh
    // heartbeat must not force a cold start into a fresh session.
    final path = store.sidecarPath(metadata.path);
    final found = await store.inspect(path);
    final previous = found.lease;
    if (found.state != LeaseState.live ||
        previous == null ||
        previous.host != 'app' ||
        previous.bootId == _leaseBootId) {
      return;
    }
    debugPrint(
      '[fah][lease] ${metadata.id}: replacing previous '
      'single-process app lease',
    );
    await store.release(path, previous.bootId);
  }

  /// Background retries for a session whose claim could not be taken yet.
  /// Each session has an independent retry timer and claim slot. A one-shot
  /// timer is armed only after the previous acquire finishes, so slow network
  /// calls cannot pile up every two seconds.
  void _scheduleDriveLeaseRetry(SessionMetadata metadata) {
    if (leaseStore is! DriveSessionLeaseStore || _leaseRetryDisposed) return;
    _stopDriveLeaseRetry(metadata.id);
    _leaseRetryAttempts[metadata.id] = 0;
    _scheduleNextDriveLeaseRetry(metadata, _leaseRetryInitialDelay);
  }

  @visibleForTesting
  Future<SessionLease?> debugLiveForeignDriveLease(SessionMetadata metadata) =>
      _liveForeignDriveLease(metadata);

  @visibleForTesting
  Future<void> debugOnDriveLeaseLost(String sessionId, SessionLease? lease) =>
      _onDriveLeaseLost(sessionId, lease);

  @visibleForTesting
  void debugScheduleDriveLeaseRetry(SessionMetadata metadata) =>
      _scheduleDriveLeaseRetry(metadata);

  Duration _driveLeaseRetryDelayAfter(int attempts) {
    final delay = _leaseRetryInitialDelay * (1 << attempts);
    return delay >= _leaseRetryMaxDelay ? _leaseRetryMaxDelay : delay;
  }

  void _scheduleNextDriveLeaseRetry(SessionMetadata metadata, Duration delay) {
    if (leaseStore is! DriveSessionLeaseStore ||
        _leaseRetryDisposed ||
        !_leaseRetryAttempts.containsKey(metadata.id) ||
        _heldLeasePaths.containsKey(metadata.id)) {
      return;
    }
    _leaseRetryTimers.remove(metadata.id)?.cancel();
    _leaseRetryTimers[metadata.id] = Timer(delay, () {
      _leaseRetryTimers.remove(metadata.id);
      if (_leaseRetryInFlight.contains(metadata.id)) {
        // A manual tick or a restarted schedule may still be running. Defer
        // this timer rather than overlapping it or losing the retry chain.
        _scheduleNextDriveLeaseRetry(metadata, delay);
        return;
      }
      unawaited(debugDriveLeaseRetry(metadata));
    });
  }

  /// One bounded retry tick, public only as a deterministic test seam.
  @visibleForTesting
  Future<void> debugDriveLeaseRetry(SessionMetadata metadata) async {
    final store = leaseStore;
    if (_leaseRetryDisposed || _leaseRetryInFlight.contains(metadata.id)) {
      return;
    }
    final attempts = (_leaseRetryAttempts[metadata.id] ?? 0) + 1;
    _leaseRetryAttempts[metadata.id] = attempts;
    if (_driveLeaseRetryExhausted(metadata.id, attempts, store)) {
      _stopDriveLeaseRetry(metadata.id);
      return;
    }
    _leaseRetryInFlight.add(metadata.id);
    try {
      _leaseMetadata[metadata.id] = metadata;
      final result = await _requestDriveLease(metadata, store!);
      if (_driveLeaseRetryResultStale(result, metadata.id, attempts)) {
        // The single-flight request has already discarded a late claim when
        // close/dispose invalidated it. A merely restarted schedule may share
        // its valid claim with activation and must not release that claim.
        return;
      }
      await _applyDriveLeaseRetryResult(metadata, result!);
      if (result is LeaseUnenforced) {
        _scheduleNextDriveLeaseRetry(
          metadata,
          _driveLeaseRetryDelayAfter(attempts),
        );
      }
    } on Object {
      // Keep retrying until the budget runs out, unless stopped meanwhile.
      if (!_leaseRetryDisposed &&
          _leaseRetryAttempts[metadata.id] == attempts) {
        _scheduleNextDriveLeaseRetry(
          metadata,
          _driveLeaseRetryDelayAfter(attempts),
        );
      }
    } finally {
      _leaseRetryInFlight.remove(metadata.id);
    }
  }

  bool _driveLeaseRetryExhausted(
    String sessionId,
    int attempts,
    SessionLeaseStore? store,
  ) =>
      attempts > _leaseRetryMaxAttempts ||
      _heldLeasePaths.containsKey(sessionId) ||
      store == null;

  bool _driveLeaseRetryResultStale(
    LeaseAcquire? result,
    String sessionId,
    int attempts,
  ) =>
      result == null ||
      _leaseRetryDisposed ||
      _leaseRetryAttempts[sessionId] != attempts;

  Future<void> _applyDriveLeaseRetryResult(
    SessionMetadata metadata,
    LeaseAcquire result,
  ) async {
    switch (result) {
      case LeaseAcquired():
        await _applyAcquiredLeaseRetry(metadata);
      case LeaseBlocked(:final lease):
        await _applyBlockedLeaseRetry(metadata, lease);
      case LeaseUnenforced():
        break;
      case LeaseRefused(:final reason):
        debugPrint(
          '[fah][lease] ${metadata.id}: retry refused (${reason.name})',
        );
        _stopDriveLeaseRetry(metadata.id);
    }
  }

  Future<void> _applyAcquiredLeaseRetry(SessionMetadata metadata) async {
    _stopDriveLeaseRetry(metadata.id);
    final managed = _sessions[metadata.id];
    if (managed != null && !_leaseEligible(metadata.id)) {
      await _releaseDriveLeaseForId(metadata.id);
      return;
    }
    if (managed != null && managed.service.isRunningAgentAttached) {
      await managed.service.reloadAsSessionWriter(metadata);
      if (!_leaseEligible(metadata.id)) {
        await _releaseDriveLeaseForId(metadata.id);
        return;
      }
    }
    debugPrint(
      '[fah][lease] ${metadata.id}: acquired on retry — viewer=${managed?.service.isRunningAgentAttached ?? false}',
    );
  }

  Future<void> _applyBlockedLeaseRetry(
    SessionMetadata metadata,
    SessionLease lease,
  ) async {
    debugPrint(
      '[fah][lease] ${metadata.id}: blocked on retry — owner '
      '${lease.host}/${lease.pid}/${lease.bootId}/${lease.heartbeatAt} '
      'active=${_activeId == metadata.id} managed=${_sessions.containsKey(metadata.id)}',
    );
    final managed = _sessions[metadata.id];
    final active = managed != null && _activeId == metadata.id;
    if (active && !managed.service.isRunningAgentAttached) {
      await _attachLoadedSession(managed.service, metadata, lease);
    }
    // A viewer must keep watching ownership: when the foreign owner
    // dies (its heartbeat stops), the claim goes stale and THIS client
    // can take over instead of staying a read-only viewer forever.
    // Pending forwarded input from the viewer lane is then consumed
    // by the inbox watcher after reloadAsSessionWriter.
    if (active) {
      _scheduleNextDriveLeaseRetry(metadata, const Duration(seconds: 15));
    } else {
      _stopDriveLeaseRetry(metadata.id);
    }
  }

  void _stopDriveLeaseRetry(String sessionId) {
    _leaseRetryTimers.remove(sessionId)?.cancel();
    _leaseRetryAttempts.remove(sessionId);
  }

  void _startLeaseHeartbeat() {
    if (_leaseTimer != null || _heldLeasePaths.isEmpty) return;
    final store = leaseStore;
    if (store == null) return;
    _leaseTimer = Timer.periodic(sessionLeaseHeartbeatInterval(store), (_) {
      final currentStore = leaseStore;
      if (currentStore == null || _leaseRetryDisposed) return;
      for (final entry in Map<String, String>.of(_heldLeasePaths).entries) {
        // Loaded-but-inactive idle sessions and stale provisional opens no
        // longer receive liveness. Only the active session and real
        // background streams may keep ownership alive.
        if (!_leaseEligible(entry.key)) continue;
        unawaited(
          currentStore.heartbeat(entry.value, _leaseBootId).then((beat) {
            if (beat is LeaseBeatLost) {
              unawaited(_onDriveLeaseLost(entry.key, beat.lease));
            }
          }, onError: (Object _) {}),
        );
      }
    });
  }

  /// Demotes a tab whose claim was replaced (another tab/device took over
  /// while this one was hidden/throttled): drop the local ownership and
  /// become a viewer (or retry when the claim vanished).
  Future<void> _onDriveLeaseLost(String sessionId, SessionLease? lease) async {
    if (!_heldLeasePaths.containsKey(sessionId)) return;
    final metadata = _leaseMetadata[sessionId];
    await _releaseDriveLeaseForId(sessionId);
    if (metadata == null || _leaseRetryDisposed) return;
    if (lease != null) {
      final managed = _sessions[sessionId];
      if (managed != null) {
        await _attachLoadedSession(managed.service, metadata, lease);
      }
    } else {
      _scheduleDriveLeaseRetry(metadata);
    }
  }

  /// Releases one run's lease without touching any other active session.
  Future<void> _releaseDriveLeaseForId(String sessionId) async {
    _leaseGenerations[sessionId] = _leaseGeneration(sessionId) + 1;
    _stopDriveLeaseRetry(sessionId);
    final path = _heldLeasePaths.remove(sessionId);
    if (_heldLeasePaths.isEmpty) {
      _leaseTimer?.cancel();
      _leaseTimer = null;
    }
    final store = leaseStore;
    if (path == null || store == null) return;
    final release = store.release(path, _leaseBootId);
    _leaseReleases[sessionId] = release;
    try {
      await release;
    } finally {
      if (identical(_leaseReleases[sessionId], release)) {
        _leaseReleases.remove(sessionId);
      }
    }
  }

  void _releaseAllDriveLeases() {
    for (final timer in _leaseRetryTimers.values) {
      timer.cancel();
    }
    _leaseRetryTimers.clear();
    _leaseRetryAttempts.clear();
    _leaseTimer?.cancel();
    _leaseTimer = null;
    final ids = <String>{..._heldLeasePaths.keys, ..._leaseAcquisitions.keys};
    for (final id in ids) {
      unawaited(_releaseDriveLeaseForId(id));
    }
  }

  /// Walks away from the manager: releases the held drive lease and
  /// cancels the heartbeat — a lease (and its 5s periodic timer) must
  /// never outlive the manager that holds it (#2138: the boot/test
  /// teardown path, where no closeSession ever runs).
  @override
  void dispose() {
    _leaseRetryDisposed = true;
    for (final id in List<String>.of(_streamingBoundaryListeners.keys)) {
      _unwatchStreamingBoundary(id);
    }
    _externalContentSub?.cancel();
    _releaseAllDriveLeases();
    _leaseMetadata.clear();
    super.dispose();
  }

  /// Closes a session: aborts its run (if any), removes it from the manager,
  /// and optionally deletes the session file. When the active session
  /// closes, its replacement is the first REMAINING LOADED session in fresh
  /// persisted-listing order (never map insertion order), and the active
  /// slot is claimed before the ownership handoff awaits the network.
  Future<void> closeSession(String sessionId, {bool deleteFile = false}) async {
    final wasActive = _activeId == sessionId;
    final selectionAtClose = _selectionGeneration;
    _retiredSessions.add(sessionId);
    _leaseMetadata.remove(sessionId);
    _sawStreaming.remove(sessionId);
    _unwatchStreamingBoundary(sessionId);
    final managed = _sessions.remove(sessionId);
    if (managed == null) {
      await _retireProvisionalClose(sessionId);
      return;
    }
    managed.service.abort();
    // No other owner may acquire until our aborted run's final persist has
    // drained; releasing first would reopen the two-writer window.
    await managed.service.waitForIdle();
    await _releaseDriveLeaseForId(sessionId);
    final freshRows = await _closeSessionStorage(
      sessionId,
      managed,
      deleteFile,
    );
    if (wasActive &&
        _activeId == sessionId &&
        selectionAtClose == _selectionGeneration) {
      if (await _activateCloseFallback(freshRows)) return;
    }
    notifyListeners();
    await _reconcileInactiveLeases();
  }

  Future<List<SessionMetadata>?> _closeSessionStorage(
    String sessionId,
    FlutterManagedSession managed,
    bool deleteFile,
  ) async {
    List<SessionMetadata>? freshRows;
    if (deleteFile) {
      // Issue #2053 AC5: the listing cache is stale the moment the file
      // goes — the next load() must re-list, not share a pre-delete pass.
      invalidateListing();
      _sessionNameCache.remove(sessionId);
      // Resolve across ALL roots (issue #863 review): the session file may
      // live in a shared/App-Group root the single-root `_repo.list()`
      // misses — that miss read as "already gone" while the file survived.
      final metadata = (await _listAcrossRoots())
          .where((m) => m.id == sessionId)
          .firstOrNull;
      // A session deleted from another surface (or a file cleaned up
      // under us) must not crash the close — the manager forgets it
      // either way.
      if (metadata != null) {
        try {
          await _repo.delete(metadata, actor: 'app:close');
        } on Object catch (error) {
          debugPrint(
            '[fah][sessions] delete: id=$sessionId outcome=failed ($error)',
          );
          // Same contract as the not-found branch: a failed delete still
          // resyncs hosts before the error surfaces.
          notifyListeners();
          rethrow;
        }
      }
      // Verify with the SAME authority the delete acted on (issue #863
      // review): hosted rows live in the service worker's storage — a
      // stale local listing must never read as success. Pinned to THIS
      // session's service: the slot is already removed, so `active` is
      // unreliable here.
      final List<SessionMetadata> survivingRows;
      try {
        survivingRows = await _deleteAuthority(managed.service);
      } on Object catch (error) {
        // An unreachable listing can NEVER read as "gone" (review round
        // 2): fail the delete by name instead of assuming success.
        debugPrint(
          '[fah][sessions] delete: id=$sessionId outcome=failed '
          '(session store unreachable during verify: $error)',
        );
        notifyListeners();
        throw SessionDeleteException(
          sessionId,
          reason:
              'the session store could not be reached to verify '
              'the delete',
        );
      }
      freshRows = survivingRows;
      if (survivingRows.any((m) => m.id == sessionId)) {
        const failure = 'still in the session store after the delete';
        debugPrint(
          '[fah][sessions] delete: id=$sessionId outcome=failed ($failure)',
        );
        notifyListeners();
        throw SessionDeleteException(sessionId, reason: failure);
      }
      debugPrint(
        metadata != null
            ? '[fah][sessions] delete: id=$sessionId outcome=ok (closed '
                  'live session, file removed)'
            : '[fah][sessions] delete: id=$sessionId outcome=ok (no file '
                  'left to delete — already gone)',
      );
    } else {
      // A session nobody wrote to leaves no file behind.
      await managed.service.deleteSessionIfEmpty();
    }
    return freshRows;
  }

  Future<void> _retireProvisionalClose(String sessionId) async {
    // Also retires a provisional disk open/retry which has not installed a
    // slot yet. Its late acquisition observes the generation and releases.
    await _releaseDriveLeaseForId(sessionId);
  }

  Future<bool> _activateCloseFallback(List<SessionMetadata>? freshRows) async {
    final selection = ++_selectionGeneration;
    final fallback = _pickLoadedFallback(freshRows);
    if (fallback != null) {
      // Claim the selection BEFORE the lease handoff await: the content
      // area and sidebar highlight must both point at the replacement
      // row, never at the deleted chat, while ownership settles.
      _activeId = fallback.id;
      _rememberActive(fallback.id);
      notifyListeners();
      await _finishOpenSession(fallback, selection);
      return true;
    }
    _activeId = null;
    _rememberActive(null);
    return false;
  }

  /// The listing authority a delete verifies against (issue #863 review):
  /// hosted surfaces (extension panel / relay shell) keep the session
  /// files in the service worker's storage, so only the host service's
  /// listing can tell whether a delete really happened; local surfaces use
  /// the merged roots listing.
  ///
  /// [service] pins the authority to a specific session's service — during
  /// [closeSession] the manager slot is already removed, so [active] cannot
  /// be consulted there.
  ///
  /// This call NEVER swallows host errors (review round 2): unlike
  /// [_listViaHostService], a broken host listing throws — during a delete
  /// verification an empty result must mean "gone", never "listing
  /// unreachable, assume fine".
  Future<List<SessionMetadata>> _deleteAuthority([
    AgentService? service,
  ]) async {
    final target = service ?? active?.service;
    if (_isHostedListing(target)) return target!.listSessions();
    return _listAcrossRoots();
  }

  /// Whether the ACTIVE service is a hosted relay (extension panel / relay
  /// shell): the sidebar's persisted rows come from the host service's
  /// storage, which this surface has no delete path into — the UI gates
  /// the Delete affordance instead of offering a permanent dead-end
  /// (issue #863 review round 2).
  bool get isHostedListing => _isHostedListing(active?.service);

  /// Deletes a session outright: a live one is closed (aborting any run)
  /// with its file removed; a persisted-only one is resolved fresh from
  /// the session store and deleted — the freshly listed row is what gets
  /// removed (a stale caller path must not strand a deletable session,
  /// review round 4). A caller-supplied [metadata] is accepted for
  /// logging/back-compat only; it never selects the deleted path. Powers
  /// the sidebar tile menu.
  ///
  /// Issue #863: no silent outcomes. An id that resolves neither live nor
  /// in any delete authority's listing throws [SessionDeleteException]
  /// (and notifies so hosts rebuild the list from the source of truth), a
  /// successful delete is verified against a FRESH listing of that same
  /// authority, and every attempt logs `[fah][sessions] delete` with the
  /// id + outcome.
  ///
  /// The authority is keyed off ROW ORIGIN, not the active slot (review
  /// round 2, mixed mode #327): a row the local store knows is a local
  /// delete even when the active slot is a hosted relay; only a row the
  /// local store doesn't know falls through to the host service's listing.
  Future<void> deleteSession(String id, {SessionMetadata? metadata}) async {
    debugPrint(
      '[fah][sessions] delete: id=$id outcome=attempt '
      '(live=${_sessions.containsKey(id)}, '
      'persisted=${metadata != null ? 'caller-supplied' : 'resolve'}, '
      'hosted=$isHostedListing)',
    );
    if (_sessions.containsKey(id)) {
      await closeSession(id, deleteFile: true); // notifies on completion
      return;
    }

    // Row origin: local store first, and the FRESH row is the only thing
    // this branch deletes. A hosted row passed by a caller has a synthetic
    // path the local repo cannot touch — an id the local store doesn't
    // confirm falls through to the host authority below. And when it IS
    // confirmed, the freshly listed row wins over the caller's cached
    // metadata: a stale cached path (#426's relink moves files) would
    // journal `missing` on a dead path while the fresh-listing verify
    // still finds the id at its real one, failing a deletable delete.
    // Issue #2053 AC5: delete invalidates — both the in-flight listing
    // and the learned name (a re-list after this must not share a pass
    // that still contains the victim).
    invalidateListing();
    _sessionNameCache.remove(id);
    final localRows = await _listAcrossRoots();
    final SessionMetadata? resolved = localRows
        .where((m) => m.id == id)
        .firstOrNull;
    if (resolved != null) {
      try {
        await _repo.delete(resolved, actor: 'app:sidebar');
      } on Object catch (error) {
        debugPrint('[fah][sessions] delete: id=$id outcome=failed ($error)');
        notifyListeners();
        rethrow;
      }
      // Verify against a FRESH local listing (issue #863 AC1/AC3), not
      // the caller's cached rows.
      if ((await _listAcrossRoots()).any((m) => m.id == id)) {
        const failure = 'still in the session store after the delete';
        debugPrint('[fah][sessions] delete: id=$id outcome=failed ($failure)');
        notifyListeners();
        throw SessionDeleteException(id, reason: failure);
      }
      debugPrint('[fah][sessions] delete: id=$id outcome=ok');
      invalidateListing();
      notifyListeners();
      return;
    }

    // Unknown locally: the host service is the only remaining authority.
    final hosted = active?.service;
    if (_isHostedListing(hosted)) {
      final List<SessionMetadata> hostRows;
      try {
        // No swallowing during a delete (review round 2): a broken host
        // listing must fail the delete, never read as "already gone".
        hostRows = await _deleteAuthority(hosted);
      } on Object catch (error) {
        debugPrint(
          '[fah][sessions] delete: id=$id outcome=failed '
          '(session store unreachable during verify: $error)',
        );
        notifyListeners();
        throw SessionDeleteException(
          id,
          reason:
              'the session store could not be reached to verify '
              'the delete',
        );
      }
      if (hostRows.where((m) => m.id == id).isEmpty) {
        debugPrint(
          '[fah][sessions] delete: id=$id outcome=not-found '
          '(not live, not in the local store or the host listing — '
          'surfacing instead of silently keeping the row)',
        );
        notifyListeners();
        throw SessionDeleteException(id);
      }
      // A hosted row has no delete path from this surface: the files
      // live in the service worker's storage. The UI gates the menu
      // entry; direct callers get the named failure instead of a
      // dead-end no-op.
      const failure =
          'lives in the host service storage — not deletable from '
          'this surface';
      debugPrint('[fah][sessions] delete: id=$id outcome=failed ($failure)');
      notifyListeners();
      throw SessionDeleteException(id, reason: failure);
    }

    debugPrint(
      '[fah][sessions] delete: id=$id outcome=not-found '
      '(not live, not in the local store, no host service — surfacing '
      'instead of silently keeping the row)',
    );
    notifyListeners();
    throw SessionDeleteException(id);
  }

  /// Archives a session (gh-2864): appends one `session_archived` record
  /// to the session JSONL — metadata only, the file and its transcript
  /// stay put — and drops the live slot WITHOUT deleting the file, so
  /// the close fallback activates the next non-archived session (the
  /// fresh listing already excludes the just-archived row) and the row
  /// leaves every normal list. No-op-safe: archiving an archived
  /// session appends nothing. Throws [SessionArchiveException] when the
  /// id resolves to nothing; hosted listings have no write path here
  /// (the UI gates the menu entry, the same rule as delete).
  Future<void> archiveSession(String id, {SessionMetadata? metadata}) async {
    debugPrint(
      '[fah][sessions] archive: id=$id outcome=attempt '
      '(live=${_sessions.containsKey(id)}, hosted=$isHostedListing)',
    );
    if (_isHostedListing(active?.service) && !_sessions.containsKey(id)) {
      throw SessionArchiveException(
        id,
        reason: 'lives in the host service storage — not archivable from '
            'this surface',
      );
    }
    await _setSessionArchivedFlag(id, true, metadata: metadata);
    // Drop the live slot AFTER the record landed: the close fallback's
    // fresh listing then excludes this session and activates the next
    // non-archived one (E1) — the shell is never stranded on an
    // archived session, and the file itself is never touched.
    if (_sessions.containsKey(id)) {
      await closeSession(id, deleteFile: false);
    } else {
      invalidateListing();
      notifyListeners();
    }
    debugPrint('[fah][sessions] archive: id=$id outcome=ok');
  }

  /// Restores a session (gh-2864): appends `archived: false` — the
  /// newest record wins, so the session returns to every normal list
  /// after the next listing. The active session is unchanged. An active
  /// (already-restored) session is a no-op.
  Future<void> restoreSession(String id, {SessionMetadata? metadata}) async {
    debugPrint('[fah][sessions] restore: id=$id outcome=attempt');
    await _setSessionArchivedFlag(id, false, metadata: metadata);
    invalidateListing();
    notifyListeners();
    debugPrint('[fah][sessions] restore: id=$id outcome=ok');
  }

  /// Appends the `session_archived` record after resolving [id] the way
  /// [deleteSession] does (live slot or fresh local listing; the FRESH
  /// row wins over a stale caller-supplied metadata — a stale cached
  /// path must not journal the record onto a dead path).
  Future<void> _setSessionArchivedFlag(
    String id,
    bool archived, {
    SessionMetadata? metadata,
  }) async {
    final resolved = await _resolveArchiveTarget(id, metadata);
    if (resolved == null) {
      debugPrint(
        '[fah][sessions] archive-flag: id=$id outcome=not-found '
        '(surfacing instead of a silent no-op)',
      );
      notifyListeners();
      throw SessionArchiveException(id);
    }
    try {
      final session = await _repo.open(resolved, windowed: true);
      if (await session.resolveArchived() == archived) {
        return; // idempotent: already in the target state (UC-5)
      }
      await session.appendArchived(archived);
    } on Object catch (error) {
      debugPrint(
        '[fah][sessions] archive-flag: id=$id outcome=failed ($error)',
      );
      notifyListeners();
      rethrow;
    }
    // The flag flip changed the file's stats: the next listing re-probes
    // and re-partitions — but the 1s cached listing must not serve the
    // stale partition.
    invalidateListing();
  }

  /// The fresh archive-target row (gh-2864): a live slot's own file when
  /// it matches, otherwise the fresh listing of BOTH partitions — an
  /// archived session is invisible to the default listing, so restore
  /// must search `listArchived` too (a session sits in exactly one). A
  /// live session's fresh row always wins over the caller's cached
  /// metadata — the CLI may have renamed/rotated it since.
  Future<SessionMetadata?> _resolveArchiveTarget(
    String id,
    SessionMetadata? metadata,
  ) async {
    final managed = _sessions[id];
    final livePath = managed?.service.sessionFile;
    if (livePath != null && livePath.isNotEmpty) {
      final rows = [...await _listAcrossRoots(), ...await _listArchived()];
      final fresh = rows.where((m) => m.id == id).firstOrNull;
      if (fresh != null) return fresh;
      // The live file exists even when the listing has not caught up
      // (a brand-new unsaved chat): fall back to the caller-supplied
      // row when it points at the same live file.
      if (metadata?.path == livePath) return metadata;
      final info = await env.exists(livePath);
      if (info.valueOrNull == true) {
        return SessionMetadata(
          id: id,
          createdAt: DateTime.now(),
          cwd: env.cwd,
          path: livePath,
        );
      }
      return null;
    }
    final rows = [...await _listAcrossRoots(), ...await _listArchived()];
    final fresh = rows.where((m) => m.id == id).firstOrNull;
    return fresh ?? (metadata?.path.isNotEmpty == true ? metadata : null);
  }

  /// The archived-only rows across the session roots, merged across
  /// roots like the normal listing — the archive/restore resolver's and
  /// the Settings section's source.
  Future<List<SessionMetadata>> _listArchived() async {
    final roots = _sessionReadRoots();
    if (roots.length <= 1) {
      return _repo.listArchived();
    }
    return mergeSessionsAcrossRoots(
      roots: roots,
      listRoot: (root) async => root == sessionsRoot
          ? _repo.listArchived()
          : JsonlSessionRepo(fs: env, sessionsRoot: root).listArchived(),
    );
  }

  /// The archived-only rows (gh-2864) across the session roots, newest
  /// first — the Settings → Archived sessions source. Hosted listings
  /// have no local rows here (the section renders its empty/gated
  /// state); storage failures yield an empty list like the normal
  /// listing (a broken sessions dir must not break Settings).
  Future<List<SessionMetadata>> listArchivedSessions() async {
    if (_isHostedListing(active?.service)) return const [];
    try {
      return await _listArchived();
    } on Object catch (error) {
      debugPrint('[fah][sessions] list archived failed: $error');
      return const [];
    }
  }

  /// Creates a fresh session when the active one is closed and none remain.
  /// Used by the chat screen to guarantee an active session after deletion.
  Future<void> ensureActiveSession({
    required AgentConfig config,
    required Future<AgentService> Function() serviceFactory,
  }) async {
    if (active != null || _remoteFallbackSelecting) return;
    await createSession(config: config, serviceFactory: serviceFactory);
  }

  /// Persists pending messages of every session (best effort).
  Future<void> persistAll() async {
    for (final managed in _sessions.values) {
      await managed.service.waitForIdle();
    }
  }
}

/// [listed] with every id in [relinked] re-pointed at its resolved parent
/// path (issue #426) — the mapping the sidebar's tree grouping consumes.
List<SessionMetadata> relinkSubagentParents(
  List<SessionMetadata> listed,
  Map<String, String> relinked,
) {
  return [
    for (final metadata in listed)
      relinked.containsKey(metadata.id)
          ? _withParentLink(metadata, relinked[metadata.id]!)
          : metadata,
  ];
}

/// A copy of [metadata] whose header `metadata.parent` is [parent] — the
/// relink the sidebar's tree grouping consumes (issue #426). Every other
/// header field is carried over unchanged.
SessionMetadata _withParentLink(SessionMetadata metadata, String parent) {
  return SessionMetadata(
    id: metadata.id,
    createdAt: metadata.createdAt,
    cwd: metadata.cwd,
    path: metadata.path,
    lastUpdatedAt: metadata.lastUpdatedAt,
    parentSessionPath: metadata.parentSessionPath,
    sizeBytes: metadata.sizeBytes,
    metadata: {...?metadata.metadata, 'parent': parent},
  );
}
