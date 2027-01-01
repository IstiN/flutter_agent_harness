import 'dart:async';

import 'package:flutter/services.dart' show HapticFeedback;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/project_mount_flow.dart';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show SessionMetadata, isSubagentSession, subagentParentId;

import 'wide_layout_shell.dart';
import 'wide_layout_shell_chat_area.dart';
import 'wide_layout_shell_session_actions.dart';

typedef SandboxNameSessionName = ({String? sandboxName, String? sessionName});

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellSessionLifecycle on WideLayoutShellState {
  /// Runs the relay's new-session action when the surface has one;
  /// true = handled (the local clone path must not run). A structured
  /// busy rejection ([RelaySessionBusyError], gh-2796 E6) surfaces as a
  /// visible snack — the running transcript is preserved, never silently
  /// opened onto itself or cloned locally.
  Future<bool> resetViaRelay(AgentService service) async {
    final relayReset = service.newSessionAction;
    if (relayReset == null) return false;
    try {
      await relayReset();
    } on RelaySessionBusyError {
      if (mounted) {
        showFahErrorSnack(context, context.l10n.sessionBusyTurn);
      }
    }
    return true;
  }

  /// New session: asks which folder it belongs to first — the current
  /// folder (the active mount), a freshly picked Files folder, or a named
  /// folder inside the Personal sandbox. Null = aborted, no session.
  Future<SandboxNameSessionName?> pickNewSessionFolder(
    AgentService service,
  ) async {
    final selection = await showDialog<NewSessionFolderSelection>(
      context: context,
      builder: (_) => NewSessionFolderDialog(mountedPath: mountedPath),
    );
    if (selection == null || !mounted) return null;
    final sessionName = selection.sessionName;
    switch (selection.action) {
      case NewSessionFolderAction.current:
        return (sandboxName: null, sessionName: sessionName);
      case NewSessionFolderAction.choose:
        return await _applyPickedMount(service)
            ? (sandboxName: null, sessionName: sessionName)
            : null;
      case NewSessionFolderAction.sandbox:
        final name = await _askNewSandboxFolderName();
        return name == null
            ? null
            : (sandboxName: name, sessionName: sessionName);
    }
  }

  Future<String?> _askNewSandboxFolderName() => showDialog<String>(
    context: context,
    builder: (_) => const NewSandboxFolderDialog(),
  );

  /// The native Files/macOS folder picker: applies the picked mount to the
  /// whole app (like the info dialog's change button); false = cancelled.
  Future<bool> _applyPickedMount(AgentService service) async {
    final l10n = context.l10n;
    final String? picked;
    try {
      picked = await pickAndApplyProjectMount(
        env: service.env,
        onApplied: () => service.refreshProjectMountPrompt(),
        onAccessDenied: () {
          if (mounted) {
            showFahErrorSnack(context, l10n.filesFolderAccessDenied);
          }
        },
      );
    } on Object catch (e) {
      _showMountPickerError(l10n, e);
      return false;
    }
    return picked != null;
  }

  /// The mount picker's failure snack (picker channel unavailable etc.)
  /// — only while the shell lives (gh-1848 split).
  void _showMountPickerError(AppLocalizations l10n, Object error) {
    if (mounted) {
      showFahErrorSnack(context, l10n.filesFolderPickerError(error.toString()));
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> mintSessionFromBrand() async {
    if (mintingFromBrand) return;
    mintingFromBrand = true;
    try {
      // gh-2796 AC5/AC6: relay-first, before any config gate — the brand
      // long-press on the extension panel is `session_new` even with no
      // provider configured.
      final active = widget.manager.active?.service;
      if (active != null && await resetViaRelay(active)) return;
      final target = newSessionTarget;
      if (target == null) return;
      // Fire-and-forget: the ack is flow control for nobody.
      unawaited(HapticFeedback.mediumImpact());
      await createSessionInChosenFolder(target.service, target.config);
    } on Object catch (error) {
      // The long-press fires through unawaited(...) — a raw clone or
      // initialize failure would surface as an unhandled zone error with
      // zero user feedback (review #1144 follow-up). Log + snack; the
      // active session stays untouched.
      AppLog.i('sessions', 'Fa-brand mint failed: $error');
      if (mounted) {
        showFahErrorSnack(context, context.l10n.sessionMintFailed);
      }
    } finally {
      mintingFromBrand = false;
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openNarrowLiveSession(String sessionId) async {
    await openLiveSession(sessionId);
    if (mounted) await pushNarrowChat();
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openNarrowPersistedSession(SessionMetadata metadata) async {
    await openPersistedSession(metadata);
    if (!mounted) return;
    if (widget.manager.active?.id == metadata.id ||
        pendingOpenId == metadata.id) {
      await pushNarrowChat();
    }
  }

  /// The parent session id when the ACTIVE session is a persisted
  /// subagent or voice-call child session, else null. Internal: shared
  /// across the wide_layout_shell facade files.
  String? get activeSubagentParentId {
    final activeId = widget.manager.active?.id;
    if (activeId == null) return null;
    final metadata = persistedSessions
        .where((session) => session.id == activeId)
        .firstOrNull;
    if (metadata != null && isSubagentSession(metadata)) {
      final parent = subagentParentId(metadata);
      if (parent != null) return parent;
    }
    final entry = chatController.localEntryFor(activeId);
    if ((entry?.isSubagent ?? false) && entry?.parentId != null) {
      return entry!.parentId;
    }
    if (activeId.startsWith('voice-') &&
        voiceReturnSessionId != null &&
        voiceReturnSessionId != activeId) {
      return voiceReturnSessionId;
    }
    return null;
  }

  /// Returns from a voice/subagent child session to its parent main
  /// session. Internal: shared across the wide_layout_shell facade files.
  Future<void> revealSubagentParent() async {
    final parentId = activeSubagentParentId;
    if (parentId == null) return;
    debugPrint(
      '[voice] back to parent session: '
      '${widget.manager.active?.id} -> $parentId',
    );
    voiceReturnSessionId = null;
    final live = widget.manager.sessions
        .where((session) => session.id == parentId)
        .firstOrNull;
    if (live != null) {
      await openLiveSession(parentId);
      return;
    }
    final persisted = persistedSessions
        .where((session) => session.id == parentId)
        .firstOrNull;
    if (persisted != null) {
      await openPersistedSession(persisted);
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> pushNarrowChat() async {
    final service = widget.manager.active?.service;
    if ((service == null && activeNetworkEntry == null) ||
        narrowChatRouteVisible) {
      return;
    }
    narrowChatRouteVisible = true;
    final route = MaterialPageRoute<void>(
      builder: (routeContext) => service == null
          ? buildChatArea(
              FahColors.of(routeContext),
              narrowRoute: true,
              // The chat's MediaQuery override resolves from the ROUTE's
              // context so keyboard-inset changes rebuild it (iOS resize).
              narrowChatContext: routeContext,
            )
          : ListenableBuilder(
              // The route tracks the MANAGER too: an active-session switch
              // under an open route (the subagent chips, or the subagent
              // close returning to its parent) must rebuild the chat area
              // around the new active session — the captured service alone
              // never notifies on a switch.
              listenable: Listenable.merge([service, widget.manager]),
              builder: (routeContext, _) {
                // The subagent chat's back is intercepted INSIDE the
                // rebuild: the predicate re-evaluates on every manager
                // notification (active-session switches), so once the
                // parent takes over, back pops normally.
                final interceptBack = activeSubagentParentId != null;
                return PopScope(
                  canPop: !interceptBack,
                  onPopInvokedWithResult: (didPop, result) {
                    if (didPop) return;
                    unawaited(revealSubagentParent());
                  },
                  child: buildChatArea(
                    FahColors.of(routeContext),
                    narrowRoute: true,
                    // The chat's MediaQuery override resolves from the
                    // ROUTE's context so keyboard-inset changes rebuild it
                    // (iOS resize).
                    narrowChatContext: routeContext,
                  ),
                );
              },
            ),
    );
    narrowChatRoute = route;
    try {
      await Navigator.of(context).push(route);
    } finally {
      narrowChatRouteVisible = false;
      if (identical(narrowChatRoute, route)) narrowChatRoute = null;
    }
  }

  /// The open fallback when the service holds no clonable config.
  AgentConfig fallbackCloneConfig(AgentService service) => AgentConfig(
    providerKind: service.providerKind,
    modelId: service.modelId,
    baseUrl: '',
    apiKey: '',
  );

  /// Internal: shared across the wide_layout_shell facade files.
  void showSessionTooLarge(SessionMetadata metadata) {
    if (!mounted) return;
    final sizeMb = (metadata.sizeBytes ?? 0) / (1024 * 1024);
    showFahErrorSnack(
      context,
      context.l10n.sessionTooLargeTitle(sizeMb.toStringAsFixed(0)),
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  void showLeaseRefused(SessionMetadata metadata, LeaseRefusedException e) {
    debugPrint('[fah][shell] ${metadata.id} lease refused: $e');
    if (!mounted) return;
    showFahErrorSnack(context, context.l10n.leaseUnverified);
  }
}
