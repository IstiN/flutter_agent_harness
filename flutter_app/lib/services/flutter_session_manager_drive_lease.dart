part of 'flutter_session_manager.dart';

extension FlutterSessionManagerDriveLease on FlutterSessionManager {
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
    _scheduleNextDriveLeaseRetry(
      metadata,
      FlutterSessionManager._leaseRetryInitialDelay,
    );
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
    final delay =
        FlutterSessionManager._leaseRetryInitialDelay * (1 << attempts);
    return delay >= FlutterSessionManager._leaseRetryMaxDelay
        ? FlutterSessionManager._leaseRetryMaxDelay
        : delay;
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
      attempts > FlutterSessionManager._leaseRetryMaxAttempts ||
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
}
