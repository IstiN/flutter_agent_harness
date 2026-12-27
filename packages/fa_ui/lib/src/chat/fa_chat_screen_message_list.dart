part of 'fa_chat_screen.dart';

extension _FaChatScreenMessageList on _FaChatScreenState {
  // Text and custom (tool/thinking/system) messages share one renderer —
  // see ChatMessageTile.
  Widget _buildTextMessage(
    BuildContext context,
    TextMessage message,
    int index, {
    required bool isSentByMe,
    MessageGroupStatus? groupStatus,
  }) {
    return _keyed(
      message.id,
      RepaintBoundary(
        child: ChatMessageTile(
          message: FaChatMessage(
            role: isSentByMe ? 'user' : 'assistant',
            content: message.text,
            preparedMarkdown:
                message.metadata?['preparedMarkdown']
                    as PreparedMarkdownDocument?,
          ),
        images: _images,
        avatarBuilder: widget.avatarBuilder,
        onPermissionAction: widget.onPermissionAction,
        onAuthRecovery: widget.onAuthRecovery,
        audioControllerFactory: widget.audioControllerFactory,
        videoControllerFactory: widget.videoControllerFactory,
          imageCacheWidth: widget.imagePreviewCacheWidth,
        ),
      ),
    );
  }

  Widget _buildCustomMessage(
    BuildContext context,
    CustomMessage message,
    int index, {
    required bool isSentByMe,
    MessageGroupStatus? groupStatus,
  }) {
    final metadata = message.metadata ?? const {};
    final row = _keyed(
      message.id,
      RepaintBoundary(
        child: ChatMessageTile(
        message: FaChatMessage(
          role: (metadata['role'] as String?) ?? 'system',
          content: (metadata['content'] as String?) ?? '',
          attachments:
              (metadata['attachments'] as List<Object?>?)
                  ?.cast<FaChatAttachment>() ??
              const <FaChatAttachment>[],
          toolName: metadata['toolName'] as String?,
          isError: (metadata['isError'] as bool?) ?? false,
          data: metadata['data'],
          deliveryStatus: metadata['deliveryStatus'] as FaChatDeliveryStatus?,
        ),
        images: _images,
        avatarBuilder: widget.avatarBuilder,
        onPermissionAction: widget.onPermissionAction,
        onAuthRecovery: widget.onAuthRecovery,
        audioControllerFactory: widget.audioControllerFactory,
        videoControllerFactory: widget.videoControllerFactory,
        imageCacheWidth: widget.imagePreviewCacheWidth,
        dynamicWidgetTileBuilder: widget.dynamicWidgetTileBuilder,
        // gh-2554 AC3: the browsable-history control resolves through the
        // service; a host without the resolver degrades the control to an
        // explicit unavailable note.
        onExpandCompaction: widget.service.expandCompactionRange == null
            ? null
            : (control) => widget.service.expandCompactionRange!(control),
        // Only the LIVE thinking block animates (issue #1374 AC4): the
        // transcript's NEWEST thinking message, matched by its index —
        // finished thinking notes (every earlier turn) keep a frozen
        // face. The global isStreaming flag animated all of them.
          thinkingLive:
              (metadata['transcriptIndex'] as int?) ==
              liveThinkingMessageIndex(widget.service),
        ),
      ),
    );
    // Issue #379 AC3: a touch anywhere on a live widget row is an
    // interaction — the chip auto-hides and the clamp releases for it.
    if ((metadata['role'] as String?) == 'widget') {
      final widgetId = (metadata['data'] ?? message.id).toString();
      return Listener(
        onPointerDown: (_) => _markWidgetInteracted(widgetId),
        child: row,
      );
    }
    return row;
  }

  /// The transcript column child: scroll/metrics notification plumbing
  /// around the chat list (follow classifier, reveal gate, wheel gate).
  Widget _buildTranscript(BuildContext context) =>
      _buildScrollLayer(_buildChatList(context));

  /// Tap-to-dismiss for the on-screen keyboard (the iOS messenger
  /// contract): any pointer-down on the message area drops the composer's
  /// focus so the keyboard hides, exactly like the native chat apps.
  ///
  /// Gated on a VISIBLE keyboard: desktop pointer sessions never report
  /// view insets, so the gate is a no-op there and desktop focus behavior
  /// (clicking the transcript keeps the composer focused) is unchanged.
  /// A raw [Listener] — not a tap recognizer — keeps the gesture arena
  /// untouched: scrolling, long-press selection and message interactions
  /// all behave exactly as before while still dismissing the keyboard.
  Widget _wrapTranscriptKeyboardDismiss(BuildContext context, Widget child) {
    // Resolved at build time so the state depends on the ambient view
    // insets: the gate flips exactly when the keyboard appears/hides.
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Listener(
      onPointerDown: (event) {
        if (!keyboardVisible) return;
        FocusManager.instance.primaryFocus?.unfocus();
      },
      child: child,
    );
  }

  /// The three notification layers around the [Chat]:
  /// - layout-time extent changes never move the scroll position, so the
  ///   reveal-on-top gate (issue #974) listens for them on metrics; the
  ///   framework defers the dispatch until after the frame completes (a
  ///   mid-layout dispatch would be useless), and the post-frame
  ///   re-measure keeps the gate in sync regardless of when a given
  ///   Flutter version dispatches it;
  /// - scroll updates classify the follow mode;
  /// - raw pointer signals mark wheel/trackpad ticks as user gestures.
  Widget _buildScrollLayer(Widget child) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth != 0) return false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _updateTopReveal();
        });
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          _trackUserScroll(notification);
          return false;
        },
        child: Listener(
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) {
              _wheelGesturePending = true;
            }
          },
          child: child,
        ),
      ),
    );
  }

  Widget _buildChatList(BuildContext context) {
    final wallpaper = widget.wallpaperBuilder;
    return Chat(
      currentUserId: 'user',
      resolveUser: _resolveUser,
      chatController: _chatController,
      // With a wallpaper layer the transcript surface paints
      // transparent so the layer underneath shows through (E2: the
      // layer itself owns the color fallback when the image is gone).
      backgroundColor: wallpaper == null ? null : const Color(0x00000000),
      builders: _chatBuilders(context),
      theme: _chatTheme(context),
    );
  }

  ChatTheme _chatTheme(BuildContext context) =>
      Theme.of(context).brightness == Brightness.light
      ? buildFahChatThemeLight(uiTheme: FaUiThemeProvider.of(context))
      : buildFahChatTheme(uiTheme: FaUiThemeProvider.of(context));

  Builders _chatBuilders(BuildContext context) {
    return Builders(
      textMessageBuilder: _buildTextMessage,
      customMessageBuilder: _buildCustomMessage,
      chatAnimatedListBuilder: (context, itemBuilder) => ChatAnimatedList(
        // Tests target the transcript's scrollable
        // through this key (E2E scroll-to-top for the
        // reveal-on-top banner) instead of tree order.
        key: const ValueKey('faChatTranscriptList'),
        itemBuilder: itemBuilder,
        scrollController: _chatScrollController,
        // Floating chrome overlays the viewport, not its layout. These
        // measured insets make both extremes fully scrollable into view.
        topPadding: (widget.showAppBar ? _glassHeaderExtent : 0) + 16,
        bottomPadding: _glassComposerExtent + 16,
        handleSafeArea: false,
        // Reversed list (the learn.ai pattern): index 0 is the
        // newest message, the list starts AT the bottom — no
        // initial scroll-to-end, no jump, or "stuck mid-list"
        // on long transcripts. New rows grow upwards, exactly
        // like a chat.
        reversed: true,
        // The initial history load (and big external reloads)
        // renders without the per-row insert animation cascade;
        // live messages keep the default animation. 1ms instead
        // of a true zero: a zero duration leaves the package's
        // initial-scroll timer unsettled inside fake_async
        // test bindings.
        insertAnimationDurationResolver: (_) => _suppressInsertAnimations
            ? const Duration(milliseconds: 1)
            : const Duration(milliseconds: 250),
        // The single transient status row lives IN the list
        // (issues #459, #1042): in a reversed scroll view
        // the bottom sliver renders visually LAST — below
        // the newest message, right above the composer —
        // and on completion it is replaced by the assistant
        // message (it self-hides when the run ends; never a
        // composer-docked second row).
        bottomSliver: SliverToBoxAdapter(
          key: const ValueKey('faChatRunStatusRow'),
          child: FaRunStatusRow(service: widget.service),
        ),
      ),
      // While streaming with an empty transcript the status row
      // is the only item (E1) — the package's default
      // "No messages yet" overlay would stack under it; idle
      // keeps the default (the row renders nothing then).
      emptyChatListBuilder: (context) =>
          _isStreaming ? const SizedBox.shrink() : const EmptyChatList(),
      composerBuilder: (_) => const SizedBox.shrink(),
    );
  }
}
