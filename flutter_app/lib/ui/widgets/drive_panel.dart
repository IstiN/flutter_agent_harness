// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

/// The drive panel UI slot (gh-2573): list/folders, upload, download,
/// delete, quota bar, sync-state chips, conflict both-versions rows,
/// offline state + retry. Mounted by the app shell ONLY when the product
/// profile enables the drive feature — stock Fa never builds this widget.
///
/// Presentation-only: every state comes from the [DrivePanelController]
/// (local-first, truthful sync states). Byte transfers are injected —
/// [onUpload] hands picked files to the shell, downloads finish through
/// [onDownloaded] so hosts decide where bytes land.
final class DrivePanel extends StatelessWidget {
  const DrivePanel({
    required this.controller,
    this.onUpload,
    this.onDownloaded,
    this.onSignIn,
    this.topPadding = 0,
    super.key,
  });

  final DrivePanelController controller;

  /// Shell-invoked upload affordance (system picker → controller staging);
  /// null hides the upload buttons (read-only hosts).
  final VoidCallback? onUpload;

  /// Receives downloaded bytes (name + payload); the shell persists them
  /// (save dialog / browser download) and reports the outcome itself.
  final Future<bool> Function(String name, Uint8List bytes)? onDownloaded;

  /// Re-login affordance for the unauthenticated banner (AC2).
  final VoidCallback? onSignIn;

  final double topPadding;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => _DrivePanelView(
        controller: controller,
        onUpload: onUpload,
        onDownloaded: onDownloaded,
        onSignIn: onSignIn,
        topPadding: topPadding,
      ),
    );
  }
}

final class _DrivePanelView extends StatelessWidget {
  const _DrivePanelView({
    required this.controller,
    required this.onUpload,
    required this.onDownloaded,
    required this.onSignIn,
    required this.topPadding,
  });

  final DrivePanelController controller;
  final VoidCallback? onUpload;
  final Future<bool> Function(String, Uint8List)? onDownloaded;
  final VoidCallback? onSignIn;
  final double topPadding;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = FahColors.of(context);
    final entries = controller.entries;
    return Column(
      key: const ValueKey('drivePanelColumn'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: topPadding),
        if (controller.offline)
          _DriveBanner(
            key: const ValueKey('driveOfflineBanner'),
            icon: Icons.cloud_off_outlined,
            text: l10n.driveOfflineBanner,
            colors: colors,
            actionLabel: l10n.driveRetryAction,
            onAction: () => controller.retry(),
          ),
        if (controller.unauthenticated)
          _DriveBanner(
            key: const ValueKey('driveAuthBanner'),
            icon: Icons.lock_outline_rounded,
            text: l10n.driveUnauthenticatedBanner,
            colors: colors,
            actionLabel: l10n.driveSignInAction,
            onAction: onSignIn,
          ),
        if (controller.graceReadonly)
          _DriveBanner(
            key: const ValueKey('driveGraceBanner'),
            icon: Icons.hourglass_top_rounded,
            text: l10n.driveGraceReadonlyBanner,
            colors: colors,
          ),
        if (controller.syncError != null && !controller.offline)
          _DriveBanner(
            key: const ValueKey('driveSyncErrorBanner'),
            icon: Icons.sync_problem_outlined,
            text: l10n.driveSyncErrorBanner(controller.syncError!),
            colors: colors,
          ),
        if (controller.quotaExceeded)
          _DriveBanner(
            key: const ValueKey('driveQuotaBanner'),
            icon: Icons.data_usage_outlined,
            text: l10n.driveQuotaExceededBanner,
            colors: colors,
          ),
        if (controller.quota != null)
          DriveQuotaBar(quota: controller.quota!, colors: colors),
        if (controller.loading && entries.isEmpty)
          const Expanded(
            child: Center(
              key: ValueKey('drivePanelLoading'),
              child: CircularProgressIndicator(),
            ),
          )
        else if (entries.isEmpty)
          Expanded(
            child: _DriveEmptyState(colors: colors, onUpload: onUpload),
          )
        else
          Expanded(
            child: ListView.builder(
              key: const ValueKey('drivePanelList'),
              padding: const EdgeInsets.only(bottom: 24),
              itemCount: entries.length,
              itemBuilder: (context, index) =>
                  entries[index].state == DriveEntrySyncState.conflict
                  ? _DriveConflictRow(
                      entry: entries[index],
                      controller: controller,
                      colors: colors,
                    )
                  : _DriveRow(
                      entry: entries[index],
                      controller: controller,
                      colors: colors,
                      onDownloaded: onDownloaded,
                    ),
            ),
          ),
        if (entries.isNotEmpty && onUpload != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: OutlinedButton.icon(
              key: const ValueKey('driveUploadMoreButton'),
              onPressed: onUpload,
              icon: const Icon(Icons.upload_file_outlined, size: 18),
              label: Text(l10n.driveUploadAction),
            ),
          ),
      ],
    );
  }
}

final class _DriveEmptyState extends StatelessWidget {
  const _DriveEmptyState({required this.colors, required this.onUpload});

  final FahColors colors;
  final VoidCallback? onUpload;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Center(
      key: const ValueKey('drivePanelEmpty'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.folder_open_outlined, size: 44, color: colors.dim),
          const SizedBox(height: 12),
          Text(
            l10n.drivePanelEmpty,
            style: TextStyle(color: colors.dim),
            textAlign: TextAlign.center,
          ),
          if (onUpload != null) ...[
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('driveUploadButton'),
              onPressed: onUpload,
              icon: const Icon(Icons.upload_file_outlined, size: 18),
              label: Text(l10n.driveUploadAction),
            ),
          ],
        ],
      ),
    );
  }
}

final class _DriveBanner extends StatelessWidget {
  const _DriveBanner({
    required this.icon,
    required this.text,
    required this.colors,
    this.actionLabel,
    this.onAction,
    super.key,
  });

  final IconData icon;
  final String text;
  final FahColors colors;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.panelAlt,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: colors.border),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: colors.dim),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                text,
                style: TextStyle(color: colors.text, fontSize: 12.5),
              ),
            ),
            if (actionLabel != null && onAction != null)
              TextButton(
                key: ValueKey('driveBannerAction-$text'),
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shared Drive used-space meter for the Drive panel and Files sync band.
final class DriveQuotaBar extends StatelessWidget {
  const DriveQuotaBar({
    required this.quota,
    required this.colors,
    this.padding = const EdgeInsets.fromLTRB(16, 12, 16, 0),
    super.key,
  });

  final DriveQuota quota;
  final FahColors colors;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: padding,
      child: Column(
        key: const ValueKey('driveQuotaBar'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.driveQuotaLabel(
              _formatSize(quota.used),
              _formatSize(quota.limit),
            ),
            style: TextStyle(color: colors.dim, fontSize: 11.5),
          ),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: quota.usageFraction,
              minHeight: 6,
              backgroundColor: colors.panelAlt,
            ),
          ),
        ],
      ),
    );
  }
}

final class _DriveRow extends StatelessWidget {
  const _DriveRow({
    required this.entry,
    required this.controller,
    required this.colors,
    required this.onDownloaded,
  });

  final DrivePanelEntry entry;
  final DrivePanelController controller;
  final FahColors colors;
  final Future<bool> Function(String, Uint8List)? onDownloaded;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: Container(
        key: ValueKey('driveRow-${entry.path}'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: colors.panel,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: colors.border),
        ),
        child: Row(
          children: [
            Icon(
              entry.isFolder
                  ? Icons.folder_outlined
                  : Icons.insert_drive_file_outlined,
              size: 20,
              color: colors.dim,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: colors.text, fontSize: 13),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    entry.isFolder
                        ? l10n.driveFolderLabel
                        : _formatSize(entry.size),
                    style: TextStyle(color: colors.dim, fontSize: 11),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _DriveSyncChip(entry: entry, colors: colors),
            if (!entry.isFolder &&
                entry.state == DriveEntrySyncState.synced &&
                onDownloaded != null)
              IconButton(
                key: ValueKey('driveDownload-${entry.path}'),
                tooltip: l10n.driveDownloadAction,
                icon: const Icon(Icons.download_outlined, size: 20),
                color: colors.dim,
                onPressed: () async {
                  final bytes = await controller.downloadFile(entry);
                  if (bytes != null) {
                    await onDownloaded!(entry.name, bytes);
                  }
                },
              ),
            if (entry.id != null)
              IconButton(
                key: ValueKey('driveDelete-${entry.path}'),
                tooltip: l10n.driveDeleteAction,
                icon: const Icon(Icons.delete_outline, size: 20),
                color: colors.dim,
                onPressed: () => controller.stageDelete(entry),
              ),
          ],
        ),
      ),
    );
  }
}

/// The conflict row (AC4): BOTH versions kept — the staged local bytes and
/// the server revision. The row offers exactly two resolutions; silence is
/// not one of them (never last-write-wins).
final class _DriveConflictRow extends StatelessWidget {
  const _DriveConflictRow({
    required this.entry,
    required this.controller,
    required this.colors,
  });

  final DrivePanelEntry entry;
  final DrivePanelController controller;
  final FahColors colors;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
      child: Container(
        key: ValueKey('driveConflict-${entry.path}'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: colors.panelAlt,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: colors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.warning_amber_rounded, size: 18, color: colors.dim),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.text,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                _DriveSyncChip(entry: entry, colors: colors),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              entry.localBytes == null
                  // a conflicted DELETE has no local copy — never imply one
                  ? l10n.driveConflictDeleteBanner(
                      entry.conflictRemoteRevision ?? '',
                    )
                  : l10n.driveConflictBanner(
                      _formatSize(entry.localBytes!.length),
                      entry.conflictRemoteRevision ?? '',
                    ),
              style: TextStyle(color: colors.dim, fontSize: 11.5),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: ValueKey('driveKeepLocal-${entry.path}'),
                    onPressed: () => controller.resolveConflictKeepLocal(entry),
                    child: Text(l10n.driveConflictKeepLocal),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    key: ValueKey('driveUseRemote-${entry.path}'),
                    onPressed: () => controller.resolveConflictUseRemote(entry),
                    child: Text(l10n.driveConflictUseRemote),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

final class _DriveSyncChip extends StatelessWidget {
  const _DriveSyncChip({required this.entry, required this.colors});

  final DrivePanelEntry entry;
  final FahColors colors;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (label, icon) = switch (entry.state) {
      DriveEntrySyncState.unsynced => (l10n.driveStateUnsynced, Icons.schedule),
      DriveEntrySyncState.syncing => (l10n.driveStatusSyncing, Icons.sync),
      DriveEntrySyncState.synced => (
        l10n.driveStatusSynced,
        Icons.cloud_done_outlined,
      ),
      DriveEntrySyncState.conflict => (l10n.driveStateConflict, Icons.rule),
      DriveEntrySyncState.error => (l10n.driveStateError, Icons.error_outline),
    };
    return Container(
      key: ValueKey('driveChip-${entry.path}-${entry.state.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: colors.panelAlt,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: colors.dim),
          const SizedBox(width: 4),
          Text(label, style: TextStyle(color: colors.dim, fontSize: 10.5)),
        ],
      ),
    );
  }
}

String _formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
