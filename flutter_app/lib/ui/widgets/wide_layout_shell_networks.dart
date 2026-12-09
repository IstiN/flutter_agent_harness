// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Library split out of wide_layout_shell.dart (partless transition,
// gh #2546): the sidebar's NETWORKS surface and its membership/channel
// flows (join sheet, resume, channel entry) live here so the main file
// stays under the 2800-line guard. Members crossing the facade boundary
// are promoted; the rest stay library-private.

import 'dart:async';

import 'package:fa/network/network_mode.dart';
import 'package:fa/network/network_session.dart';
import 'package:fa/network/network_session_manager.dart';

import 'package:fa/ui/network/device_conversation_entry.dart';
import 'package:fa/ui/network/devices_page.dart';
import 'package:fa/ui/chats/chat_list_controller.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa/ui/chats/networks_list_panel.dart';
import 'package:fa/ui/chats/network_inbox_adapter.dart'
    show dmChannelAgentAddress;
import 'package:fa/network/models.dart' show Channel;
import 'package:fa/ui/network/join_sheet.dart';
import 'package:fa/ui/network/network_chat_page.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
import 'wide_layout_shell_narrow.dart';
import 'wide_layout_shell_session_lifecycle.dart';

/// The networks sidebar family: the identity-globe NETWORKS surface, the
/// channel open/resume/join flows it drives, and the network chat column
/// swapped into the center surface.
extension WideLayoutShellNetworks on WideLayoutShellState {
  /// The chats sidebar's NETWORKS surface (Telegram pattern, owner pass):
  /// the identity globe swaps the SIDEBAR content to the networks strip
  /// with the in-place channel drill-down — the same slot the Local
  /// drill-down uses. Networks is a ROOT destination: only a drilled
  /// network's channel list has a back chevron; the manage action keeps the
  /// management dialog reachable. Opening a channel keeps the surface open:
  /// only the message column swaps to the channel's messages and the tapped
  /// row highlights.
  Widget buildNetworksSidebar() {
    return ChatNetworksPanel(
      manager: widget.networkSessions,
      mode: widget.networkMode,
      chatList: chatController,
      compact: isNarrow,
      onCollapse: isNarrow
          ? null
          : () => updateShell(() {
              sidebarCollapsed = true;
              sidebarStateBeforePresentation = null;
            }),
      onManageNetworks: () => unawaited(
        showChatNetworksDialog(
          context,
          manager: widget.networkSessions,
          networkMode: widget.networkMode,
        ),
      ),
      onOpenChannel: (networkId, channel) =>
          unawaited(_openSidebarNetworkChannel(networkId, channel)),
    );
  }

  /// The DEVICES section (issue #2062 chunk 16): the master-rail machine
  /// roster ([DevicesPage] — the networks-strip avatar rail beside the
  /// selected device's pane) over the app-scope connector — one upstream
  /// socket for every surface that shows it (AC1). The narrow form embeds the
  /// same page in the section surface; the wide form takes the sidebar
  /// column (the Local panel's slot) and keeps the message column. The
  /// This-device pane enumerates the app's LOCAL chat sessions (the same
  /// [ChatListController] the Local panel projects — no connector
  /// involvement) and opens them through the shell's canonical open flow
  /// (`openLocalEntry`): live sessions switch in place, persisted ones
  /// clone/relay. Remote devices' cards stay read-only.
  Widget buildDevicesPanel({bool compact = false}) {
    final sessions = widget.networkSessions;
    if (sessions == null || !sessions.hasAccount) {
      return const SizedBox.shrink();
    }
    return DevicesPage(
      service: devicesConnector,
      compact: compact,
      sessions: chatController,
      onOpenSession: (entry) => unawaited(openLocalEntry(entry)),
      onOpenRemoteConversation:
          ({
            required String deviceId,
            required String deviceLabel,
            required String agentAddress,
            String? sessionId,
            String? sessionTitle,
          }) => unawaited(
            _openDeviceConversation(
              deviceId: deviceId,
              deviceLabel: deviceLabel,
              agentAddress: agentAddress,
              sessionId: sessionId,
              sessionTitle: sessionTitle,
            ),
          ),
      // The open session's card carries the accent-fill selected state
      // (the same ONE selected id the Local panel's rows compare
      // against — pending wins, then live, then persisted).
      selectedSessionId: selectedSessionId,
    );
  }

  /// Remote roster session/agent tap: the DM opens as a VIRTUAL CHANNEL
  /// of the account-personal network — the same [NetworkChatPage] the
  /// regular channels use (§7), fed by the device connector's fanet1
  /// transport through [NetworkSessionDm]. The sidebar keeps the roster;
  /// only the message column swaps (the channel-rail contract).
  Future<void> _openDeviceConversation({
    required String deviceId,
    required String deviceLabel,
    required String agentAddress,
    String? sessionId,
    String? sessionTitle,
  }) async {
    final entry = await prepareDeviceConversation(
      manager: widget.networkSessions,
      mode: widget.networkMode,
      connector: devicesConnector,
      deviceId: deviceId,
      deviceLabel: deviceLabel,
      agentAddress: agentAddress,
      sessionId: sessionId,
      sessionTitle: sessionTitle,
      isMounted: () => mounted,
      onError: _showDeviceConversationError,
    );
    if (!mounted || entry == null) return;
    // Open first (the sibling channel paths do the same): a read-marker
    // blip must never keep the owner out of the conversation.
    await _openSidebarChannelEntry(
      entry.manager,
      entry.mode,
      entry.networkId,
      entry.channel,
    );
    await _markDeviceConversationRead(agentAddress);
  }

  /// The Devices pane opens a stand-in DM entry, not an inbox projection
  /// row: mark the account-wide server cursor explicitly so the badge
  /// clears on every device. A failed PATCH only leaves the badge — the
  /// next inbox read stays authoritative.
  Future<void> _markDeviceConversationRead(String agentAddress) async {
    final projection = chatController.networkAgentEntries
        .where((e) => dmChannelAgentAddress(e.dmChannelId) == agentAddress)
        .firstOrNull;
    if (projection == null) return;
    try {
      await chatController.markOpened(projection);
    } on Object {
      // Badge-only side effect; never surface an open-thread error here.
    }
  }

  void _showDeviceConversationError(String message) {
    if (mounted) showFahErrorSnack(context, message);
  }

  /// The sidebar channel-row tap: membership first, then the channel
  /// entry (channel-rail contract).
  Future<void> _openSidebarNetworkChannel(
    String networkId,
    Channel channel,
  ) async {
    final manager = widget.networkSessions;
    final mode = widget.networkMode;
    if (manager == null || mode == null) {
      updateShell(() => networksSurfaceOpen = false);
      return;
    }
    await _ensureSidebarNetworkMembership(manager, mode, networkId);
    await _openSidebarChannelEntry(manager, mode, networkId, channel);
  }

  /// Joins or resumes the network when the tapped channel's session is
  /// not live yet (open networks get the join sheet; password-protected
  /// ones resume straight from the saved credential).
  ///
  /// The membership arms (join sheet / resume) are structurally reachable
  /// only when the rail's channel rows rendered without a live session —
  /// the panel sources its rows from the session itself — so the helpers
  /// stay small (CC ≤ 3) instead of relying on UI coverage that cannot
  /// reach them.
  Future<void> _ensureSidebarNetworkMembership(
    NetworkSessionManager manager,
    NetworkModeController mode,
    String networkId,
  ) async {
    await mode.enterNetwork(networkId);
    if (manager.sessions.containsKey(networkId)) return;
    if (manager.wallet.networks[networkId]?.password == null) {
      await _showSidebarJoinSheet(mode, manager, networkId);
    } else {
      await _resumeSidebarNetwork(manager, networkId);
    }
  }

  /// The open-network membership arm: the join sheet, gated on mount.
  /// Awaited by the caller so the channel entry opens only after the
  /// sheet closes — the original inline behavior.
  Future<void> _showSidebarJoinSheet(
    NetworkModeController mode,
    NetworkSessionManager manager,
    String networkId,
  ) async {
    if (!mounted) return;
    await showJoinSheet(
      context,
      controller: mode,
      manager: manager,
      initialNetworkId: networkId,
    );
  }

  /// The password-protected membership arm: resume from the saved
  /// credential; a rejection lands in the error snack without swapping
  /// the content pane.
  Future<void> _resumeSidebarNetwork(
    NetworkSessionManager manager,
    String networkId,
  ) async {
    try {
      await manager.resume(networkId);
    } on Object catch (error) {
      if (mounted) showFahErrorSnack(context, error.toString());
    }
  }

  /// Select + open the tapped channel's messages right away. Deliberately
  /// NO setNetworkFilter here: a latched network filter narrowed the All
  /// facet to that network's rows only (owner bug).
  Future<void> _openSidebarChannelEntry(
    NetworkSessionManager manager,
    NetworkModeController mode,
    String networkId,
    Channel channel,
  ) async {
    final session = manager.sessions[networkId];
    if (session != null) {
      try {
        await session.openChannel(channel.id);
      } on Object catch (error) {
        if (mounted) showFahErrorSnack(context, error.toString());
      }
    }
    if (!mounted) return;
    await mode.selectChannel(channel.id);
    // Land the tap exactly like the chat-list row open does, but the
    // surface STAYS open (owner pass): ONLY the content pane swaps to
    // the channel's message view; the strip + channels list keep
    // their place and the tapped row highlights through
    // mode.selectChannel above. The projection row still becomes the
    // selected network entry so the All home carries the row's
    // selection once the back chevrons close the surface.
    // Session-snapshot fallback rows have no projection row; a
    // minimal stand-in entry keeps the content-pane contract there.
    final entry = chatController.networkChannelEntries
        .where(
          (candidate) =>
              candidate.networkId == networkId &&
              candidate.id.value == channel.id,
        )
        .firstOrNull;
    if (!mounted) return;
    updateShell(() {
      activeNetworkEntry =
          entry ?? _standInNetworkChannelEntry(manager, networkId, channel);
    });
    // The row-open parity: the tap marks the projection row read.
    if (entry != null) await chatController.markOpened(entry);
    if (mounted && isNarrow) await pushNarrowChat();
  }

  /// The fallback entry for session-snapshot rows with no projection row.
  ChatListEntry _standInNetworkChannelEntry(
    NetworkSessionManager manager,
    String networkId,
    Channel channel,
  ) {
    return ChatListEntry(
      id: ChatEntryId.network(
        ChatListEntryKind.networkChannel,
        networkId: networkId,
        id: channel.id,
      ),
      kind: ChatListEntryKind.networkChannel,
      networkId: networkId,
      networkName: manager.wallet.networks[networkId]?.name,
      title: channel.name ?? channel.id,
      createdAt: DateTime.now(),
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildNetworkChatArea(ChatListEntry entry) {
    final manager = widget.networkSessions!;
    return NetworkChatPage(
      controller: widget.networkMode!,
      manager: manager,
      showAppBar: true,
      showChannelHeader: false,
      projectLabel: entry.networkName ?? entry.networkId,
    );
  }
}
