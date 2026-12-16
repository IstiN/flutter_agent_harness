part of 'fa_chat_screen.dart';

extension _FaChatScreenSync on _FaChatScreenState {
  /// Rebuilds the host-facing [FaChatMessage] of a synced custom message
  /// (the same fields [_buildCustomMessage] renders from).
  FaChatMessage _faMessageFromMetadata(Message message) {
    final metadata = message.metadata ?? const {};
    return FaChatMessage(
      role: (metadata['role'] as String?) ?? 'system',
      content: (metadata['content'] as String?) ?? '',
      toolName: metadata['toolName'] as String?,
      isError: (metadata['isError'] as bool?) ?? false,
      data: metadata['data'],
      deliveryStatus: metadata['deliveryStatus'] as FaChatDeliveryStatus?,
    );
  }

  bool _isCurrentBinding(_FaChatServiceBinding binding) =>
      mounted &&
      identical(_serviceBinding, binding) &&
      binding.generation == _serviceGeneration &&
      identical(widget.service, binding.service);

  bool _ownsDeltaSync(
    _FaChatServiceBinding binding,
    FaChatTranscriptSynchronizer sync,
  ) => _isCurrentBinding(binding) && identical(binding.deltaSync, sync);

  void _subscribeToService(FaChatService service) {
    final binding = _FaChatServiceBinding(service, ++_serviceGeneration);
    _serviceBinding = binding;
    binding.listener = () => _onServiceChanged(binding);
    service.addListener(binding.listener!);
    // gh-2668: a delta-capable host feeds the transcript incrementally;
    // the screen swaps the whole-list sync for the synchronizer.
    if (service is FaChatDeltaSource) {
      _startDeltaSync(binding);
    }
    service.scrollToMessageHandler =
        _scrollToMessage; // This screen renders approval prompts as Material dialogs; clearing the
    // handler on dispose restores the deny-by-default for headless runs.
    if (widget.features.approvals) {
      service.approvalPromptHandler = _handleApprovalPrompt;
    }
    // Same pattern for the ask tool: this screen renders the questions as a
    // modal bottom sheet; without a handler, ask calls resolve as cancelled.
    if (widget.features.askSheets) {
      service.askHandler = _handleAskQuestions;
    }
    // And for the request_secret tool: this screen renders the credential
    // prompt as a modal bottom sheet; without a handler, requests resolve as
    // declined. The service persists and activates a granted key itself.
    if (widget.features.secretRequests) {
      service.secretRequestHandler = _handleSecretRequest;
    }
    // Password asks (issue #367): masked sheet above the composer; the
    // value streams to the live process stdin, never into the composer.
    service.passwordPromptHandler = _handlePasswordPrompt;
  }

  void _unsubscribeFromService(FaChatService service) {
    final binding = _serviceBinding;
    if (binding != null && identical(binding.service, service)) {
      // Detach first: even a continuation already queued by the event
      // loop fails every subsequent mutation guard.
      _serviceBinding = null;
      _syncDebounce?.cancel();
      _syncDebounce = null;
      binding.legacySyncing = false;
      if (binding.listener != null) service.removeListener(binding.listener!);
      _stopDeltaSync(binding);
    }
    if (service.scrollToMessageHandler == _scrollToMessage) {
      service.scrollToMessageHandler = null;
    }
    if (service.approvalPromptHandler == _handleApprovalPrompt) {
      service.approvalPromptHandler = null;
    }
    if (service.askHandler == _handleAskQuestions) {
      service.askHandler = null;
    }
    if (service.secretRequestHandler == _handleSecretRequest) {
      service.secretRequestHandler = null;
    }
    if (service.passwordPromptHandler == _handlePasswordPrompt) {
      service.passwordPromptHandler = null;
    }
  }

  Future<ApprovalDecision> _handleApprovalPrompt(ApprovalRequest request) {
    if (!mounted) return Future.value(ApprovalDecision.deny);
    return showApprovalPrompt(context, request, modeController: widget.service);
  }

  Future<List<AskAnswer>?> _handleAskQuestions(List<AskQuestion> questions) {
    if (!mounted) return Future.value(null);
    return showAskSheet(context, questions);
  }

  Future<RequestSecretResult?> _handleSecretRequest(
    String name,
    String reason,
  ) {
    if (!mounted) return Future.value(null);
    return showSecretRequestSheet(context, name, reason);
  }

  Future<String?> _handlePasswordPrompt(String prompt) {
    if (!mounted) return Future.value(null);
    return showPasswordPromptSheet(context, prompt);
  }

  // ---- gh-2668 incremental delta path ----------------------------------

  /// Starts the incremental handshake for a [FaChatDeltaSource] host:
  /// subscribe FIRST (events arriving during the snapshot read queue),
  /// then read `revision` + `messages` as one consistent snapshot, then
  /// drain the queue through the synchronizer's revision gate (events
  /// with revision <= baseline are discarded idempotently, R+1.. apply
  /// in order).
  void _startDeltaSync(_FaChatServiceBinding binding) {
    // `FaChatDeltaSource` is an interface (implementable outside this
    // library), so `is` checks don't type-promote — cast explicitly.
    final service = binding.service;
    final source = service as FaChatDeltaSource;
    late final FaChatTranscriptSynchronizer sync;
    sync = FaChatTranscriptSynchronizer(
      controller: _chatController,
      loadSnapshot: () => (source.revision, service.messages),
      onDiagnostic: FaChatHost.onDeltaDiagnostic,
      // Every callback belongs to THIS binding. The controller methods
      // mutate synchronously before their Future completes, so checking
      // before invocation is the execution-time fence.
      replaceAll: (rows) async {
        if (!_ownsDeltaSync(binding, sync)) return;
        await _chatController.setMessages(rows, animated: false);
      },
      insertRow: (row) async {
        if (!_ownsDeltaSync(binding, sync)) return;
        await _chatController.insertMessage(row, animated: false);
      },
      updateRow: (oldRow, newRow) async {
        if (!_ownsDeltaSync(binding, sync)) return;
        await _chatController.updateMessage(oldRow, newRow);
      },
      removeRow: (row) async {
        if (!_ownsDeltaSync(binding, sync)) return;
        await _chatController.removeMessage(row, animated: false);
      },
    );
    binding.deltaSync = sync;
    binding.deltaSub = source.deltas.listen(
      (delta) => _onDelta(binding, delta),
    );
    unawaited(_completeDeltaHandshake(binding));
  }

  Future<void> _completeDeltaHandshake(_FaChatServiceBinding binding) async {
    final sync = binding.deltaSync;
    if (sync == null || !_ownsDeltaSync(binding, sync)) return;
    final service = binding.service;
    final source = service as FaChatDeltaSource;
    final revision = source.revision;
    final snapshot = service.messages;
    final gate = FaChatScreen.debugTranscriptSyncGate;
    if (gate != null) await gate(service);
    if (!_ownsDeltaSync(binding, sync)) return;
    _suppressInsertAnimations = true;
    try {
      await sync.initialize(snapshot, revision: revision);
    } on Object catch (error) {
      // A malformed initial snapshot (duplicate row ids rejected by the
      // controller) must not escape `unawaited(...)` as an uncaught
      // async error and wedge the transcript (the handshake would never
      // complete and every delta would queue unboundedly): recover
      // through exactly one fresh snapshot — the same bounded shape
      // `_applyDelta` uses.
      debugPrint('chat delta handshake failed ($error); recovering');
      try {
        await sync.recover();
      } on Object {
        // Bounded: the fresh read failed too — still complete the
        // handshake below so queued deltas flow through `_applyDelta`'s
        // bounded recovery (each retry re-arms on the next delta)
        // instead of queueing forever.
      }
    }
    if (!_ownsDeltaSync(binding, sync)) return;
    _finishDeltaSync(binding, structural: true);
    binding.handshakeComplete = true;
    final queued = List<FaChatDelta>.of(binding.handshakeQueue);
    binding.handshakeQueue.clear();
    for (final delta in queued) {
      // The installed snapshot already covers (or supersedes) every
      // event emitted before it landed: a queued delta with
      // `revision <= revision` is stale — a duplicate replay, or a
      // `reset` from a host that rebases revisions across a session
      // switch. Dropping it here keeps the reset from rolling the
      // fresh transcript back; a LIVE reset (newer revision) still
      // applies at any revision.
      if (delta.revision <= revision) continue;
      await _applyDelta(binding, delta);
      if (!_ownsDeltaSync(binding, sync)) return;
    }
  }

  void _stopDeltaSync(_FaChatServiceBinding binding) {
    final sync = binding.deltaSync;
    binding.deltaSync = null;
    binding.deltaSub?.cancel();
    binding.deltaSub = null;
    binding.handshakeQueue.clear();
    binding.handshakeComplete = false;
    sync?.dispose();
  }

  /// Broadcast delivery (AC10/E15): a delta reaching a disposed screen is
  /// ignored; deltas during the snapshot read are queued for the drain.
  /// Applies serialize inside the synchronizer (`_applyQueue` there):
  /// broadcast bursts deliver one event per callback while the previous
  /// apply may still be suspended at a controller `await`.
  Future<void> _onDelta(
    _FaChatServiceBinding binding,
    FaChatDelta delta,
  ) async {
    if (!_isCurrentBinding(binding) || binding.deltaSync == null) return;
    if (!binding.handshakeComplete) {
      binding.handshakeQueue.add(delta);
      return;
    }
    await _applyDelta(binding, delta);
  }

  Future<void> _applyDelta(
    _FaChatServiceBinding binding,
    FaChatDelta delta,
  ) async {
    final sync = binding.deltaSync;
    if (sync == null || !_ownsDeltaSync(binding, sync)) return;
    try {
      await _applyDeltaInner(binding, sync, delta);
    } on Object catch (error) {
      // A malformed structural delta (e.g. duplicate row ids rejected by
      // the controller) must never kill the subscription: recover
      // through exactly one fresh snapshot — never guess (loss-free
      // fallback, gh-2668).
      debugPrint('chat delta apply failed ($error); recovering');
      try {
        await sync.recover();
      } on Object {
        return; // bounded: the failed load re-arms on the next delta.
      }
      if (!_ownsDeltaSync(binding, sync)) return;
      _finishDeltaSync(binding, structural: true);
    }
  }

  Future<void> _applyDeltaInner(
    _FaChatServiceBinding binding,
    FaChatTranscriptSynchronizer sync,
    FaChatDelta delta,
  ) async {
    if (!_ownsDeltaSync(binding, sync)) return;
    final emptinessBefore = sync.rowsView.isEmpty;
    final counted = delta is FaChatDeltaAppend && _follow.isHeld;
    final structural = delta is FaChatDeltaBatch || delta is FaChatDeltaReset;
    final applied = await sync.apply(delta);
    if (!_ownsDeltaSync(binding, sync)) return;
    if (!applied) {
      // A recovery was scheduled: the fresh snapshot lands on a later
      // microtask — resync the screen-side bookkeeping then.
      unawaited(_resyncAfterRecovery(binding, sync));
      return;
    }
    _finishDeltaSync(
      binding,
      counted: counted,
      emptinessFlipped: emptinessBefore != sync.rowsView.isEmpty,
      structural: structural,
    );
  }

  Future<void> _resyncAfterRecovery(
    _FaChatServiceBinding binding,
    FaChatTranscriptSynchronizer sync,
  ) async {
    await Future<void>.delayed(Duration.zero);
    if (!_ownsDeltaSync(binding, sync)) return;
    _finishDeltaSync(binding, structural: true);
  }

  /// Re-syncs the transcript soon: the 50ms debounce coalesces a burst of
  /// service notifications (and a sync racing a new notification) into
  /// one sync pass.
  void _scheduleDeferredSync(_FaChatServiceBinding binding) {
    if (!_isCurrentBinding(binding)) return;
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 50), () {
      _syncMessages(binding);
    });
  }

  /// Whether a mirrored service field moved (the rebuild trigger): one
  /// structural compare of the whole mirror row.
  bool _serviceStateMoved() {
    final s = widget.service;
    return (
          s.isStreaming,
          s.error,
          s.historyAboveCount,
          s.historyLoadError,
          s.historyLoading,
          s.historyHasNewer,
          s.historyBelowCount,
          s.historyTotalCount,
        ) !=
        (
          _isStreaming,
          _error,
          _historyAbove,
          _historyLoadError,
          _historyLoading,
          _historyHasNewer,
          _historyBelow,
          _historyTotal,
        );
  }

  /// Mirrors the service's user-facing state into the screen fields that
  /// drive the build (streaming flag, error, history paging state).
  void _mirrorServiceState() {
    final s = widget.service;
    _isStreaming = s.isStreaming;
    _error = s.error;
    _historyAbove = s.historyAboveCount;
    _historyLoadError = s.historyLoadError;
    _historyLoading = s.historyLoading;
    _historyHasNewer = s.historyHasNewer;
    _historyBelow = s.historyBelowCount;
    _historyTotal = s.historyTotalCount;
  }

  /// Issue #379: the turn ended while the user had scrolled away —
  /// release the clamp for the current target; returning to the tail
  /// later must not re-clamp it (GOAL §1).
  void _releaseClampOnStreamEnd(bool wasStreaming) {
    if (!wasStreaming || _isStreaming || !_userScrolledAway) return;
    _releaseCurrentClamp();
  }

  void _releaseCurrentClamp() {
    final target = _clampTarget();
    if (target != null) _releasedClamps.add(target.$1);
  }

  /// Applies one transcript diff to the chat controller. Returns whether
  /// a held follow counted arrivals (the pill's rebuild trigger).
  Future<bool> _applyDiff(
    List<Message> newList,
    _FaChatServiceBinding binding,
  ) async {
    if (!_isCurrentBinding(binding)) return false;
    if (_lastSynced.isEmpty || newList.isEmpty) {
      // History load: instant, no set animation (messages are read from
      // disk; they must appear as one frame, not slide in).
      await _chatController.setMessages(newList, animated: false);
      return false;
    }
    final commonPrefix = _commonIdPrefix(newList);
    final followCounted = _countHeldArrivals(newList);
    final oldLen = _lastSynced.length;
    final changes =
        (commonPrefix - math.min(oldLen, commonPrefix)) +
        (oldLen - commonPrefix) +
        (newList.length - commonPrefix);
    // A big diff (a session switch, an external-history load) syncs in
    // ONE setMessages pass: per-message inserts rebuild the list per
    // row and stream in bottom-up, visibly slow on long transcripts.
    if (changes > 12) {
      await _replaceWholeList(newList, binding);
    } else {
      await _applyIncrementalDiff(newList, commonPrefix, binding);
    }
    return followCounted;
  }

  /// The id-based common prefix between the synced and the new list:
  /// in-place edits inside it must updateMessage, not remove+insert.
  int _commonIdPrefix(List<Message> newList) {
    final minLen = math.min(_lastSynced.length, newList.length);
    var commonPrefix = 0;
    while (commonPrefix < minLen &&
        _lastSynced[commonPrefix].id == newList[commonPrefix].id) {
      commonPrefix++;
    }
    return commonPrefix;
  }

  /// gh-1439: held appends are COUNTED (the model keeps everything —
  /// zero loss, AC4); the pill's counter is the affordance. Live
  /// appends never count (the viewport shows them — today's
  /// behavior). Counted for BOTH render paths (big-diff setMessages
  /// and the per-row insert loop alike).
  /// (re-review) Only pure tail growth is an arrival — and the prefix for
  /// COUNTING must be content-aware: ids are index-based
  /// (`msg-$index`), so a "Load earlier" PREPEND shifts every row's
  /// content while REUSING every id; the id-based `commonPrefix`
  /// stays == oldLen and `newLen - commonPrefix` billed the loaded
  /// page as arrivals. A length-preserving content edit must not
  /// count either. The render diff keeps the id-based prefix; only
  /// the count scans content.
  bool _countHeldArrivals(List<Message> newList) {
    final oldLen = _lastSynced.length;
    final isTailAppend =
        _countedContentPrefix(newList) == oldLen && newList.length > oldLen;
    if (isTailAppend && _follow.isHeld) {
      _follow = _follow.appended(newList.length - oldLen);
      return true;
    }
    return false;
  }

  /// The content-aware prefix for ARRIVAL COUNTING: an id match alone is
  /// not enough (prepends reuse index-based ids); a content edit breaks
  /// it too.
  int _countedContentPrefix(List<Message> newList) {
    final minLen = math.min(_lastSynced.length, newList.length);
    var countedPrefix = 0;
    while (countedPrefix < minLen &&
        _lastSynced[countedPrefix].id == newList[countedPrefix].id &&
        !_messageChanged(_lastSynced[countedPrefix], newList[countedPrefix])) {
      countedPrefix++;
    }
    return countedPrefix;
  }

  Future<void> _replaceWholeList(
    List<Message> newList,
    _FaChatServiceBinding binding,
  ) async {
    if (!_isCurrentBinding(binding)) return;
    // (re-review) The replacement re-anchors the scrollable: its
    // corrections glide for several frames and are programmatic —
    // invalidate any in-flight gesture so the settle cannot flush
    // the held count by "landing" inside the arm band.
    _userGestureInFlight = false;
    _wheelGesturePending = false;
    await _chatController.setMessages(newList, animated: false);
  }

  Future<void> _applyIncrementalDiff(
    List<Message> newList,
    int commonPrefix,
    _FaChatServiceBinding binding,
  ) async {
    await _updateEditedPrefix(newList, commonPrefix, binding);
    await _removeShrunkenTail(commonPrefix, binding);
    await _insertAppendedRows(newList, commonPrefix, binding);
  }

  Future<void> _updateEditedPrefix(
    List<Message> newList,
    int commonPrefix,
    _FaChatServiceBinding binding,
  ) async {
    for (var i = 0; i < commonPrefix; i++) {
      if (!_isCurrentBinding(binding)) return;
      if (_messageChanged(_lastSynced[i], newList[i])) {
        await _chatController.updateMessage(_lastSynced[i], newList[i]);
      }
    }
  }

  Future<void> _removeShrunkenTail(
    int commonPrefix,
    _FaChatServiceBinding binding,
  ) async {
    for (var i = _lastSynced.length - 1; i >= commonPrefix; i--) {
      if (!_isCurrentBinding(binding)) return;
      await _chatController.removeMessage(_lastSynced[i]);
    }
  }

  Future<void> _insertAppendedRows(
    List<Message> newList,
    int commonPrefix,
    _FaChatServiceBinding binding,
  ) async {
    if (!_isCurrentBinding(binding)) return;
    // A big append (an external-history reload pulled many rows at
    // once) skips the per-row insert animations the same way.
    final appended = newList.length - commonPrefix;
    final oldSuppress = _suppressInsertAnimations;
    if (appended > 12) {
      _suppressInsertAnimations = true;
    }
    for (var i = commonPrefix; i < newList.length; i++) {
      if (!_isCurrentBinding(binding)) return;
      await _chatController.insertMessage(newList[i], index: i);
    }
    if (_isCurrentBinding(binding)) {
      _suppressInsertAnimations = oldSuppress;
    }
  }

  /// E3 (issue #379): a widget id entering the current turn afresh —
  /// a NEW dynamic message, or the same widget re-presented later —
  /// re-arms its chip/clamp state.
  void _rearmTurnWidgetIds() {
    final turnIds = {for (final (id, _) in _turnWidgets()) id};
    for (final id in turnIds) {
      if (_turnWidgetIds.contains(id)) continue;
      _dismissedWidgetChips.remove(id);
      _interactedWidgets.remove(id);
      _releasedClamps.remove(id);
    }
    _turnWidgetIds = turnIds;
  }

  /// The sync may have attached the list (first message) or changed
  /// the scroll extents (a paged-in page) — re-measure the reveal
  /// gate on the laid-out frame (issue #974).
  void _remeasureRevealPostFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateTopReveal();
    });
  }

  bool _messageChanged(Message a, Message b) {
    if (a.runtimeType != b.runtimeType) return true;
    return switch (a) {
      TextMessage textA => textA.text != (b as TextMessage).text,
      CustomMessage customA =>
        customA.metadata?.toString() !=
            (b as CustomMessage).metadata?.toString(),
      ImageMessage imageA =>
        // ignore: unnecessary_cast
        imageA.source != (b as ImageMessage).source ||
            // ignore: unnecessary_cast
            imageA.text != (b as ImageMessage).text,
      _ => true,
    };
  }

  Future<User?> _resolveUser(UserID id) async {
    return switch (id) {
      'user' => _user,
      'assistant' => _assistant,
      'tool' => _tool,
      'system' => _system,
      _ => User(id: id, name: id),
    };
  }
}
