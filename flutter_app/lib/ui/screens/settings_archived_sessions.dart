import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa_ui/fa_ui.dart' as faui;
import 'package:flutter/material.dart';

import '../widgets/sidebar_sessions_list.dart';
import 'settings_tiles.dart';

/// Settings → Archived sessions (gh-2864 AC4): the existing
/// [SettingsGroup] card listing the archived sessions — same row content
/// the sidebar tiles render (title, folder, timestamp) — each with a
/// Restore action appending `archived: false`. Empty state is a small
/// row inside the same card (no new page, no new navigation). Hosted
/// listings have no local archive rows; the manager's archived listing
/// yields none and the card renders its empty state.
class ArchivedSessionsSection extends StatefulWidget {
  const ArchivedSessionsSection({super.key, required this.manager});

  /// The app session manager: the archive flag lives in the session
  /// JSONL, so the same store answers both the archived listing and the
  /// restore writes.
  final FlutterSessionManager manager;

  @override
  State<ArchivedSessionsSection> createState() =>
      _ArchivedSessionsSectionState();
}

class _ArchivedSessionsSectionState extends State<ArchivedSessionsSection> {
  List<SessionMetadata>? _rows;
  Map<String, String> _names = const {};

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final rows = await widget.manager.listArchivedSessions();
    Map<String, String> names = const {};
    if (rows.isNotEmpty) {
      try {
        names = await widget.manager.readSessionNames(rows);
      } on Object {
        // Names are decorative — a failed probe degrades to the id.
      }
    }
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _names = names;
    });
  }

  Future<void> _restore(SessionMetadata metadata) async {
    final l10n = context.l10n;
    try {
      await widget.manager.restoreSession(metadata.id);
      await _load();
      if (!mounted) return;
      faui.showFahSnack(context, l10n.settingsArchivedRestored);
    } on Object catch (error) {
      if (!mounted) return;
      faui.showFahSnack(context, l10n.settingsArchivedRestoreFailed('$error'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    final l10n = context.l10n;
    return SettingsGroup(
      label: l10n.settingsArchivedSessionsTitle,
      hint: l10n.settingsArchivedSessionsHint,
      children: [
        if (rows == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(child: SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )),
          )
        else if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text(
              l10n.settingsArchivedSessionsEmpty,
              style: const TextStyle(fontSize: 13),
            ),
          )
        else
          for (final (index, metadata) in rows.indexed) ...[
            if (index > 0) const SizedBox(height: 4),
            _ArchivedSessionRow(
              metadata: metadata,
              title: _titleFor(metadata),
              subtitle: sessionFolderGroupLabel(
                metadata.cwd,
                context.l10n.sessionFolderPersonal,
              ),
              timestamp: sessionTileSubtitle(
                metadata.lastUpdatedAt ?? metadata.createdAt,
              ),
              onRestore: () => unawaited(_restore(metadata)),
            ),
          ],
      ],
    );
  }

  /// The display name when learned, else the short id — the same
  /// fallback the sidebar tiles render.
  String _titleFor(SessionMetadata metadata) {
    final name = _names[metadata.id];
    if (name != null && name.trim().isNotEmpty) return name;
    return metadata.id.length <= 12
        ? metadata.id
        : metadata.id.substring(0, 12);
  }
}

/// One archived-session row: title + folder/timestamp subtitle on the
/// left, a Restore text button on the right (existing button grammar).
class _ArchivedSessionRow extends StatelessWidget {
  const _ArchivedSessionRow({
    required this.metadata,
    required this.title,
    required this.subtitle,
    required this.timestamp,
    required this.onRestore,
  });

  final SessionMetadata metadata;
  final String title;
  final String subtitle;
  final String timestamp;
  final VoidCallback onRestore;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tokens.ink1,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$subtitle · $timestamp',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: tokens.ink2, fontSize: 12),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          faui.FaButton(
            label: context.l10n.sidebarRestore,
            variant: faui.FaButtonVariant.ghost,
            dense: true,
            onPressed: onRestore,
          ),
        ],
      ),
    );
  }
}
