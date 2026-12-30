// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Library for the center chat surface of wide_layout_shell.dart — the
// adaptive chat area with its opening indicator, quick-apps header toggle,
// active chat screen and empty placeholder — split out so the main file
// stays under the 2800-line guard.

import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/flutter_session_manager.dart';

import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa/ui/widgets/quick_model_chip.dart';
import 'package:fa/ui/widgets/subagent_chat_badge.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
import 'wide_layout_shell_session_lifecycle.dart';
import 'wide_layout_shell_voice_route.dart';
import 'wide_layout_shell_networks.dart';
import 'wide_layout_shell_narrow.dart';
import 'wide_layout_shell_session_info.dart';
import 'wide_layout_shell_presentation_surface.dart';

/// The chat area family: header/opening chrome around the selected
/// transcript plus the no-session placeholder.
extension WideLayoutShellChatArea on WideLayoutShellState {
  // ---------------------------------------------------------------------------
  // Chat (center)
  // ---------------------------------------------------------------------------

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildChatArea(
    FahColors colors, {
    bool narrowRoute = false,
    BuildContext? narrowChatContext,
  }) {
    final active = widget.manager.active;
    final networkEntry = activeNetworkEntry;
    final pendingOpen = pendingOpenId;
    // selectedSessionId already ignores a pending id whose row no longer
    // exists — an absent pending id must not keep masking the active chat.
    if (pendingOpen != null &&
        selectedSessionId == pendingOpen &&
        pendingOpen != active?.id &&
        networkEntry == null) {
      // The pending rail row already names the target. Never pair that
      // selection with the previous session's non-empty transcript: show a
      // target-only loading pane until the manager commits the same id.
      return _sessionOpeningIndicator(colors);
    }
    if (active == null && networkEntry == null) {
      return _buildPlaceholder(colors);
    }
    // Null (the inline wide center surface) resolves from the shell's own
    // context, exactly as before; the pushed narrow chat route passes its
    // route context so keyboard insets propagate (iOS keyboard contract).
    final chatMedia = narrowChatContext ?? context;
    return MediaQuery(
      // The ONE adaptive header (issue #225): the old session row
      // (folder + label + model chip) merged into the chat bar — the
      // shell hands the project identity + chip to the chat screen and
      // the chat renders everything in a single row above the
      // transcript. On macOS the traffic lights float over the bar, so
      // the header insets by the same top padding the session row used.
      //
      // iOS KEYBOARD CONTRACT: this override must track the AMBIENT
      // MediaQuery of where the chat actually renders. The narrow chat
      // route ([pushNarrowChat]) builds this widget inside a pushed
      // route; resolving [MediaQuery] from the shell's own context there
      // reads the covered route below, which only re-evaluates when the
      // SHELL rebuilds — the route's copy froze viewInsets at the
      // pre-keyboard values and the chat Scaffold never resized, leaving
      // the composer buried behind the iOS keyboard. Resolving from
      // [chatMedia] (the route's own context) registers the dependency
      // on the route, so keyboard-inset changes rebuild it.
      data: MediaQuery.of(chatMedia).copyWith(
        padding:
            MediaQuery.paddingOf(chatMedia) + _chatAreaTopInset(narrowRoute),
      ),
      child: networkEntry != null
          ? buildNetworkChatArea(networkEntry)
          : _buildChatScreen(colors, active!),
    );
  }

  /// While the rail names a pending target, the center shows only this
  /// loading state — never the previously active session's messages.
  Widget _sessionOpeningIndicator(FahColors colors) {
    return Center(
      child: SizedBox.square(
        key: const ValueKey('sessionOpeningIndicator'),
        dimension: 24,
        child: CircularProgressIndicator(strokeWidth: 2, color: colors.indigo),
      ),
    );
  }

  /// On macOS the traffic lights float over the bar, so the pushed narrow
  /// chat route insets the header by the same top padding the session row
  /// used.
  EdgeInsets _chatAreaTopInset(bool narrowRoute) {
    return EdgeInsets.only(
      top: WideLayoutShellState.isMacOS && narrowRoute ? 28 : 0,
    );
  }

  /// The active local session's chat screen with the wide shell's project
  /// identity, model chip and quick-apps toggle.
  Widget _buildChatScreen(FahColors colors, FlutterManagedSession active) {
    final parentSessionId = activeSubagentParentId;
    return ChatScreen(
      // A session switch must replace the transcript view state, not reuse
      // the previous session's synced rows/scroll while the new service
      // loads (delete fallback showed the deleted transcript under the new
      // highlighted row).
      key: ValueKey('chat-screen-${active.id}'),
      manager: widget.manager,
      sessionTitle: sessionDisplayTitle(),
      inputHeader: SubagentChatBadge(
        // The subagent badge above the composer (subagent sessions
        // owner pass): one compact icon with the running count;
        // tapping it opens the anchored picker popover. Rows run
        // the SAME open flow a chat list row uses, and mark the
        // row read. The live registry feed (SubagentManager handles +
        // events) feeds the running state: persisted session rows cannot
        // tell a background child from a finished one.
        controller: chatController,
        sessionId: active.id,
        onOpen: openLocalEntry,
        liveEvents: active.service.subagentManager?.events,
        liveHandles: () => active.service.subagentManager?.handles,
      ),
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
      uploadPicker: widget.uploadPicker,
      asr: widget.asr,
      asrTranscriber: widget.asrTranscriber,
      voiceLive: voiceLive,
      onVoicePanelRequest: () => openVoiceChatPanelFor(active.id),
      audioControllerFactory: widget.audioControllerFactory,
      videoControllerFactory: widget.videoControllerFactory,
      projectIcon: Icons.folder_outlined,
      projectIconColor: sessionHasFolder ? colors.indigo : colors.dim,
      projectLabel: sessionFolderLabel(),
      onProjectTap: openSessionInfoDialog,
      modelChip: QuickModelChip(
        key: const ValueKey('wideModelChip'),
        modelId: active.service.modelId,
        providerBaseUrl: active.service.activeBaseUrl,
        tooltip: context.l10n.chatModelSwitchTooltip,
        maxWidth: 240,
        onTap: () => openModelPicker(active),
        onLongPress: () => unawaited(openModelSettings(active.service)),
      ),
      onModelChipTap: () => openModelPicker(active),
      chipMenuLabel: active.service.modelId,
      onAppsToggle: _quickAppsToggle(),
      onBack: parentSessionId == null
          ? null
          : () => unawaited(revealSubagentParent()),
    );
  }

  /// The quick-apps toggle only rides the header while the vertical Duo
  /// rail is active AND apps are actually running.
  VoidCallback? _quickAppsToggle() {
    return FaDuoControlRail.isActive(context) && runningApps.isNotEmpty
        ? () => unawaited(showQuickApps())
        : null;
  }

  Widget _buildPlaceholder(FahColors colors) {
    return Center(
      child: Text(
        'No active session', // l10n:ignore
        style: TextStyle(color: colors.dim, fontSize: 14),
      ),
    );
  }
}
