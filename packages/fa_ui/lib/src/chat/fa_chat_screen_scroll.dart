part of 'fa_chat_screen.dart';

extension _FaChatScreenScroll on _FaChatScreenState {
  /// The follow-tail latch (YoLoIT's pattern): scrolling up unlatches,
  /// scrolling back to the bottom relatches. Streaming then keeps the tail
  /// pinned only while the user is at the bottom. REVERSED list: offset 0
  /// IS the bottom, so "near bottom" = small offset.
  void _trackNearBottom() {
    if (!_chatScrollController.hasClients) return;
    final position = _chatScrollController.position;
    _userNearBottom = position.pixels < _armExtent(position);
  }

  /// The near-bottom re-arm band for this viewport (gh-1439 open question
  /// 1): the shared ~10%-of-viewport fraction, one rule on every surface.
  int _armExtent(ScrollPosition position) =>
      FollowMode.nearBottomArmExtent(position.viewportDimension.round());

  /// Whether this notification reaches the follow classifier at all:
  /// depth 0 only (inner tool-output scrollables don't count) and only
  /// position-carrying activity (updates and ends).
  bool _isTrackableScroll(ScrollNotification notification) =>
      notification.depth == 0 &&
      (notification is ScrollUpdateNotification ||
          notification is ScrollEndNotification);

  /// Classifies scroll activity on the transcript's own scrollable
  /// through the shared [FollowMode] machine (gh-1439): a user drag
  /// parking beyond the near-bottom arm band holds (no more yank);
  /// landing inside the band re-arms live and flushes the count. E6
  /// debounce: only the USER's position classifies — programmatic moves
  /// (the tail follow and the #379 clamp's own animateTo) never hold and
  /// never re-arm; non-drag updates can only relatch at the near-bottom.
  void _trackUserScroll(ScrollNotification notification) {
    if (!_isTrackableScroll(notification)) return;
    if (!_chatScrollController.hasClients) return;
    final wasAway = _follow.isHeld;
    _classifyScroll(notification);
    if (wasAway && !_follow.isHeld) {
      // Landing back at the bottom with a deep-paged window rejoins the
      // live tail on its own — no stuck banner post-run (issue #1159
      // AC4).
      _followTailIfPinned();
    }
    _maybeLoadOlderHistory();
  }

  /// One trackable scroll update: measures the landing position, applies
  /// the user-gesture or momentum-coast rule, then settles the gesture
  /// gate on the ballistic end.
  void _classifyScroll(ScrollNotification notification) {
    final position = _chatScrollController.position;
    final distance = position.pixels.round();
    final arm = _armExtent(position);
    if (notification is ScrollUpdateNotification &&
        (notification.dragDetails != null || _wheelGesturePending)) {
      _applyUserGesture(notification, distance, arm);
    } else {
      _relatchMomentumCoast(distance, arm);
    }
    if (notification is ScrollEndNotification) {
      // The finger lifted → a coast may follow (the gate stays up); the
      // ballistic end → the gesture is over.
      _userGestureInFlight = notification.dragDetails != null;
    }
  }

  /// Whether a non-drag update may relatch the held follow at the
  /// near-bottom (E6 debounce): only a momentum coast of a real user
  /// gesture.
  bool _coastMayRelatch(int distance, int arm) =>
      _userGestureInFlight && distance <= arm && _follow.isHeld && mounted;

  /// User-at-bottom follow (issue #1159 AC2/AC4): a deep-paged window
  /// never strands a "Load newer" banner under a user parked at the
  /// bottom — the view rejoins the live tail on its own, mid-run
  /// included. A deliberately scrolled-away user is never auto-paged.
  void _followTailIfPinned() {
    if (!_historyHasNewer || _userScrolledAway || _historyLoading) return;
    widget.service.loadNewerHistory();
  }

  /// Pins the chat to the tail after a sync when the user hasn't scrolled
  /// away. The REVERSED list already sits at the bottom (offset 0) and new
  /// rows grow upwards without shifting the viewport — this is only needed
  /// when the user scrolled up a little during streaming. The live-widget
  /// clamp (issue #379) runs on the scrolled-away latch alone: its own
  /// scrolling carries the viewport past the near-bottom threshold by
  /// design, and that must not disarm it — only a real user drag does.
  void _scrollToTailIfFollowing() {
    if (_userScrolledAway) return;
    final clampActive =
        _clampTarget() != null &&
        MediaQuery.sizeOf(context).width < kWideLayoutBreakpoint;
    if (!clampActive && !_userNearBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // The screen may be gone by the time the frame lands (mode switch,
      // page swap) — a defunct State has no usable context.
      if (!mounted) return;
      // Issue #379: while the current turn holds a live (un-interacted)
      // widget, the follow clamps to keep the widget's leading edge
      // inside the viewport instead of pinning the tail. Manual scroll
      // still wins — this only runs while following (AC2).
      final target = _liveWidgetClampOffset() ?? 0.0;
      if ((target - _chatScrollController.offset).abs() >= 1) {
        _chatScrollController.animateTo(
          target,
          duration: const Duration(milliseconds: 150),
          curve: Curves.linearToEaseOut,
        );
      }
      // The animated list mounts the freshly inserted row one frame
      // later, so this frame's geometry (and the target above) lags one
      // chunk behind. Re-measure even when the first target was already 0;
      // otherwise that unchanged target skipped the only correction pass.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_chatScrollController.hasClients) return;
        if (_userScrolledAway) return;
        final corrected = _liveWidgetClampOffset();
        if (corrected == null) return;
        if ((corrected - _chatScrollController.offset).abs() < 1) return;
        _chatScrollController.animateTo(
          corrected,
          duration: const Duration(milliseconds: 100),
          curve: Curves.linearToEaseOut,
        );
      });
    });
  }

  /// Brings the transcript row [messageId] into view (jump-to-message).
  /// Exact via the row's key when it is built; otherwise the reversed
  /// list is positioned by index fraction first — the jump lands within
  /// the sliver's build extent, the row mounts, and the next pass is
  /// exact. A target ABOVE the loaded window is paged in first through
  /// [FaChatService.jumpToMessage] (issue #135 AC6) — the jump never
  /// silently gives up on out-of-window targets anymore.
  Future<void> _scrollToMessage(String messageId) async {
    final index = int.tryParse(messageId.replaceFirst('msg-', ''));
    // gh-2668: positional ids (`msg-<index>`) drive the index-fraction
    // fallback below; a host id has no transcript position — its own
    // jumpToMessage pages the target in and the key pass lands exactly.
    final positional = messageId.startsWith('msg-') && index != null;
    if (!positional || index >= _lastSynced.length) {
      await widget.service.jumpToMessage(messageId);
      if (!positional) {
        // Give paged-in rows a frame to mount their jump anchors.
        await WidgetsBinding.instance.endOfFrame;
      }
    }
    for (var pass = 0; pass < 4; pass++) {
      final rowKey = positional ? _rowKeyForPositional(index) : messageId;
      final target = _itemKeys[rowKey]?.currentContext;
      if (target != null && target.mounted) {
        await Scrollable.ensureVisible(
          target,
          duration: const Duration(milliseconds: 250),
          alignment: 0.35,
        );
        return;
      }
      if (!_chatScrollController.hasClients) return;
      final total = _lastSynced.length;
      if (!positional || index < 0 || index >= total || total < 2) return;
      final fraction = (total - 1 - index) / (total - 1);
      _chatScrollController.jumpTo(
        fraction * _chatScrollController.position.maxScrollExtent,
      );
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// The live row key for a positional `msg-<index>` target (gh-2668/#2697):
  /// positions address the transcript, but rows are KEYED by the host's
  /// stable id ([Message.id] of the synced row), so the key pass must
  /// resolve the position to that id — the index-fraction pass in
  /// [_scrollToMessage] is only an approximation.
  /// Out-of-window positions keep the positional key (it misses, and the
  /// fraction pass lands the view near the target).
  String _rowKeyForPositional(int index) {
    final rows = _lastSynced;
    if (index < 0 || index >= rows.length) return 'msg-$index';
    return rows[index].id;
  }

  Widget? _buildTopHistoryBanner(FaChatStrings strings, int? historyAbove) {
    if (!_topBannerVisible(historyAbove)) return null;
    return _historyPinnedBanner(
      top: true,
      label: _topBannerLabel(strings, historyAbove),
      // An error banner IS the retry surface (round-1 behavior).
      tappable:
          !_historyLoading && !(historyAbove == 0 && _historyLoadError == null),
    );
  }

  Widget _buildNewerHistoryBanner(FaChatStrings strings) {
    final historyBelow = _historyBelow;
    return _historyPinnedBanner(
      top: false,
      label: _historyLoadError != null
          ? strings.chatLoadEarlierFailed
          : historyBelow == null || historyBelow <= 0
          ? strings.chatLoadNewer
          : strings.chatLoadNewerCount('$historyBelow'),
      tappable: !_historyLoading,
    );
  }

  /// The `⌄ N new` jump-to-live pill (gh-1439): a floating, live-updating
  /// affordance in the banner slot family — centered, compact, one tap
  /// re-engages the live tail and flushes the count (AC2). The count is
  /// the shared [FollowMode.unseen]; approval prompts are NOT affected
  /// (AC6: they render through their own surface above this slot).
  Widget _followLivePill(FaChatStrings strings) {
    return Align(
      alignment: Alignment.center,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Semantics(
          label: strings.chatJumpToLive,
          button: true,
          child: Material(
            key: const ValueKey('faChatJumpToLivePill'),
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(999),
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: _jumpToLive,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      strings.chatFollowNewCount('${_follow.unseen}'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.keyboard_arrow_down,
                      size: 18,
                      color: Theme.of(context).colorScheme.onPrimaryContainer,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The top banner hides only on non-windowed hosts (no total, nothing
  /// above); a windowed host always shows it — count, spinner, or the
  /// terminal "Beginning of session" state (E6).
  ///
  /// Reveal-on-top (issue #974): the banner only renders while the
  /// viewport is parked at the oldest edge (or the transcript fits) —
  /// never over the live tail. Reads the measured cache, not the live
  /// getter: until the first post-frame measurement lands the banner
  /// stays hidden, so a windowed open never flashes it on frame one.
  ///
  /// Empty-session escape (issue #223): with no transcript rows loaded
  /// and nothing above the window there is nothing to page in, so no
  /// banner renders — even while the background count is still in flight
  /// or has failed. The terminal state likewise never renders for a
  /// header-only or single-record session (a "1 of 0"/"1 of 1" banner is
  /// nonsense over an already-complete transcript).
  bool _topBannerVisible(int? historyAbove) {
    if (!_topBannerRevealed) return false;
    final total = _historyTotal;
    if (historyAbove != null &&
        historyAbove <= 0 &&
        total != null &&
        total <= 1) {
      return false;
    }
    if (_lastSynced.isEmpty && (historyAbove ?? 0) <= 0) return false;
    return historyAbove == null || historyAbove > 0 || total != null;
  }

  String _topBannerLabel(FaChatStrings strings, int? historyAbove) {
    if (_historyLoadError != null) return strings.chatLoadEarlierFailed;
    if (_historyLoading) return '';
    if (historyAbove == null) return strings.chatLoadEarlier;
    if (historyAbove == 0) {
      return strings.chatBeginningOfSession('${_historyTotal ?? '?'}');
    }
    return strings.chatLoadEarlierCount('$historyAbove');
  }

  /// One pinned history banner row: a spinner while a page load is in
  /// flight, otherwise the label; tappable only when [tappable].
  Widget _historyPinnedBanner({
    required bool top,
    required String label,
    required bool tappable,
  }) {
    final loading = _historyLoading;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: InkWell(
        onTap: tappable
            ? (top
                  ? widget.service.loadOlderHistory
                  // The tap's promise is the live tail (issue #1159 AC1):
                  // one owner for the re-engage — relatch + the E4
                  // deep-page-then-jump ordering. _jumpToLive already
                  // awaits the page-in before landing at 0; the tear-off
                  // is fire-and-forget (gh-1439 re-review).
                  : _jumpToLive)
            : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loading)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              // Long error labels must wrap/ellipsize, never overflow.
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 2,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
