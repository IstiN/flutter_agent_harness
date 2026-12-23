// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';

import 'dart:math' as math;

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/ui/chats/chat_list_controller.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show SubagentHandle, SubagentStatus;

/// The subagent family of one chat: the parent it belongs to (when known)
/// plus every subagent session hanging off that parent.
///
/// The parent's chat and this chat share one family, so the badge above the
/// composer resolves to the same set no matter which member is open.
final class SubagentFamily {
  const SubagentFamily({
    required this.parentId,
    required this.parent,
    required this.children,
    this.liveHandles = const {},
  });

  /// The parent session id the family hangs off.
  final String parentId;

  /// The parent's chat list row, or `null` when the parent chat is gone
  /// (orphaned subagent).
  final ChatListEntry? parent;

  /// The family's subagent rows, most-recent first.
  final List<ChatListEntry> children;

  /// The live registry handles, keyed by BOTH the child session id and the
  /// subagent id. Chat list rows come from persisted session metadata, which
  /// cannot tell a running background child from a finished one — the
  /// handles can (the CLI's work-bar uses the same active set).
  final Map<String, SubagentHandle> liveHandles;

  /// The live registry handle behind [entry], when one exists.
  SubagentHandle? liveHandleFor(ChatListEntry entry) =>
      liveHandles[entry.id.value] ?? liveHandles[entry.title];

  /// Whether [entry] is actively running: the row's own streaming flag, or
  /// a live registry handle in an active lifecycle state.
  bool isRunning(ChatListEntry entry) {
    if (_entryIsRunning(entry)) return true;
    final handle = liveHandleFor(entry);
    return handle != null && _handleIsActive(handle);
  }

  /// The children that are currently running.
  List<ChatListEntry> get running =>
      children.where(isRunning).toList(growable: false);
}

/// Whether [handle] counts as active — terminal states do not (same rule as
/// the CLI work-bar live badge).
bool _handleIsActive(SubagentHandle handle) =>
    handle.status == SubagentStatus.queued ||
    handle.status == SubagentStatus.running ||
    handle.status == SubagentStatus.idle;

bool _entryIsRunning(ChatListEntry entry) =>
    entry.isStreaming ||
    entry.presence == ChatPresence.busy ||
    entry.presence == ChatPresence.live;

/// Keys the live handles by both ids so a row resolves whichever id it
/// carries (the persisted row uses the child session id; the mailbox id is
/// the subagent id, which also equals the placeholder session id pre-attach
/// and the row title).
Map<String, SubagentHandle> _liveHandleMap(List<SubagentHandle>? handles) {
  if (handles == null || handles.isEmpty) return const {};
  final map = <String, SubagentHandle>{};
  for (final handle in handles) {
    if (handle.sessionId.isNotEmpty) map[handle.sessionId] = handle;
    if (handle.id.isNotEmpty) map[handle.id] = handle;
  }
  return map;
}

/// Resolves the subagent family of [sessionId], or `null` when the chat has
/// no subagent context to show (no children; lone orphan without a parent).
SubagentFamily? subagentFamilyFor(
  ChatListController controller,
  String sessionId, {
  Map<String, SubagentHandle> liveHandles = const {},
}) {
  final current = controller.localEntryFor(sessionId);
  final parentId =
      (current != null && current.isSubagent ? current.parentId : null) ??
      sessionId;
  final children = controller.subagentEntriesFor(parentId);
  if (children.isEmpty) return null;
  // Only a subagent chat gets the parent row; a parent chat IS the parent.
  final parent = current != null && current.isSubagent
      ? controller.localEntryFor(parentId)
      : null;
  // A lone orphan has no family context to show.
  if (current != null && current.isSubagent && parent == null) {
    if (children.length < 2) return null;
  }
  return SubagentFamily(
    parentId: parentId,
    parent: parent,
    children: children,
    liveHandles: liveHandles,
  );
}

/// The compact badge above the composer: one account-tree icon with a count
/// badge of the family's RUNNING subagents (accent when something runs,
/// neutral when nothing does). Hidden entirely when the open chat has no
/// subagent family.
///
/// Tapping it opens the anchored subagent picker popover so the subagent
/// chats stay out of the way until summoned.
class SubagentChatBadge extends StatelessWidget {
  const SubagentChatBadge({
    super.key,
    required this.controller,
    required this.sessionId,
    required this.onOpen,
    this.liveEvents,
    this.liveHandles,
  });

  final ChatListController controller;
  final String? sessionId;
  final Future<void> Function(ChatListEntry entry) onOpen;

  /// Live subagent registry events (the core [SubagentManager.events]
  /// stream). Every event re-reads [liveHandles] so spawn/status
  /// transitions show up without a chat-list reload.
  final Stream<Object?>? liveEvents;

  /// Reads the live registry handles ([SubagentManager.handles]).
  final List<SubagentHandle>? Function()? liveHandles;

  Map<String, SubagentHandle> _liveMap() => _liveHandleMap(liveHandles?.call());

  @override
  Widget build(BuildContext context) {
    final sid = sessionId;
    if (sid == null) return const SizedBox.shrink();
    return StreamBuilder<Object?>(
      stream: liveEvents,
      builder: (context, _) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final family = subagentFamilyFor(
            controller,
            sid,
            liveHandles: _liveMap(),
          );
          if (family == null) return const SizedBox.shrink();
          return Align(
            alignment: Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
              child: _SubagentBadgeButton(
                family: family,
                onOpen: onOpen,
                liveEvents: liveEvents,
                resolveFamily: () =>
                    subagentFamilyFor(controller, sid, liveHandles: _liveMap()),
                refresh: controller,
              ),
            ),
          );
        },
      ),
    );
  }
}

class _SubagentBadgeButton extends StatelessWidget {
  const _SubagentBadgeButton({
    required this.family,
    required this.onOpen,
    required this.resolveFamily,
    required this.refresh,
    this.liveEvents,
  });

  final SubagentFamily family;
  final Future<void> Function(ChatListEntry entry) onOpen;
  final SubagentFamily? Function() resolveFamily;
  final Listenable refresh;
  final Stream<Object?>? liveEvents;

  Future<void> _openPopover(BuildContext context) async {
    final box = context.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    await showChatSubagentPopover(
      context,
      anchor: box.localToGlobal(Offset.zero) & box.size,
      bounds: Offset.zero & overlay.size,
      family: family,
      onOpen: onOpen,
      resolveFamily: resolveFamily,
      refresh: refresh,
      liveEvents: liveEvents,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    final running = family.running.length;
    final active = running > 0;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: active ? tokens.accentSoft : tokens.surface2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: active
              ? tokens.accent.withValues(alpha: .55)
              : tokens.hairline,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        child: InkWell(
          key: const ValueKey('chatSubagentBadge'),
          borderRadius: BorderRadius.circular(10),
          onTap: () => unawaited(_openPopover(context)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: SizedBox(
              width: 20,
              height: 18,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Center(
                    child: Icon(
                      Icons.account_tree_outlined,
                      size: 14,
                      color: active ? tokens.accent : tokens.ink2,
                    ),
                  ),
                  if (active)
                    Positioned(
                      right: -9,
                      top: -5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: tokens.accent,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          child: Text(
                            '$running',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                              color: tokens.accentInk,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The anchored subagent picker popover: the parent chip («← poc») on top
/// when the open chat is a subagent, an Active | Done filter (default
/// Active; falls through to Done only when nothing is active) and one row
/// per subagent — status dot, name, live status line, unread count and
/// relative last-activity. Live registry events rebuild the panel while it
/// stays open.
Future<void> showChatSubagentPopover(
  BuildContext context, {
  required Rect anchor,
  required Rect bounds,
  required SubagentFamily family,
  required Future<void> Function(ChatListEntry entry) onOpen,
  SubagentFamily? Function()? resolveFamily,
  Listenable? refresh,
  Stream<Object?>? liveEvents,
}) {
  return Navigator.of(context).push(
    _SubagentPopoverRoute(
      anchor: anchor,
      bounds: bounds,
      family: family,
      onOpen: onOpen,
      resolveFamily: resolveFamily,
      refresh: refresh,
      liveEvents: liveEvents,
    ),
  );
}

class _SubagentPopoverRoute extends PopupRoute<void> {
  _SubagentPopoverRoute({
    required this.anchor,
    required this.bounds,
    required this.family,
    required this.onOpen,
    this.resolveFamily,
    this.refresh,
    this.liveEvents,
  });

  final Rect anchor;
  final Rect bounds;
  final SubagentFamily family;
  final Future<void> Function(ChatListEntry entry) onOpen;
  final SubagentFamily? Function()? resolveFamily;
  final Listenable? refresh;
  final Stream<Object?>? liveEvents;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => 'Dismiss';

  @override
  Duration get transitionDuration => const Duration(milliseconds: 150);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    // Below the anchor by default, flipped above when it would overflow —
    // placed by the panel's OWN height (CustomSingleChildLayout), so the
    // popover hugs the badge instead of floating a fixed max-height above
    // it.
    return Stack(
      children: [
        // Outside tap closes without changing the chat.
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => Navigator.of(context).pop(),
          ),
        ),
        Positioned.fill(
          child: CustomSingleChildLayout(
            delegate: _SubagentPopoverLayout(anchor: anchor, bounds: bounds),
            child: _SubagentPopoverPanel(
              family: family,
              resolveFamily: resolveFamily,
              refresh: refresh,
              liveEvents: liveEvents,
              onOpen: onOpen,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> reverseAnimation,
    Widget child,
  ) {
    return FadeTransition(
      opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
      child: child,
    );
  }
}

/// Places the popover against its anchor using the panel's ACTUAL size:
/// below the badge, flipped above with a tight 6px gap when it would
/// overflow, clamped to the overlay edges (a fixed max-height flip left a
/// visible gap above the badge).
class _SubagentPopoverLayout extends SingleChildLayoutDelegate {
  const _SubagentPopoverLayout({required this.anchor, required this.bounds});

  final Rect anchor;
  final Rect bounds;

  static const double panelWidth = 316;
  static const double maxPanelHeight = 420;
  static const double edge = 8;
  static const double gap = 6;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(
        maxWidth: panelWidth,
        maxHeight: math.max(
          0,
          math.min(maxPanelHeight, constraints.maxHeight - edge * 2),
        ),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final left = (anchor.right - childSize.width)
        .clamp(edge, math.max(edge, size.width - childSize.width - edge))
        .toDouble();
    final below = anchor.bottom + gap;
    final above = anchor.top - childSize.height - gap;
    final fitsBelow = below + childSize.height <= size.height - edge;
    final fitsAbove = above >= edge;
    final double top;
    if (fitsBelow) {
      top = below;
    } else if (fitsAbove) {
      top = above;
    } else {
      top = (size.height - childSize.height - edge).clamp(
        edge,
        math.max(edge, size.height - edge),
      );
    }
    return Offset(left, top);
  }

  @override
  bool shouldRelayout(_SubagentPopoverLayout oldDelegate) =>
      oldDelegate.anchor != anchor || oldDelegate.bounds != bounds;
}

class _SubagentPopoverPanel extends StatefulWidget {
  const _SubagentPopoverPanel({
    required this.family,
    required this.onOpen,
    this.resolveFamily,
    this.refresh,
    this.liveEvents,
  });

  final SubagentFamily family;
  final Future<void> Function(ChatListEntry entry) onOpen;
  final SubagentFamily? Function()? resolveFamily;
  final Listenable? refresh;
  final Stream<Object?>? liveEvents;

  @override
  State<_SubagentPopoverPanel> createState() => _SubagentPopoverPanelState();
}

class _SubagentPopoverPanelState extends State<_SubagentPopoverPanel> {
  // Explicit user tab choice; null = automatic: Active while anything
  // runs, falling through to Done only when nothing does (so the picker
  // never opens on an empty list, and a child that starts running while
  // the panel is open flips it to Active).
  bool? _userChosen;

  SubagentFamily get _currentFamily =>
      widget.resolveFamily?.call() ?? widget.family;

  void _setDone(bool value) => setState(() => _userChosen = value);

  Future<void> _open(ChatListEntry entry) async {
    Navigator.of(context).pop();
    await widget.onOpen(entry);
  }

  Widget _panelChild(BuildContext context, SubagentFamily family) {
    final tokens = FaDesignTokens.of(context);
    final running = family.children
        .where(family.isRunning)
        .toList(growable: false);
    final done = family.children
        .where((e) => !family.isRunning(e))
        .toList(growable: false);
    final showDone = _userChosen ?? running.isEmpty;
    final visible = showDone ? done : running;
    return Material(
      key: const ValueKey('chatSubagentPopover'),
      elevation: 12,
      color: tokens.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: tokens.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (family.parent != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                child: _SubagentPopoverRow(
                  entry: family.parent!,
                  leading: const Text('←', style: TextStyle(fontSize: 13)),
                  onTap: () => unawaited(_open(family.parent!)),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
              child: Row(
                children: [
                  Text(
                    context.l10n.chatSubagentsTitle,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .4,
                      color: tokens.ink2,
                    ),
                  ),
                  const Spacer(),
                  if (running.isNotEmpty)
                    _StatusChip(
                      label: context.l10n.chatSubagentStatusRunning,
                      color: tokens.success,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: tokens.surface1,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: tokens.hairline),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Row(
                    children: [
                      Expanded(
                        child: _SubagentFilterTab(
                          key: const ValueKey('chatSubagentToggleActive'),
                          label: context.l10n.chatSubagentFilterActive(
                            running.length,
                          ),
                          selected: !showDone,
                          dotColor: running.isEmpty ? null : tokens.success,
                          onTap: () => _setDone(false),
                        ),
                      ),
                      const SizedBox(width: 3),
                      Expanded(
                        child: _SubagentFilterTab(
                          key: const ValueKey('chatSubagentToggleDone'),
                          label: context.l10n.chatSubagentFilterDone(
                            done.length,
                          ),
                          selected: showDone,
                          onTap: () => _setDone(true),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Flexible(
              child: visible.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 16),
                      child: Text(
                        context.l10n.chatSubagentsNoActive,
                        style: TextStyle(fontSize: 12, color: tokens.ink3),
                      ),
                    )
                  : ListView.builder(
                      shrinkWrap: true,
                      padding: const EdgeInsets.only(bottom: 6),
                      itemCount: visible.length,
                      itemBuilder: (context, index) {
                        final entry = visible[index];
                        final handle = family.liveHandleFor(entry);
                        return _SubagentPopoverRow(
                          entry: entry,
                          handle: handle,
                          running: !showDone && family.isRunning(entry),
                          onTap: () => unawaited(_open(entry)),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Object?>(
      stream: widget.liveEvents,
      builder: (context, _) {
        final refresh = widget.refresh;
        if (refresh == null) return _panelChild(context, _currentFamily);
        return ListenableBuilder(
          listenable: refresh,
          builder: (context, _) => _panelChild(context, _currentFamily),
        );
      },
    );
  }
}

/// One segmented-control tab: a filled accent pill when selected, muted
/// text when not. Optional leading status dot (the active tab carries a
/// green dot while something runs).
class _SubagentFilterTab extends StatelessWidget {
  const _SubagentFilterTab({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.dotColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: selected ? tokens.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: selected
              ? tokens.accent.withValues(alpha: .6)
              : Colors.transparent,
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (dotColor != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                      child: const SizedBox(width: 6, height: 6),
                    ),
                  ),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected ? tokens.accentInk : tokens.ink2,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A tiny status pill (e.g. «Выполняется» with a green dot).
class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: .14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              child: const SizedBox(width: 6, height: 6),
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: tokens.ink1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One picker row: status dot (or the parent arrow), name + live status
/// line, unread count and the relative last-activity time.
class _SubagentPopoverRow extends StatelessWidget {
  const _SubagentPopoverRow({
    required this.entry,
    required this.onTap,
    this.leading,
    this.handle,
    this.running = false,
  });

  final ChatListEntry entry;
  final VoidCallback onTap;
  final Widget? leading;
  final SubagentHandle? handle;
  final bool running;

  String? _statusText(BuildContext context) {
    final handleStatus = handle?.status;
    if (running) {
      return switch (handleStatus) {
        SubagentStatus.queued => context.l10n.chatSubagentStatusQueued,
        SubagentStatus.idle => context.l10n.chatSubagentStatusIdle,
        _ => context.l10n.chatSubagentStatusRunning,
      };
    }
    return switch (handleStatus) {
      SubagentStatus.failed => context.l10n.chatSubagentStatusFailed,
      SubagentStatus.aborted => context.l10n.chatSubagentStatusAborted,
      SubagentStatus.idle => context.l10n.chatSubagentStatusIdle,
      _ => null,
    };
  }

  Color _dotColor(FaDesignTokens tokens) {
    if (running) return tokens.success;
    return switch (handle?.status) {
      SubagentStatus.failed => tokens.danger,
      SubagentStatus.aborted => tokens.warning,
      SubagentStatus.idle => tokens.warning,
      _ => tokens.ink3,
    };
  }

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    final colors = FahColors.of(context);
    final statusText = _statusText(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('chatSubagentEntry-${entry.id.value}'),
        onTap: onTap,
        hoverColor: tokens.surface3,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              if (leading != null)
                Padding(
                  padding: const EdgeInsets.only(right: 8, left: 2),
                  child: leading!,
                )
              else if (running)
                Padding(
                  padding: const EdgeInsets.only(right: 8, left: 2),
                  child: ChatRunningDot(entry: entry, colors: colors, size: 8),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 8, left: 2),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: _dotColor(tokens),
                      shape: BoxShape.circle,
                    ),
                    child: const SizedBox(width: 8, height: 8),
                  ),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      entry.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: tokens.ink1,
                      ),
                    ),
                    if (statusText != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 1),
                        child: Text(
                          statusText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: running ? tokens.success : tokens.ink3,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if ((entry.unreadCount ?? 0) > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: tokens.accent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1,
                      ),
                      child: Text(
                        '${entry.unreadCount ?? 0}',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: tokens.accentInk,
                        ),
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  chatListRelativeTime(context, entry.lastActivity),
                  style: TextStyle(fontSize: 10, color: tokens.ink3),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
