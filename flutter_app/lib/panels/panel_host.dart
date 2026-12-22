// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/apps/app_icon.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/ui/apps/presentation_panel_card.dart';
import 'package:fa/ui/widgets/product_rail.dart';
import 'package:fa/voice/voice_chat_panel.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'flutter_panel_app.dart';
import 'panel_app.dart';

/// Which side of the chat the host renders on (the registry's [PanelDock]
/// resolved to a concrete layout side).
enum PanelDockSide { left, right }

/// One docked panel (gh-2620): the glass card substrate, the header
/// (title, ⇄ swap, collapse, ✕ close), the drag resize handle and the
/// mounted app. A collapsed panel KEEPS its app mounted but hidden (AC3:
/// state preserved) — only closing unmounts.
///
/// The error boundary holds a crashed embedded app to the panel: the
/// slate replaces the app's surface, never the shell.
class PanelHost extends StatelessWidget {
  const PanelHost({
    super.key,
    required this.dock,
    required this.app,
    required this.width,
    required this.collapsed,
    required this.onSwap,
    required this.onToggleCollapse,
    required this.onClose,
    required this.onResize,
    this.onPresent,
  });

  final PanelDockSide dock;
  final PanelApp app;
  final double width;
  final bool collapsed;
  final VoidCallback onSwap;
  final VoidCallback onToggleCollapse;
  final VoidCallback onClose;

  /// Opens the real JSR app in the shell's standard presentation surface.
  /// Null for embedded modules, which have no independent Apps entry.
  final VoidCallback? onPresent;

  /// Called with the NEW width during a drag (the registry clamps).
  final ValueChanged<double> onResize;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final body = FaPresentationPanelCard(
      cardKey: const ValueKey('panelHostCard'),
      contentPadding: const EdgeInsets.fromLTRB(6, 2, 6, 6),
      child: Column(
        children: [
          _PanelHeader(
            key: const ValueKey('panelHostHeader'),
            title: app.title,
            leading: _panelAppIcon(context, app),
            collapsed: collapsed,
            onPresent: onPresent,
            onSwap: onSwap,
            onToggleCollapse: onToggleCollapse,
            onClose: onClose,
            closeTooltip: l10n.panelCloseTooltip,
            collapseTooltip: l10n.panelCollapseTooltip,
            swapTooltip: l10n.panelSwapDockTooltip,
          ),
          Expanded(
            child: Visibility(
              visible: !collapsed,
              maintainState: true,
              child: PanelAppSurface(
                app: app,
                // gh-2620 review T7: the crash slate follows the shell
                // locale like the header copy (the l10n guard also
                // red-blocks hardcoded user-facing English here).
                errorBuilder: (error) => _errorSlate(context, error),
              ),
            ),
          ),
        ],
      ),
    );
    return SizedBox(
      key: const ValueKey('panelHost'),
      width: width,
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 8, right: 8),
            child: body,
          ),
          Positioned(
            left: dock == PanelDockSide.right ? 0 : null,
            right: dock == PanelDockSide.left ? 0 : null,
            top: 0,
            bottom: 0,
            child: FaPaneResizeHandle(
              key: const ValueKey('panelHostResizeHandle'),
              onDragUpdate: (dx) => onResize(
                dock == PanelDockSide.left ? width + dx : width - dx,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget? _panelAppIcon(BuildContext context, PanelApp app) {
  if (app is JsrPanelApp) {
    return AppIcon(app: app.app, env: app.env, size: 22);
  }
  if (app is FlutterPanelApp) {
    return productRailIconWidget(
      app.entry.icon,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
  }
  if (app is VoiceChatPanelApp) {
    return Icon(
      Icons.graphic_eq_rounded,
      size: 22,
      color: Theme.of(context).colorScheme.primary,
    );
  }
  return null;
}

final class _PanelHeader extends StatelessWidget {
  const _PanelHeader({
    super.key,
    required this.title,
    required this.leading,
    required this.collapsed,
    required this.onPresent,
    required this.onSwap,
    required this.onToggleCollapse,
    required this.onClose,
    required this.closeTooltip,
    required this.collapseTooltip,
    required this.swapTooltip,
  });

  final String title;
  final Widget? leading;
  final bool collapsed;
  final VoidCallback? onPresent;
  final VoidCallback onSwap;
  final VoidCallback onToggleCollapse;
  final VoidCallback onClose;
  final String closeTooltip;
  final String collapseTooltip;
  final String swapTooltip;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          if (leading != null) ...[
            const SizedBox(width: 8),
            leading!,
            const SizedBox(width: 8),
          ] else
            const SizedBox(width: 12),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: .58),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onPresent != null)
                  IconButton(
                    key: const ValueKey('panelHostPresent'),
                    tooltip: context.l10n.appsFullTooltip,
                    icon: const Icon(Icons.open_in_full, size: 17),
                    onPressed: onPresent,
                  ),
                IconButton(
                  key: const ValueKey('panelHostSwap'),
                  tooltip: swapTooltip,
                  icon: const Icon(Icons.swap_horiz, size: 18),
                  onPressed: onSwap,
                ),
                IconButton(
                  key: const ValueKey('panelHostCollapse'),
                  tooltip: collapseTooltip,
                  icon: Icon(
                    collapsed ? Icons.chevron_right : Icons.expand_more,
                    size: 18,
                  ),
                  onPressed: onToggleCollapse,
                ),
                IconButton(
                  key: const ValueKey('panelHostClose'),
                  tooltip: closeTooltip,
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: onClose,
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
    );
  }
}

Widget _errorSlate(BuildContext context, Object error) => Center(
  key: const ValueKey('panelHostErrorSlate'),
  child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Icon(Icons.error_outline),
      const SizedBox(height: 8),
      Text(context.l10n.panelCrashedMessage),
    ],
  ),
);
