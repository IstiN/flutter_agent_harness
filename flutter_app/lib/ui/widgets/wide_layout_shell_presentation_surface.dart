import 'dart:async';
import 'dart:math' as math;


import 'package:fa/apps/app_icon.dart';
import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_navigation.dart';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellPresentationSurface on WideLayoutShellState {
  /// Arms the presented surface's animated entrance. A surface already on
  /// screen (pin/Full toggles, app swaps) must not replay it.
  void presentSurface() {
    if (!mounted) return;
    presentationEpoch++;
    bumpPresentationWidthForDuo();
    _collapseSidebarForDuoPresentation();
    if (FaMotion.reduceMotionOf(context)) {
      presentationReveal.value = 1;
      return;
    }
    unawaited(presentationReveal.forward());
  }

  /// Owner call (Duo): a presented surface (a JS app OR the native Files
  /// browser — both dock right) owns the right dock, so the chats list
  /// collapses and the chat fills the left area. The pre-presentation state
  /// is saved once per presentation run and restored on close/minimize; a
  /// manual toggle in between clears the save (the user's intent wins).
  void _collapseSidebarForDuoPresentation() {
    if (!presentationMounted ||
        sidebarStateBeforePresentation != null ||
        isNarrow ||
        !FaDuoControlRail.isActive(context)) {
      return;
    }
    sidebarStateBeforePresentation = sidebarCollapsed;
    if (!sidebarCollapsed) sidebarCollapsed = true;
  }

  /// Restores the sidebar state saved by
  /// [_collapseSidebarForDuoPresentation] when the presented surface (app
  /// or Files) goes away. A chat files panel still open keeps owning the
  /// collapse — its own close restores instead.
  void restoreSidebarAfterPresentation() {
    if (chatFilesPanelActive) return;
    final saved = sidebarStateBeforePresentation;
    if (saved == null) return;
    sidebarStateBeforePresentation = null;
    if (sidebarCollapsed != saved) sidebarCollapsed = saved;
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> backToChatsFromPresentedApp() async {
    await minimizePresentedApp();
    if (!mounted) return;
    selectSection(WideShellSection.chats);
  }

  /// Quick installed/running app chooser hosted by Duo's vertical rail.
  /// Selecting an app changes only the presented surface: the center pane
  /// stays on its current destination instead of becoming a cramped Apps
  /// directory beside the open app.
  Future<void> showQuickApps() async {
    final installed = await appsStore.listApps();
    if (!mounted) return;
    final runningIds = runningApps.map((entry) => entry.app.id).toSet();
    final apps = <JsAppInfo>[
      for (final presentation in runningApps) presentation.app,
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
    if (appPresentation?.app.id == selected.id) return;
    if (runningIds.contains(selected.id)) {
      await activateRunningApp(selected.id);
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
