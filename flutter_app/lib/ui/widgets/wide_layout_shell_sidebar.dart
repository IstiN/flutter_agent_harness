import 'dart:async';

import 'package:fa/ui/screens/app_launcher_screen.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
import 'wide_layout_shell_panels.dart';
import 'wide_layout_shell_networks.dart';
import 'wide_layout_shell_settings.dart';
import 'wide_layout_shell_narrow.dart';
import 'wide_layout_shell_voice_route.dart';

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellSidebar on WideLayoutShellState {
  Color _sidebarSurfaceColor(FahColors colors) =>
      FaDesignTokens.of(context).direction == FaVisualDirection.glass
      ? Colors.transparent
      : colors.panel;

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildSidebar(FahColors colors, {required bool collapsed}) {
    // SelectionContainer.disabled prevents macOS spell-check squiggly
    // underlines from appearing on sidebar text widgets. Section navigation
    // lives in the vertical rail; the sidebar is per-section content.
    return SelectionContainer.disabled(
      child: ColoredBox(
        color: _sidebarSurfaceColor(colors),
        child: Column(
          children: [
            if (collapsed && section != WideShellSection.settings)
              buildCollapsedChatHeader(),
            Expanded(
              child: collapsed
                  ? buildCollapsedSidebarBody()
                  : switch (section) {
                      WideShellSection.chats =>
                        networksSurfaceOpen && networksVisible
                            ? buildNetworksSidebar()
                            : buildChatPanel(collapsed: collapsed),
                      WideShellSection.activity ||
                      WideShellSection.apps ||
                      WideShellSection.drive => buildChatPanel(
                        collapsed: collapsed,
                      ),
                      WideShellSection.devices => buildDevicesPanel(),
                      WideShellSection.local => buildLocalPanel(),
                      WideShellSection.settings => buildSettingsPanel(),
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
  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildAppsArea() {
    // The nested Navigator ensures that calls to Navigator.of(context)
    // from within Apps (app launches via pushJsApp, the Settings tile)
    // push within the center surface rather than replacing the shell.
    //
    // The MOBILE launcher is the single panel implementation on every
    // form factor (drag&drop folders, live tiles, search, the Widgets /
    // Get widgets tabs); conversation UI stays in the shell's chat route.
    return Navigator(
      key: appsNavigatorKey,
      onGenerateRoute: (settings) => MaterialPageRoute(
        builder: (context) => AppLauncherScreen(
          manager: widget.manager,
          controller: appLauncherController,
          fullScreen: !isNarrow,
          // Files is a first-class tile again (owner call): the launcher
          // pruned it on every host, so macOS AND mobile lost the app.
          showFilesTile: true,
          filesRecentFolders: recentChatFolders,
          onProfile: openNarrowProfile,
          onBack: isNarrow ? null : () => selectSection(WideShellSection.chats),
          onOpenSettings: openSettings,
          registry: widget.registry,
          lastConnectionStore: widget.lastConnectionStore,
          layoutStore: widget.layoutStore,
          appsStore: appsStore,
          onOpenVoiceChat: openVoiceChatForActiveSession,
          tileEngineFactory: widget.tileEngineFactory,
          networkMode: isNarrow ? widget.networkMode : null,
          networkSessions: isNarrow ? widget.networkSessions : null,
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
