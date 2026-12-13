import 'dart:async';

import 'package:flutter/services.dart' show HapticFeedback;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/attached_session_controller.dart';
import 'package:fa/services/cli_session_presence.dart';

import 'package:fa/ui/screens/attached_session_screen.dart';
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
  /// true = handled (the local clone path must not run).
  Future<bool> resetViaRelay(AgentService service) async {
    final relayReset = service.newSessionAction;
    if (relayReset == null) return false;
    await relayReset();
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
      final target = newSessionTarget;
      if (target == null) return;
      if (await resetViaRelay(target.service)) return;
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
  /// subagent, else null (subagent sessions owner pass). The persisted
  /// listing is the SAME source the chat projection derives `parentId`
  /// from, so the close flow and the projection always agree.
  String? get _activeSubagentParentId {
    final activeId = widget.manager.active?.id;
    if (activeId == null) return null;
    final metadata = persistedSessions
        .where((session) => session.id == activeId)
        .firstOrNull;
    if (metadata == null || !isSubagentSession(metadata)) return null;
    return subagentParentId(metadata);
  }

  /// The subagent chat's close (the narrow chat route's back): return to
  /// the PARENT session's chat — the active session switches in place and
  /// the still-open chat route rebuilds with the parent's transcript. A
  /// parent that is no longer openable (absent/ghost) leaves the pop to
  /// behave normally.
  Future<void> _revealSubagentParent() async {
    final parentId = _activeSubagentParentId;
    if (parentId == null) return;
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
                final interceptBack = _activeSubagentParentId != null;
                return PopScope(
                  canPop: !interceptBack,
                  onPopInvokedWithResult: (didPop, result) {
                    if (didPop) return;
                    unawaited(_revealSubagentParent());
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

  /// The wide shell's attach surface (#2138, contract pt 4): a
  /// live-lease open lands in the attached view — the transcript follows
  /// the JSONL 1:1 and the composer hands the message to the owner's
  /// mailbox — and a banner names the owner (host + pid). Zero bytes are
  /// ever written to the session file.
  Future<void> openAttachedSession(
    SessionMetadata metadata,
    SessionDrivenElsewhereException error,
  ) async {
    debugPrint(
      '[fah][shell] ${metadata.id} driven elsewhere '
      '(${error.ownerLabel}, pid ${error.lease.pid}) — attaching',
    );
    if (!mounted) return;
    final manager = widget.manager;
    final (root, slug) = sessionRootAndSlugForPath(
      defaultRoot: manager.sessionsRoot,
      sessionPath: metadata.path,
      fallbackCwd: metadata.cwd,
    );
    final transport = fileAttachTransport(
      env: manager.env,
      sessionsRoot: root,
      cwdSlug: slug,
      resolvePath: (_) async => metadata.path,
    );
    final controller = AttachedSessionController(
      sessionId: metadata.id,
      title: widget.sessionNamesStore?.titleFor(metadata.id) ?? metadata.id,
      transport: transport,
    );
    try {
      // A fullscreen route hid the whole shell: the user lost the chat list
      // and thought the sessions «не работают». The attached view is a
      // bounded dialog over the normal shell — the rail and the other
      // chats stay visible, and a click outside closes it.
      await showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: 'close attached session',
        pageBuilder: (dialogContext, _, __) => Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: 1100,
              maxHeight: 760,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: AttachedSessionScreen(
                controller: controller,
                ownerLease: error.lease,
              ),
            ),
          ),
        ),
      );
    } finally {
      // Success AND failure: a throw out of push must not leak the
      // transcript poller or the controller's subscription.
      controller.dispose();
      await transport.dispose();
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  void showLeaseRefused(SessionMetadata metadata, LeaseRefusedException e) {
    debugPrint('[fah][shell] ${metadata.id} lease refused: $e');
    if (!mounted) return;
    showFahErrorSnack(context, context.l10n.leaseUnverified);
  }
}
