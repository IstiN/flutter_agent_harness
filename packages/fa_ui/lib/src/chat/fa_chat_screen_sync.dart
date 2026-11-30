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

  void _subscribeToService(FaChatService service) {
    service.addListener(_onServiceChanged);
    service.scrollToMessageHandler = _scrollToMessage;
    // This screen renders approval prompts as Material dialogs; clearing the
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
    service.removeListener(_onServiceChanged);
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

  /// Re-syncs the transcript soon: the 50ms debounce coalesces a burst of
  /// service notifications (and a sync racing a new notification) into
  /// one sync pass.
  void _scheduleDeferredSync() {
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 50), () {
      if (mounted) _syncMessages();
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
  Future<bool> _applyDiff(List<Message> newList) async {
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
      await _replaceWholeList(newList);
    } else {
      await _applyIncrementalDiff(newList, commonPrefix);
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

  Future<void> _replaceWholeList(List<Message> newList) async {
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
  ) async {
    await _updateEditedPrefix(newList, commonPrefix);
    await _removeShrunkenTail(commonPrefix);
    await _insertAppendedRows(newList, commonPrefix);
  }

  Future<void> _updateEditedPrefix(
    List<Message> newList,
    int commonPrefix,
  ) async {
    for (var i = 0; i < commonPrefix; i++) {
      if (_messageChanged(_lastSynced[i], newList[i])) {
        await _chatController.updateMessage(_lastSynced[i], newList[i]);
      }
    }
  }

  Future<void> _removeShrunkenTail(int commonPrefix) async {
    for (var i = _lastSynced.length - 1; i >= commonPrefix; i--) {
      await _chatController.removeMessage(_lastSynced[i]);
    }
  }

  Future<void> _insertAppendedRows(
    List<Message> newList,
    int commonPrefix,
  ) async {
    // A big append (an external-history reload pulled many rows at
    // once) skips the per-row insert animations the same way.
    final appended = newList.length - commonPrefix;
    final oldSuppress = _suppressInsertAnimations;
    if (appended > 12) {
      _suppressInsertAnimations = true;
    }
    for (var i = commonPrefix; i < newList.length; i++) {
      await _chatController.insertMessage(newList[i], index: i);
    }
    _suppressInsertAnimations = oldSuppress;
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
