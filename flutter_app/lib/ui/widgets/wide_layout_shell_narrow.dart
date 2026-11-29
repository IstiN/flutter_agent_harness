part of 'wide_layout_shell.dart';

extension _WideLayoutShellNarrow on _WideLayoutShellState {
  /// Opens a Local-section row through the existing open flow (live via
  /// the relay/switch, persisted via the clone path), then clears the
  /// row's unread count the same way the chat list does.
  Future<void> _openLocalEntry(ChatListEntry entry) async {
    if (entry.kind != ChatListEntryKind.localAgent) return;
    await _openCollapsedChatEntry(entry);
  }

  Future<void> _openCollapsedChatEntry(ChatListEntry entry) async {
    await _openChatEntry(entry);
    await _chatController.markOpened(entry);
  }

  Future<void> _openChatEntry(ChatListEntry entry) async {
    if (entry.kind == ChatListEntryKind.localAgent) {
      final live = widget.manager.sessions
          .where((session) => session.id == entry.id.value)
          .firstOrNull;
      if (live != null) {
        if (_isNarrow) {
          await _openNarrowLiveSession(entry.id.value);
        } else {
          _openLiveSession(entry.id.value);
        }
        return;
      }
      final persisted = _persistedSessions
          .where((session) => session.id == entry.id.value)
          .firstOrNull;
      if (persisted != null) {
        if (_isNarrow) {
          await _openNarrowPersistedSession(persisted);
        } else {
          await _openPersistedSession(persisted);
        }
      }
      return;
    }
    final manager = widget.networkSessions;
    if (manager == null) return;
    final mode = widget.networkMode;
    final networkId = entry.networkId;
    if (entry.kind == ChatListEntryKind.networkChannel &&
        mode != null &&
        networkId != null) {
      await _openNetworkChannel(entry, manager, mode);
      return;
    }
    // Network-agent detail is separate; management remains a secondary
    // flow and never changes the messenger home or its filter.
    await showChatNetworksDialog(context, manager: manager, networkMode: mode);
  }

  Future<void> _showChatEntryMenu(ChatListEntry entry, Rect anchor) async {
    if (entry.kind != ChatListEntryKind.localAgent) return;
    final live = widget.manager.sessions
        .where((session) => session.id == entry.id.value)
        .firstOrNull;
    final persisted = _persistedSessions
        .where((session) => session.id == entry.id.value)
        .firstOrNull;
    if (live == null && persisted == null) return;
    await showSessionActionsMenu(
      context,
      manager: widget.manager,
      namesStore: widget.sessionNamesStore ?? _namesStore,
      live: live,
      persisted: persisted,
      anchor: anchor,
      sessionId: entry.id.value,
      createdAt:
          entry.lastActivity ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      onDeleted: _reloadPersistedSessions,
    );
  }

  // Per-section surface switch, extracted from [_buildNarrowBody] so the
  // shared top-inset wrap stays a straight line (the CRAP ladder counts
  // the switch arms against this method's coverage).
  Widget _buildNarrowBody(FahColors colors) {
    final base = _narrowSectionSurface(colors);
    // One shared titlebar inset for every narrow section (the wide sidebar
    // panels are flush with the window edge and clear it themselves —
    // ChatListPanel adds the same inset when not compact).
    final inset = math.max(8.0, MediaQuery.paddingOf(context).top);
    // Apps is the one narrow section that owns its SafeArea: the launcher's
    // Scaffold consumes the phone status bar itself. Removing the top
    // padding here means the shared inset applies exactly once — the macOS
    // titlebar breathing room on desktop, the status bar on phones — and
    // never status bar + panel SafeArea together (the giant empty iOS Apps
    // gap). padding.top is 0 on desktop, so this is a no-op there.
    final positioned = Padding(
      padding: EdgeInsets.only(top: inset),
      child: _section == _WideShellSection.apps
          ? MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: base,
            )
          : base,
    );
    final showPresentation =
        _presentationMounted || _presentationReveal.value > 0;
    // The presented surface (app or Files) fades in/out over the section.
    final surface = showPresentation ? _buildPresentedSurface() : null;
    return Stack(
      children: [
        positioned,
        if (_appPresentation == null && _runningApps.isNotEmpty)
          Positioned.fill(child: Offstage(child: _buildRunningAppsStack())),
        if (surface != null)
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _presentationReveal,
              builder: (context, _) {
                final t = Curves.easeInOutCubic.transform(
                  _presentationReveal.value,
                );
                return IgnorePointer(
                  ignoring: t < .02,
                  child: Opacity(opacity: t, child: surface),
                );
              },
            ),
          ),
        if (_runningApps.isNotEmpty)
          Positioned(
            right: 0,
            top: 88,
            bottom: 88,
            child: Center(child: _buildRunningAppsDock()),
          ),
      ],
    );
  }

  Future<void> _openNarrowProfile() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => Scaffold(
          key: const ValueKey('narrowShellProfileRoute'),
          appBar: faAppBar(
            context: context,
            title: Text(context.l10n.appTitle),
          ),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: FaBrandTile(size: 64),
                  ),
                ),
                if (widget.networkSessions != null && _networksVisible)
                  ListTile(
                    key: const ValueKey('narrowProfileNetworks'),
                    leading: const Icon(Icons.hub_outlined),
                    title: Text(context.l10n.networkNetworksTitle),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => unawaited(
                      showChatNetworksDialog(
                        context,
                        manager: widget.networkSessions!,
                      ),
                    ),
                  ),
                ListTile(
                  key: const ValueKey('narrowProfileFiles'),
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(context.l10n.chatFilesTooltip),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => unawaited(_openFiles()),
                ),
                ListTile(
                  key: const ValueKey('narrowProfileSettings'),
                  leading: const Icon(Icons.settings_outlined),
                  title: Text(context.l10n.settingsTitle),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => unawaited(_openSettings()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
