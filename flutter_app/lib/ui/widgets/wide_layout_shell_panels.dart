import 'dart:async';
import 'dart:math' as math;

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/dap_binding_store.dart';

import 'package:fa/ui/activity/activity_surface.dart';
import 'package:fa/ui/apps/apps_directory_panel.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa/ui/chats/local_sessions_panel.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
import 'wide_layout_shell_drive.dart';
import 'wide_layout_shell_narrow.dart';
import 'wide_layout_shell_settings.dart';
import 'wide_layout_shell_presentation.dart';
import 'wide_layout_shell_session_lifecycle.dart';

/// Shell-owned sidebar panels kept separate from navigation and chrome.
extension WideLayoutShellPanels on WideLayoutShellState {
  void _resizePresentation(double dx, double currentWidth) {
    final maxWidth = math.min(720.0, MediaQuery.sizeOf(context).width * .65);
    updateShell(() {
      if (!presentationWidthManuallyResized) presentationWidth = currentWidth;
      presentationWidthManuallyResized = true;
      // The divider is on the panel's leading edge: dragging left grows it.
      presentationWidth = (presentationWidth - dx)
          .clamp(300.0, maxWidth)
          .toDouble();
    });
  }

  Widget? _presentationResizeHandle(double reveal, double width) {
    if (appPresentation == null || reveal < 1) return null;
    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      child: FaPaneResizeHandle(
        key: const ValueKey('wideShellPresentationResizeHandle'),
        onDragUpdate: (dx) => _resizePresentation(dx, width),
      ),
    );
  }

  /// The docked right-pane slot animates its width while the inner canvas
  /// keeps one size per frame, so the JS app does not reflow during reveal.
  Widget buildDockedPresentationSlot(double reveal, {required double width}) {
    return SizedBox(
      key: const ValueKey('wideShellPresentationSlot'),
      width: width * reveal,
      child: Stack(
        children: [
          ClipRect(
            child: OverflowBox(
              alignment: Alignment.centerRight,
              minWidth: width,
              maxWidth: width,
              child: SizedBox(
                width: width,
                child: IgnorePointer(
                  ignoring: reveal < .02,
                  child: Opacity(
                    opacity: reveal,
                    child: Transform.translate(
                      offset: Offset(32 * (1 - reveal), 0),
                      child: buildPresentedSurface(),
                    ),
                  ),
                ),
              ),
            ),
          ),
          ?_presentationResizeHandle(reveal, width),
        ],
      ),
    );
  }

  /// The tighter-width overlay slides from the right and resizes from its
  /// leading edge without changing the window's other panels.
  Widget buildFloatingPresentationSlot(double reveal) {
    final width = presentationWidth;
    return Positioned(
      top: 0,
      right: 0,
      bottom: 0,
      width: width,
      child: IgnorePointer(
        ignoring: reveal < .02,
        child: Opacity(
          opacity: reveal,
          child: Transform.translate(
            offset: Offset(width * (1 - reveal), 0),
            child: Stack(
              children: [
                Positioned.fill(child: buildPresentedSurface()),
                ?_presentationResizeHandle(reveal, width),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildChatPanel({bool compact = false, bool collapsed = false}) {
    final dapStore = DapBindingStore.instance;
    return ListenableBuilder(
      listenable: chatController,
      builder: (context, _) => ListenableBuilder(
        listenable: dapStore,
        builder: (context, _) => _chatPanel(
          dapBound: dapStore.boundSessionId != null,
          compact: compact,
          collapsed: collapsed,
        ),
      ),
    );
  }

  Widget _chatPanel({
    required bool dapBound,
    required bool compact,
    required bool collapsed,
  }) {
    // Section-specific chrome is data, not a chain of switches in the panel
    // assembly. Missing entries deliberately retain ChatListPanel's defaults.
    final titles = <WideShellSection, String>{
      WideShellSection.activity: context.l10n.wideNavActivity,
      WideShellSection.apps: context.l10n.appsGridTitle,
      WideShellSection.drive: context.l10n.drivePanelTitle,
    };
    // Apps has NO sidebar search (owner call: the launcher's header-reveal
    // search is the single apps search surface; a second field here was
    // redundant and confusing).
    final searchControllers = <WideShellSection, TextEditingController>{
      WideShellSection.activity: activitySearchController,
    };
    final searchHints = <WideShellSection, String>{
      WideShellSection.activity: context.l10n.activitySearchHint,
    };
    final searchCallbacks = <WideShellSection, ValueChanged<String>>{
      WideShellSection.activity: activityController.setSearch,
    };
    final bodyBuilders = <WideShellSection, Widget Function(double)>{
      WideShellSection.activity: _buildActivitySidebarBody,
      WideShellSection.apps: _buildAppsSidebarBody,
      WideShellSection.drive: buildDriveSidebarBody,
    };
    return ChatListPanel(
      controller: chatController,
      title: titles[section],
      compact: compact,
      selectedEntryId: _selectedChatPanelEntryId(),
      didOpen: (entry) =>
          entry.kind == ChatListEntryKind.localAgent &&
          widget.manager.active?.id == entry.id.value,
      hubBoundSessionId: dapBound
          ? DapBindingStore.instance.boundSessionId
          : null,
      networkManager: widget.networkSessions,
      iconResolver: folderIcons,
      networkMode: widget.networkMode,
      onOpen: openChatEntry,
      onNew: FaDuoControlRail.isActive(context)
          ? null
          : () => unawaited(newSession()),
      onProfile: openNarrowProfile,
      onBrandTap: headerBrandTap(ProductConfigScope.of(context)),
      onBrandLongPress: () => unawaited(mintSessionFromBrand()),
      onCollapse: () => updateShell(() {
        sidebarCollapsed = true;
        sidebarStateBeforePresentation = null;
      }),
      onLocalMenu: showChatEntryMenu,
      headerBottom: null,
      // The rail and narrow dock own the section/filter destinations. Only
      // the rail-independent collapsed desktop sidebar retains its toolbar.
      showFilterToolbar: collapsed,
      searchController: searchControllers[section],
      showSearch: section != WideShellSection.apps,
      searchFocusNode: section == WideShellSection.apps
          ? appLauncherController.searchFocusNode
          : null,
      searchHint: searchHints[section],
      onSearch: searchCallbacks[section],
      bodyKey: section == WideShellSection.chats
          ? null
          : ValueKey('wide-sidebar-${section.name}'),
      bodyBuilder: bodyBuilders[section],
    );
  }

  ChatEntryId? _selectedChatPanelEntryId() {
    final networkId = activeNetworkEntry?.id;
    if (networkId != null) return networkId;
    final sessionId = selectedSessionId;
    if (sessionId == null) return null;
    return ChatEntryId.local(sessionId);
  }

  Widget _buildActivitySidebarBody(double topPadding) {
    return ActivityListPanel(
      controller: activityController,
      compact: isNarrow,
      topPadding: topPadding,
      onSelect: isNarrow
          ? (_) => updateShell(() => narrowActivityDetailVisible = true)
          : null,
    );
  }

  Widget _buildAppsSidebarBody(double topPadding) {
    return ListenableBuilder(
      listenable: appLauncherController,
      builder: (context, _) => AppsDirectoryPanel(
        controller: appLauncherController,
        appsStore: appsStore,
        runningApps: [for (final presentation in runningApps) presentation.app],
        activeAppId: appPresentation?.app.id,
        env: widget.manager.env,
        showSearch: false,
        topPadding: topPadding,
        onOpenRunning: (app) => unawaited(activateRunningApp(app.id)),
      ),
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildCollapsedSidebarBody() {
    if (section == WideShellSection.settings) {
      return buildSettingsPanel(collapsed: true);
    }
    if (section == WideShellSection.activity) {
      // The avatar rail is the useful collapsed destination even when the
      // Running/Recent filter is momentarily empty. Expanded Activity keeps
      // its strict filter; collapsed Activity keeps local agents reachable.
      return ListenableBuilder(
        listenable: activityController,
        builder: (context, _) => _collapsedAvatarRail(),
      );
    }
    if (section == WideShellSection.apps) {
      return _buildCollapsedAppsBody();
    }
    return _collapsedAvatarRail();
  }

  Widget _buildCollapsedAppsBody() {
    return CollapsedAppsDirectory(
      controller: appLauncherController,
      runningApps: [for (final presentation in runningApps) presentation.app],
      activeAppId: appPresentation?.app.id,
      env: widget.manager.env,
      onOpenRunning: (app) => unawaited(activateRunningApp(app.id)),
    );
  }

  Widget _collapsedAvatarRail({Set<String>? localSessionIds}) {
    return SizedBox(
      key: const ValueKey('collapsedChatAvatarRail'),
      width: double.infinity,
      child: CollapsedChatAvatarList(
        controller: chatController,
        selectedEntryId:
            activeNetworkEntry?.id ??
            (selectedSessionId == null
                ? null
                : ChatEntryId.local(selectedSessionId!)),
        networkManager: widget.networkSessions,
        iconResolver: folderIcons,
        localOnly: section == WideShellSection.local,
        networkOnly: section == WideShellSection.chats && networksSurfaceOpen,
        localSessionIds: localSessionIds,
        onOpen: openCollapsedChatEntry,
      ),
    );
  }

  /// The Local section's sidebar: folder-first navigation (folders, then a
  /// folder's Telegram-style session list), shell-owned drill-down state.
  Widget buildLocalPanel({bool compact = false}) {
    return LocalSessionsPanel(
      controller: chatController,
      compact: compact,
      selectedFolderId: localFolderId,
      onSelectFolder: (folderId) => updateShell(() => localFolderId = folderId),
      selectedSessionId: selectedSessionId,
      onOpenSession: (entry) => unawaited(openLocalEntry(entry)),
      onLocalMenu: showChatEntryMenu,
      onNew: FaDuoControlRail.isActive(context)
          ? null
          : () => unawaited(newSession()),
      onCollapse: compact
          ? null
          : () => updateShell(() {
              sidebarCollapsed = true;
              sidebarStateBeforePresentation = null;
            }),
      iconResolver: folderIcons,
    );
  }
}
