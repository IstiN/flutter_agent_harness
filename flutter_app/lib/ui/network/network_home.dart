// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/network/device_connector_service.dart';
import 'package:fa/network/fa_network_client.dart';
import 'package:fa/network/network_mode.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/ui/network/channel_rail.dart';
import 'package:fa/ui/network/network_center.dart';
import 'package:fa/ui/network/network_chat_page.dart';
import 'package:fa/ui/network/network_mode_chip.dart';
import 'package:fa/ui/network/networks_sidebar.dart';
import 'package:fa/ui/network/quick_switcher.dart';
import 'package:fa/ui/widgets/fa_mark.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart' show faIsMacOSDesktop;

/// The NARROW network-mode surface (issue #955), swapped in by
/// `faHomeScreen` when the mode controller says [AppMode.network] (wide
/// desktops never see this page — the [WideLayoutShell] swaps its sidebar
/// and center in place instead):
///
/// - no network selected → the network picker ([NetworksSidebar]:
///   memberships, search, join/create, wallet menu) — this IS the first
///   screen, there is no identity onboarding gate (identity is created
///   lazily at join/send);
/// - network selected → the channel rail, with a back button to the
///   picker;
/// - channel selected → [NetworkChatPage].
///
/// The header always carries the [NetworkModeChip] (the way back to the
/// local surface).
class NetworkHomePage extends StatefulWidget {
  const NetworkHomePage({
    super.key,
    required this.controller,
    required this.manager,
    this.deviceConnector,
  });

  /// The mode navigation state machine.
  final NetworkModeController controller;

  /// The session manager (wallet, memberships, live sessions).
  final NetworkSessionManager manager;

  /// An app-scope device connector injected by the host (issue #2062
  /// chunk 16: the wide shell owns ONE instance and shares it, AC1).
  /// When null the page creates its own for standalone use (legacy
  /// narrow embedding).
  final DeviceConnectorService? deviceConnector;

  @override
  State<NetworkHomePage> createState() => _NetworkHomePageState();
}

class _NetworkHomePageState extends State<NetworkHomePage> {
  /// The process-shared device connector this page CLAIMED (issue #2062):
  /// only when the host injected none (standalone use) — with an injected
  /// instance the shell keeps ownership and disposal (chunk 16, AC1 single
  /// socket). Claimed through [DeviceConnectorService.claimShared]: the
  /// page reuses the shell's connector for the same session manager
  /// instead of dialing a second upstream under one device (contract §10).
  DeviceConnectorService? _claimedConnector;

  /// The connector the sidebar panel renders: injected, else claimed.
  DeviceConnectorService? get _deviceConnector =>
      widget.deviceConnector ?? _claimedConnector;

  @override
  void initState() {
    super.initState();
    if (widget.deviceConnector == null) {
      _claimedConnector = DeviceConnectorService.claimShared(
        widget.manager,
        () => DeviceConnectorService(sessionManager: widget.manager),
      )..start();
    }
    widget.controller.addListener(_ensureSession);
    widget.manager.addListener(_onChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureSession());
  }

  @override
  void dispose() {
    widget.controller.removeListener(_ensureSession);
    widget.manager.removeListener(_onChanged);
    unawaited(_claimedConnector?.release());
    _claimedConnector = null;
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// A restored selection (boot relaunch) has no live session — silently
  /// re-join with the wallet password. Fire-and-forget; failures surface
  /// as a snackbar and leave the picker reachable.
  Future<void> _ensureSession() async {
    try {
      await ensureNetworkSession(widget.controller, widget.manager);
    } on Object catch (e) {
      // Both a session StateError and a transport FaNetworkException
      // surface the same snack; anything else shows its toString.
      final message = switch (e) {
        StateError(:final message) => message,
        FaNetworkException(:final message) => message,
        _ => '$e',
      };
      if (mounted) showFahErrorSnack(context, message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    final networkId = widget.controller.networkId;
    final channelId = widget.controller.channelId;
    return NetworkQuickSwitcher(
      controller: widget.controller,
      manager: widget.manager,
      child: Scaffold(
        backgroundColor: colors.bg,
        body: SafeArea(
          child: Column(
            children: [
              _buildHeader(colors, networkId, channelId),
              Divider(height: 1, color: colors.border),
              Expanded(child: _buildContent(networkId, channelId)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(FahColors colors, String? networkId, String? channelId) {
    final wallet = widget.manager.wallet;
    final networkName = networkId == null
        ? null
        : (wallet.networks[networkId]?.name ?? networkId);
    return Padding(
      // macOS: the traffic lights float over the window's top strip
      // (fullSizeContentView) — clear them exactly like the local shell's
      // sidebar header does.
      padding: EdgeInsets.fromLTRB(8, faIsMacOSDesktop ? 32 : 8, 12, 8),
      child: Row(
        children: [
          if (networkId != null)
            IconButton(
              key: const ValueKey('networkBack'),
              icon: const Icon(Icons.arrow_back, size: 20),
              tooltip: context.l10n.networkBackTooltip,
              onPressed: () => unawaited(
                channelId != null
                    ? widget.controller.backToChannels()
                    : widget.controller.backToNetworks(),
              ),
            )
          else
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 8),
              child: FaBrandTile(size: 24),
            ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              networkName ?? context.l10n.networkNetworksTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 8),
          NetworkModeChip(
            controller: widget.controller,
            manager: widget.manager,
          ),
        ],
      ),
    );
  }

  Widget _buildContent(String? networkId, String? channelId) {
    if (networkId == null) {
      // The network picker — the first screen of the narrow flow.
      return NetworksSidebar(
        controller: widget.controller,
        manager: widget.manager,
        deviceConnector: _deviceConnector,
      );
    }
    final session = widget.manager.sessions[networkId];
    if (session == null) {
      // A restored selection waiting for the silent resume — or an
      // account-synced membership without a stored password (join once),
      // which routes through the shared pane instead of a dead-end
      // spinner.
      if (widget.manager.wallet.networks[networkId]?.password == null) {
        return NetworkNeedsPasswordPane(
          controller: widget.controller,
          manager: widget.manager,
          networkId: networkId,
        );
      }
      return const Center(child: CircularProgressIndicator());
    }
    return channelId == null
        ? ChannelRail(controller: widget.controller, manager: widget.manager)
        : NetworkChatPage(
            controller: widget.controller,
            manager: widget.manager,
          );
  }
}
