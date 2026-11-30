part of 'wide_layout_shell.dart';

extension _WideLayoutShellPresentationSurface on _WideLayoutShellState {
  /// Arms the presented surface's animated entrance. A surface already on
  /// screen (pin/Full toggles, app swaps) must not replay it.
  void _presentSurface() {
    if (!mounted) return;
    _presentationEpoch++;
    _bumpPresentationWidthForDuo();
    _collapseSidebarForDuoPresentation();
    if (FaMotion.reduceMotionOf(context)) {
      _presentationReveal.value = 1;
      return;
    }
    unawaited(_presentationReveal.forward());
  }

  /// Owner call (Duo): a presented surface (a JS app OR the native Files
  /// browser — both dock right) owns the right dock, so the chats list
  /// collapses and the chat fills the left area. The pre-presentation state
  /// is saved once per presentation run and restored on close/minimize; a
  /// manual toggle in between clears the save (the user's intent wins).
  void _collapseSidebarForDuoPresentation() {
    if (!_presentationMounted ||
        _sidebarStateBeforePresentation != null ||
        _isNarrow ||
        !FaDuoControlRail.isActive(context)) {
      return;
    }
    _sidebarStateBeforePresentation = _sidebarCollapsed;
    if (!_sidebarCollapsed) _sidebarCollapsed = true;
  }

  /// Restores the sidebar state saved by
  /// [_collapseSidebarForDuoPresentation] when the presented surface (app
  /// or Files) goes away. A chat files panel still open keeps owning the
  /// collapse — its own close restores instead.
  void _restoreSidebarAfterPresentation() {
    if (_chatFilesPanelActive) return;
    final saved = _sidebarStateBeforePresentation;
    if (saved == null) return;
    _sidebarStateBeforePresentation = null;
    if (_sidebarCollapsed != saved) _sidebarCollapsed = saved;
  }

  Future<void> _backToChatsFromPresentedApp() async {
    await _minimizePresentedApp();
    if (!mounted) return;
    _selectSection(_WideShellSection.chats);
  }

  /// Quick installed/running app chooser hosted by Duo's vertical rail.
  /// Selecting an app changes only the presented surface: the center pane
  /// stays on its current destination instead of becoming a cramped Apps
  /// directory beside the open app.
  Future<void> _showQuickApps() async {
    final installed = await _appsStore.listApps();
    if (!mounted) return;
    final runningIds = _runningApps.map((entry) => entry.app.id).toSet();
    final apps = <JsAppInfo>[
      for (final presentation in _runningApps) presentation.app,
      for (final app in installed)
        if (!runningIds.contains(app.id)) app,
    ];
    if (apps.isEmpty) return;
    final size = MediaQuery.sizeOf(context);
    final duoRailWidth = FaDuoControlRail.widthOf(context);
    final menuWidth = math.min(
      320.0,
      math.max(240.0, size.width - duoRailWidth - 24),
    );
    final left = math.max(8.0, size.width - duoRailWidth - menuWidth - 8);
    final top = math.min(FaDuoControlRail.topOf(context), size.height - 80);
    final selected = await showMenu<JsAppInfo>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(left, top, menuWidth, 1),
        Offset.zero & size,
      ),
      constraints: BoxConstraints(
        maxWidth: menuWidth,
        maxHeight: math.min(420.0, size.height * .65),
      ),
      items: [
        for (final app in apps)
          PopupMenuItem<JsAppInfo>(
            key: ValueKey('quickApp-${app.id}'),
            value: app,
            child: Row(
              children: [
                AppIcon(app: app, env: widget.manager.env, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    app.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (runningIds.contains(app.id))
                  Icon(
                    Icons.circle,
                    size: 8,
                    color: FahColors.of(context).indigo,
                  ),
              ],
            ),
          ),
      ],
    );
    if (selected == null || !mounted) return;
    if (_appPresentation?.app.id == selected.id) return;
    if (runningIds.contains(selected.id)) {
      await _activateRunningApp(selected.id);
      return;
    }
    await pushJsApp(
      context,
      manager: widget.manager,
      app: selected,
      source: 'launcher',
    );
  }
}
