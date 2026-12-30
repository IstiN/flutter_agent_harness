import 'dart:async';
import 'dart:math' as math;

import 'package:fa/l10n/l10n_ext.dart';

import 'package:fa/ui/widgets/fa_mark.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa/ui/widgets/sidebar_sessions_list.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
import 'wide_layout_shell_session_lifecycle.dart';
import 'wide_layout_shell_settings.dart';
import 'wide_layout_shell_presentation.dart';

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellNarrow on WideLayoutShellState {
  /// Opens a persisted (e.g. voice-call child) session by id through the
  /// same row-open flow the chat list uses; refreshes the listing first
  /// because a freshly created voice session may not be projected yet.
  Future<void> openSessionById(String sessionId) async {
    _rememberVoiceReturnSession(sessionId);
    await reloadPersistedSessions();
    if (!mounted) return;
    await _openSessionRow(sessionId);
  }

  void _rememberVoiceReturnSession(String sessionId) {
    if (!sessionId.startsWith('voice-')) return;
    final currentId = widget.manager.active?.id;
    if (currentId != null) _setVoiceReturnSession(currentId, sessionId);
  }

  void _setVoiceReturnSession(String currentId, String sessionId) {
    if (currentId != sessionId && !currentId.startsWith('voice-')) {
      voiceReturnSessionId = currentId;
    }
  }

  Future<void> _openSessionRow(String sessionId) async {
    final entry = chatController.localEntryFor(sessionId);
    if (entry != null) {
      await openLocalEntry(entry);
      return;
    }
    final persisted = persistedSessions
        .where((session) => session.id == sessionId)
        .firstOrNull;
    if (persisted != null) await _openPersistedForLayout(persisted);
  }

  Future<void> _openPersistedForLayout(persisted) async {
    if (isNarrow) {
      await openNarrowPersistedSession(persisted);
    } else {
      await openPersistedSession(persisted);
    }
  }

  /// Opens a Local-section row through the existing open flow (live via
  /// the relay/switch, persisted via the clone path), then clears the
  /// row's unread count the same way the chat list does.
  Future<void> openLocalEntry(ChatListEntry entry) async {
    if (entry.kind != ChatListEntryKind.localAgent) return;
    await openCollapsedChatEntry(entry);
  }

  /// Opens a subagent's chat from its id (a `task*` tool tile's jump chip):
  /// resolves the projected subagent row by its title (= the subagent id)
  /// or session id, re-listing once when the row is not projected yet, and
  /// runs the same open flow the picker rows use.
  Future<void> openSubagentById(String id) async {
    final wanted = id.trim();
    if (wanted.isEmpty) return;
    ChatListEntry? resolve() {
      for (final entry in chatController.localEntries) {
        if (!entry.isSubagent) continue;
        if (entry.title.trim() == wanted || entry.id.value == wanted) {
          return entry;
        }
      }
      return null;
    }

    var entry = resolve();
    if (entry == null) {
      await chatController.load();
      entry = resolve();
    }
    if (entry == null) return;
    await openLocalEntry(entry);
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openCollapsedChatEntry(ChatListEntry entry) async {
    await openChatEntry(entry);
    await chatController.markOpened(entry);
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openChatEntry(ChatListEntry entry) async {
    if (entry.kind == ChatListEntryKind.localAgent) {
      final live = widget.manager.sessions
          .where((session) => session.id == entry.id.value)
          .firstOrNull;
      if (live != null) {
        if (isNarrow) {
          await openNarrowLiveSession(entry.id.value);
        } else {
          openLiveSession(entry.id.value);
        }
        return;
      }
      final persisted = persistedSessions
          .where((session) => session.id == entry.id.value)
          .firstOrNull;
      if (persisted != null) {
        if (isNarrow) {
          await openNarrowPersistedSession(persisted);
        } else {
          await openPersistedSession(persisted);
        }
      }
      return;
    }
    final manager = widget.networkSessions;
    if (manager == null) return;
    final mode = widget.networkMode;
    final networkId = entry.networkId;
    if (entry.kind == ChatListEntryKind.networkChannel &&
        mode != null &&
        networkId != null) {
      await openNetworkChannel(entry, manager, mode);
      return;
    }
    // Network-agent detail is separate; management remains a secondary
    // flow and never changes the messenger home or its filter.
    await showChatNetworksDialog(context, manager: manager, networkMode: mode);
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> showChatEntryMenu(ChatListEntry entry, Rect anchor) async {
    if (entry.kind != ChatListEntryKind.localAgent) return;
    final live = widget.manager.sessions
        .where((session) => session.id == entry.id.value)
        .firstOrNull;
    final persisted = persistedSessions
        .where((session) => session.id == entry.id.value)
        .firstOrNull;
    if (live == null && persisted == null) return;
    await showSessionActionsMenu(
      context,
      manager: widget.manager,
      namesStore: widget.sessionNamesStore ?? namesStore,
      live: live,
      persisted: persisted,
      anchor: anchor,
      sessionId: entry.id.value,
      createdAt:
          entry.lastActivity ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      onDeleted: reloadPersistedSessions,
    );
  }

  // Per-section surface switch, extracted from [buildNarrowBody] so the
  // shared top-inset wrap stays a straight line (the CRAP ladder counts
  // the switch arms against this method's coverage).
  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildNarrowBody(FahColors colors) {
    final base = narrowSectionSurface(colors);
    // One shared titlebar inset for every narrow section (the wide sidebar
    // panels are flush with the window edge and clear it themselves —
    // ChatListPanel adds the same inset when not compact).
    final inset = math.max(8.0, MediaQuery.paddingOf(context).top);
    // Apps is the one narrow section that owns its SafeArea: the launcher's
    // Scaffold consumes the phone status bar itself. Removing the top
    // padding here means the shared inset applies exactly once — the macOS
    // titlebar breathing room on desktop, the status bar on phones — and
    // never status bar + panel SafeArea together (the giant empty iOS Apps
    // gap). padding.top is 0 on desktop, so this is a no-op there.
    final positioned = Padding(
      padding: EdgeInsets.only(top: inset),
      child: section == WideShellSection.apps
          ? MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: base,
            )
          : base,
    );
    final routeOwnsSurface = narrowPresentationRoute != null;
    // The presented surface (app or Files) fades in/out over the section —
    // unless the narrow route layer owns it (gh-2863): the layer composes
    // the SAME surface above the covering route, and composing it here too
    // would double-mount the presentation's GlobalKey.
    final showPresentation =
        !routeOwnsSurface &&
        (presentationMounted || presentationReveal.value > 0);
    // The presented surface (app or Files) fades in/out over the section.
    final surface = showPresentation ? buildPresentedSurface() : null;
    return Stack(
      children: [
        positioned,
        if (appPresentation == null && runningApps.isNotEmpty)
          Positioned.fill(child: Offstage(child: buildRunningAppsStack())),
        if (surface != null)
          Positioned.fill(
            child: AnimatedBuilder(
              animation: presentationReveal,
              builder: (context, _) {
                final t = Curves.easeInOutCubic.transform(
                  presentationReveal.value,
                );
                return IgnorePointer(
                  ignoring: t < .02,
                  child: Opacity(opacity: t, child: surface),
                );
              },
            ),
          ),
        if (runningApps.isNotEmpty)
          Positioned(
            right: 0,
            top: 88,
            bottom: 88,
            child: Center(child: buildRunningAppsDock()),
          ),
      ],
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openNarrowProfile() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => Scaffold(
          key: const ValueKey('narrowShellProfileRoute'),
          appBar: faAppBar(
            context: context,
            title: Text(context.l10n.appTitle),
          ),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: FaBrandTile(size: 64),
                  ),
                ),
                if (widget.networkSessions != null && networksVisible)
                  ListTile(
                    key: const ValueKey('narrowProfileNetworks'),
                    leading: const Icon(Icons.hub_outlined),
                    title: Text(context.l10n.networkNetworksTitle),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () => unawaited(
                      showChatNetworksDialog(
                        context,
                        manager: widget.networkSessions!,
                      ),
                    ),
                  ),
                ListTile(
                  key: const ValueKey('narrowProfileFiles'),
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(context.l10n.chatFilesTooltip),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => unawaited(openFiles()),
                ),
                ListTile(
                  key: const ValueKey('narrowProfileSettings'),
                  leading: const Icon(Icons.settings_outlined),
                  title: Text(context.l10n.settingsTitle),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => unawaited(openSettings()),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
