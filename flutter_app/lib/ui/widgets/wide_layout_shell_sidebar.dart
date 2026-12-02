part of 'wide_layout_shell.dart';

extension _WideLayoutShellSidebar on _WideLayoutShellState {
  Color _sidebarSurfaceColor(FahColors colors) =>
      FaDesignTokens.of(context).direction == FaVisualDirection.glass
      ? Colors.transparent
      : colors.panel;
  Widget _buildSidebar(FahColors colors, {required bool collapsed}) {
    // SelectionContainer.disabled prevents macOS spell-check squiggly
    // underlines from appearing on sidebar text widgets. Section navigation
    // lives in the vertical rail; the sidebar is per-section content.
    return SelectionContainer.disabled(
      child: ColoredBox(
        color: _sidebarSurfaceColor(colors),
        child: Column(
          children: [
            if (collapsed && _section != _WideShellSection.settings)
              _buildCollapsedChatHeader(),
            Expanded(
              child: collapsed
                  ? _buildCollapsedSidebarBody()
                  : switch (_section) {
                      _WideShellSection.chats =>
                        _networksSurfaceOpen && _networksVisible
                            ? _buildNetworksSidebar()
                            : _buildChatPanel(collapsed: collapsed),
                      _WideShellSection.activity ||
                      _WideShellSection.apps ||
                      _WideShellSection.drive =>
                        _buildChatPanel(collapsed: collapsed),
                      _WideShellSection.devices => _buildDevicesPanel(),
                      _WideShellSection.local => _buildLocalPanel(),
                      _WideShellSection.settings => _buildSettingsPanel(),
                    },
            ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Apps section — nested Navigator
  // ---------------------------------------------------------------------------
  Widget _buildAppsArea() {
    // The nested Navigator ensures that calls to Navigator.of(context)
    // from within Apps (app launches via pushJsApp, the Settings tile)
    // push within the center surface rather than replacing the shell.
    //
    // The MOBILE launcher is the single panel implementation on every
    // form factor (drag&drop folders, live tiles, search, the Widgets /
    // Get widgets tabs); conversation UI stays in the shell's chat route.
    return Navigator(
      key: _appsNavigatorKey,
      onGenerateRoute: (settings) => MaterialPageRoute(
        builder: (context) => AppLauncherScreen(
          manager: widget.manager,
          controller: _appLauncherController,
          fullScreen: !_isNarrow,
          // Files is a first-class tile again (owner call): the launcher
          // pruned it on every host, so macOS AND mobile lost the app.
          showFilesTile: true,
          filesRecentFolders: _recentChatFolders,
          onProfile: _openNarrowProfile,
          onBack: _isNarrow
              ? null
              : () => _selectSection(_WideShellSection.chats),
          onOpenSettings: _openSettings,
          registry: widget.registry,
          lastConnectionStore: widget.lastConnectionStore,
          layoutStore: widget.layoutStore,
          appsStore: _appsStore,
          tileEngineFactory: widget.tileEngineFactory,
          networkMode: _isNarrow ? widget.networkMode : null,
          networkSessions: _isNarrow ? widget.networkSessions : null,
          onOpenNetworks: widget.networkSessions == null
              ? null
              : () => unawaited(
                  showChatNetworksDialog(
                    context,
                    manager: widget.networkSessions!,
                    networkMode: widget.networkMode,
                  ),
                ),
        ),
      ),
    );
  }
}
