import 'dart:async';

import 'package:flutter/services.dart'
    show Clipboard, ClipboardData;

import 'package:path/path.dart' as p;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';

import 'package:fa/ui/widgets/quick_model_chip.dart';
import 'package:fa/ui/screens/models_settings_page.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellSessionInfo on WideLayoutShellState {
  /// Session info dialog: the active session's name (renameable — same
  /// model flow the settings "Default chat model" row uses) — see
  /// [openQuickModelPicker].
  Future<void> openModelPicker(FlutterManagedSession session) async {
    final registry = widget.registry;
    if (registry == null) return;
    await openQuickModelPicker(
      context,
      service: session.service,
      registry: registry,
      lastConnectionStore: widget.lastConnectionStore,
    );
  }

  /// Session info dialog: the active session's name (renameable — same
  /// store the CLI's rename writes), its folder (read-only display: the
  /// folder is chosen at session creation, not switchable here), the
  /// restrict-access toggle, and the cross-instance mailbox address.
  Future<void> openSessionInfoDialog() async {
    final service = widget.manager.active?.service;
    if (service == null) return;
    final sessionId = service.currentSessionId;
    final names = widget.sessionNamesStore ?? namesStore;
    await showDialog<void>(
      context: context,
      builder: (_) => SessionInfoDialogControllerScope(
        initialText: sessionId == null ? '' : names?.titleFor(sessionId) ?? '',
        builder: (dialogContext, nameController) => _sessionInfoDialog(
          dialogContext,
          service,
          sessionId,
          names,
          nameController,
        ),
      ),
    );
  }

  /// The session info dialog: the active session's name (renameable —
  /// same store the CLI's rename writes), its folder (read-only display:
  /// the folder is chosen at session creation, not switchable here), the
  /// restrict-access toggle, and the cross-instance mailbox address.
  Widget _sessionInfoDialog(
    BuildContext dialogContext,
    AgentService service,
    String? sessionId,
    SessionNamesStore? names,
    TextEditingController nameController,
  ) => AlertDialog(
    title: Text(dialogContext.l10n.workspaceDialogTitle),
    content: _sessionInfoContent(
      dialogContext,
      service,
      sessionId,
      names,
      nameController,
    ),
    actions: _sessionInfoActions(
      dialogContext,
      service,
      sessionId,
      names,
      nameController,
    ),
  );
  Widget _sessionInfoContent(
    BuildContext dialogContext,
    AgentService service,
    String? sessionId,
    SessionNamesStore? names,
    TextEditingController nameController,
  ) {
    final l10n = dialogContext.l10n;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Session name (rename): the same store the CLI's rename
        // writes, so a title set here shows in `fa --resume` too.
        if (sessionId != null && names != null)
          ..._sessionInfoNameSection(l10n, names, sessionId, nameController),
        ..._sessionInfoFolderSections(dialogContext, service, l10n),
        // Cross-instance messaging address — other instances of Fa
        // (the CLI, a phone, another Mac window) can deliver an
        // `agent_message` to this exact session by addressing
        // `<sessionId>/main` over the shared messaging root.
        const SizedBox(height: 16),
        const Divider(height: 1),
        const SizedBox(height: 12),
        Text(
          l10n.workspaceDialogMailbox,
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          mailboxAddress(service),
          style: Theme.of(dialogContext).textTheme.bodyMedium,
        ),
        const SizedBox(height: 4),
        Text(
          l10n.workspaceDialogMailboxHint,
          style: Theme.of(dialogContext).textTheme.bodySmall,
        ),
      ],
    );
  }

  List<Widget> _sessionInfoNameSection(
    AppLocalizations l10n,
    SessionNamesStore names,
    String sessionId,
    TextEditingController nameController,
  ) => [
    Text(
      l10n.sessionInfoNameLabel,
      style: const TextStyle(fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: 4),
    TextField(
      controller: nameController,
      decoration: InputDecoration(
        hintText: l10n.sidebarRenameHint,
        isDense: true,
      ),
      onSubmitted: (value) => saveSessionName(names, sessionId, value),
    ),
    const SizedBox(height: 12),
  ];

  /// The current-folder label plus, when the session has one, its host
  /// path and the restrict-tools toggle.
  List<Widget> _sessionInfoFolderSections(
    BuildContext dialogContext,
    AgentService service,
    AppLocalizations l10n,
  ) {
    final sessionFolder = service.currentSessionCwd;
    return [
      Text(
        l10n.workspaceDialogCurrentFolder,
        style: const TextStyle(fontWeight: FontWeight.w600),
      ),
      const SizedBox(height: 4),
      Text(
        sessionHasFolder && sessionFolder != null
            ? p.basename(sessionFolder)
            : l10n.workspaceDialogPersonal,
        style: Theme.of(dialogContext).textTheme.bodyMedium,
      ),
      if (sessionHasFolder && sessionFolder != null)
        ..._sessionInfoFolderDetails(
          dialogContext,
          service,
          l10n,
          sessionFolder,
        ),
    ];
  }

  List<Widget> _sessionInfoFolderDetails(
    BuildContext dialogContext,
    AgentService service,
    AppLocalizations l10n,
    String sessionFolder,
  ) => [
    const SizedBox(height: 2),
    Text(
      l10n.workspaceDialogHostPath,
      style: Theme.of(dialogContext).textTheme.bodySmall,
    ),
    const SizedBox(height: 2),
    Text(sessionFolder, style: Theme.of(dialogContext).textTheme.bodySmall),
    const SizedBox(height: 8),
    // 'Restrict tools to this folder' — gates read/write/bash
    // outside the session's folder root.
    sessionInfoRestrictTile(dialogContext, service, l10n),
  ];
  List<Widget> _sessionInfoActions(
    BuildContext dialogContext,
    AgentService service,
    String? sessionId,
    SessionNamesStore? names,
    TextEditingController nameController,
  ) {
    final l10n = dialogContext.l10n;
    return [
      if (sessionId != null && names != null)
        TextButton(
          onPressed: () =>
              saveSessionName(names, sessionId, nameController.text),
          child: Text(l10n.settingsSaveButton),
        ),
      TextButton(
        onPressed: () async {
          final address = mailboxAddress(service);
          await Clipboard.setData(ClipboardData(text: address));
          if (!dialogContext.mounted) return;
          showFahSnack(dialogContext, l10n.workspaceDialogMailboxCopied);
        },
        child: Text(l10n.workspaceDialogMailboxCopy),
      ),
      TextButton(
        onPressed: () => Navigator.pop(dialogContext),
        child: Text(l10n.workspaceDialogClose),
      ),
    ];
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openModelSettings(AgentService service) async {
    await pushFaPage<void>(
      context,
      ModelsSettingsPage(
        service: service,
        registry: widget.registry,
        lastConnectionStore: widget.lastConnectionStore,
      ),
    );
  }
}
