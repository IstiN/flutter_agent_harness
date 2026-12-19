import 'dart:async';

import 'package:path/path.dart' as p;

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/project_folder_channel.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/services/session_workspace_policy.dart';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show CwdOverrideEnv, Session, createSessionId;

import 'product_brand.dart';
import 'wide_layout_shell.dart';
import 'wide_layout_shell_session_lifecycle.dart';

/// Internal: shared across the wide_layout_shell facade files.
enum NewSessionFolderAction { current, choose, sandbox }

/// Internal: shared across the wide_layout_shell facade files.
final class NewSessionFolderSelection {
  /// Internal: shared across the wide_layout_shell facade files.
  const NewSessionFolderSelection(this.action, this.sessionName);

  final NewSessionFolderAction action;
  final String? sessionName;
}

/// Folder choice plus an optional app-local title. Naming deliberately does
/// not create or rewrite the JSONL session: the existing names overlay owns
/// this metadata and blank input keeps the derived title.
final class NewSessionFolderDialog extends StatefulWidget {
  /// Internal: shared across the wide_layout_shell facade files.
  const NewSessionFolderDialog({super.key, required this.mountedPath});

  /// Internal: shared across the wide_layout_shell facade files.
  final String? mountedPath;

  @override
  State<NewSessionFolderDialog> createState() => _NewSessionFolderDialogState();
}

final class _NewSessionFolderDialogState extends State<NewSessionFolderDialog> {
  final _nameController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  void _select(NewSessionFolderAction action) {
    final name = _nameController.text.trim();
    Navigator.pop(
      context,
      NewSessionFolderSelection(action, name.isEmpty ? null : name),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    /// Internal: shared across the wide_layout_shell facade files.
    final mountedPath = widget.mountedPath;
    return SimpleDialog(
      title: Text(l10n.newSessionFolderTitle),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
          child: TextField(
            key: const ValueKey('newSessionName'),
            controller: _nameController,
            autocorrect: false,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(labelText: l10n.sessionInfoNameLabel),
          ),
        ),
        SimpleDialogOption(
          key: const ValueKey('newSessionCurrentFolder'),
          onPressed: () => _select(NewSessionFolderAction.current),
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              mountedPath != null
                  ? l10n.newSessionCurrentFolder(p.basename(mountedPath))
                  : l10n.sessionFolderPersonal,
            ),
            subtitle: mountedPath != null ? Text(mountedPath) : null,
            leading: const Icon(Icons.folder_outlined),
          ),
        ),
        if (defaultProjectFolderOps() != null)
          SimpleDialogOption(
            key: const ValueKey('newSessionChooseFolder'),
            onPressed: () => _select(NewSessionFolderAction.choose),
            child: ListTile(
              title: Text(l10n.newSessionChooseFolder),
              leading: const Icon(Icons.create_new_folder_outlined),
            ),
          ),
        if (mountedPath == null)
          SimpleDialogOption(
            key: const ValueKey('newSessionSandboxFolder'),
            onPressed: () => _select(NewSessionFolderAction.sandbox),
            child: ListTile(
              title: Text(l10n.newSessionSandboxFolder),
              leading: const Icon(Icons.drive_file_rename_outline),
            ),
          ),
        // Explicit Create/Cancel (owner feedback: tapping a folder row
        // being the only way to actually create was not obvious). Create
        // uses the current folder with the typed name — same as the
        // current-folder option, now visible as a primary action.
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
          // OverflowBar (not a Row): narrow Duo dialogs wrap the buttons
          // instead of overflowing the right edge.
          child: OverflowBar(
            alignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              FaButton(
                key: const ValueKey('newSessionCancel'),
                variant: FaButtonVariant.ghost,
                label: l10n.commonCancel,
                onPressed: () => Navigator.pop(context),
              ),
              FaButton(
                key: const ValueKey('newSessionCreate'),
                label: l10n.networkCreate,
                onPressed: () => _select(NewSessionFolderAction.current),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Internal: shared across the wide_layout_shell facade files.
final class NewSandboxFolderDialog extends StatefulWidget {
  /// Internal: shared across the wide_layout_shell facade files.
  const NewSandboxFolderDialog({super.key});

  @override
  State<NewSandboxFolderDialog> createState() => _NewSandboxFolderDialogState();
}

final class _NewSandboxFolderDialogState extends State<NewSandboxFolderDialog> {
  final _controller = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _validate(String? value) {
    final name = value?.trim() ?? '';
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\')) {
      return context.l10n.newSessionSandboxNameError;
    }
    return null;
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.newSessionSandboxNameTitle),
      content: Form(
        key: _formKey,
        child: TextFormField(
          key: const ValueKey('newSessionSandboxName'),
          controller: _controller,
          autofocus: true,
          autocorrect: false,
          decoration: InputDecoration(
            labelText: l10n.newSessionSandboxNameLabel,
          ),
          validator: _validate,
          onFieldSubmitted: (_) => _submit(),
        ),
      ),
      actions: [
        FaButton(
          variant: FaButtonVariant.ghost,
          label: l10n.commonCancel,
          onPressed: () => Navigator.pop(context),
        ),
        FaButton(
          key: const ValueKey('newSessionCreateSandboxFolder'),
          label: l10n.newSessionCreate,
          onPressed: _submit,
        ),
      ],
    );
  }
}

/// Writes a title to the canonical JSONL `session_info` record and to the
/// fast local overlay. The overlay makes the current device repaint
/// immediately; the transcript is what Drive and another device can read.
Future<void> persistSessionTitle({
  required Session? session,
  required SessionNamesStore? names,
  required String sessionId,
  required String title,
}) async {
  final normalized = title.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  if (session != null) await session.appendSessionName(normalized);
  await names?.rename(sessionId, normalized.isEmpty ? null : normalized);
}

/// Session creation semantics shared by narrow and wide shells.
extension WideLayoutShellSessionActions on WideLayoutShellState {
  /// A picked/current mount is the session's project. Without one, stock Fa
  /// allocates a per-chat sandbox. A Drive product may explicitly opt into a
  /// shared workspace: every conversation then uses the same cwd, files and
  /// memory, matching one persistent local computer. Existing sessions adopt
  /// that root at runtime too; their historical metadata is never rewritten.
  Future<void> createSessionInChosenFolder(
    AgentService service,
    AgentConfig config, {
    String? sandboxFolderName,
    String? sessionName,
  }) async {
    final FlutterManagedSession created;
    final sharedWorkspace = SessionWorkspacePolicy.fromProduct(
      ProductConfigScope.of(context),
    ).sharedWorkspace;
    if (currentMountedPath(service.env) != null || sharedWorkspace) {
      created = await widget.manager.createSession(
        config: config,
        serviceFactory: () async => service.clone(),
      );
    } else {
      final folder = p.join(
        service.env.cwd,
        'chats',
        sandboxFolderName ?? createSessionId(),
      );
      (await service.env.createDir(folder)).getOrThrow();
      final sessionEnv = CwdOverrideEnv(service.env)..cwd = folder;
      created = await widget.manager.createSession(
        config: config,
        serviceFactory: () async => service.clone(envOverride: sessionEnv),
      );
    }
    final title = sessionName?.trim() ?? '';
    if (title.isNotEmpty) {
      final names =
          widget.sessionNamesStore ?? namesStore ?? service.namesStoreOverride;
      // Creation has already succeeded; never retry/clone a second session
      // for its title. The JSONL record is the cross-device source of truth.
      await created.service.materialiseSessionIfNeeded();
      await persistSessionTitle(
        session: created.service.session,
        names: names,
        sessionId: created.id,
        title: title,
      );
    }
    if (mounted && isNarrow) await pushNarrowChat();
  }
}
