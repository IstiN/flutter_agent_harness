// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The built-in Voice Chat app presentation and the narrow route layer
/// (gh-2863) as a partless facade extension of `WideLayoutShellState` —
/// the wide_layout_shell family is fully partless: the crap4dart `loc`
/// gate aggregates `part` groups into the shell's 2800-line budget, so a
/// `part` here fails the run.
///
/// On phones the active chat is a pushed MaterialPageRoute ABOVE the
/// shell route, so a presentation composed in the shell's own Stack sits
/// BELOW the chat and stays hidden while the call runs. The layer
/// surfaces the SAME presented surface (same MessengerAppPresentation,
/// same JsAppView viewKey GlobalKey — exactly one live mount, one
/// VoiceLiveService) on a full-screen route pushed above the covering
/// route. The layer's own controller drives the fade in/out;
/// minimize/close/back remove the layer and reveal the covering route
/// (the chat) underneath, whose mount is untouched.
library;

import 'dart:async';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/manifest_i18n.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/ui/apps/messenger_app_panel.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/wide_layout_shell_app_panels.dart';
import 'package:fa/ui/widgets/wide_layout_shell_presentation.dart';
import 'package:fa/ui/widgets/wide_layout_shell_presentation_surface.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

/// The presentation layer route's surface key (tests assert it is the
/// topmost surface over a covering narrow route).
const ValueKey<String> narrowVoicePresentationSurfaceKey = ValueKey(
  'narrowVoicePresentationSurface',
);

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellVoiceRoute on WideLayoutShellState {
  /// Display title for a voice agent's main session (same precedence as
  /// [sessionDisplayTitle], generalized to any local session id).
  String voiceAgentTitle(String sessionId) {
    final names = widget.sessionNamesStore ?? namesStore;
    final custom = names?.titleFor(sessionId)?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    final jsonl = jsonlNames[sessionId]?.trim();
    if (jsonl != null && jsonl.isNotEmpty) return jsonl;
    final folder = voiceAgentFolder(sessionId);
    if (folder.isNotEmpty) return folder;
    final entry = chatController.localEntryFor(sessionId);
    if (entry != null && entry.title.trim().isNotEmpty) return entry.title;
    final createdAt = widget.manager.sessions
        .where((s) => s.id == sessionId)
        .firstOrNull
        ?.createdAt;
    return derivedSessionTitle(context, id: sessionId, createdAt: createdAt);
  }

  /// Project-folder basename of [sessionId]'s main session, when it is
  /// bound to a real folder (empty string = personal/unbound).
  String voiceAgentFolder(String sessionId) {
    final session = widget.manager.sessions
        .where((s) => s.id == sessionId)
        .firstOrNull;
    final cwd = session?.service.currentSessionCwd ?? session?.service.env.cwd;
    if (cwd == null || cwd.trim().isEmpty) return '';
    final name = p.basename(cwd);
    if (name == '/' || name == '.' || name.isEmpty) return '';
    return name;
  }

  /// Registers/selects the voice agent for [sessionId] and opens the native
  /// Voice Chat app as a normal presented app — the SAME app chrome and
  /// behaviour as every other app (minimize/full/pin/close/overflow in the
  /// header, Duo rail, running-apps dock, quick apps). It is a native
  /// Flutter body, not a JSR app.
  void openVoiceChatPanelFor(String sessionId) {
    if (!mounted) return;
    var resolvedId = sessionId;
    // A subagent session (including a persisted voice-call child opened
    // from Recent Voice Sessions) is NOT a main session and must never be
    // registered as a voice agent; resolve its parent main session instead.
    final entry = chatController.localEntryFor(sessionId);
    if (entry?.isSubagent ?? false) {
      final parentId = entry?.parentId;
      if (parentId == null) return;
      resolvedId = parentId;
    }
    final session = widget.manager.sessions
        .where((s) => s.id == resolvedId)
        .firstOrNull;
    if (session == null) return;
    final live = voiceLiveFor(session);
    voiceAgentsHub.register(
      sessionId: session.id,
      title: voiceAgentTitle(session.id),
      folder: voiceAgentFolder(session.id),
      service: live,
      agentService: session.service,
    );
    unawaited(presentVoiceChatApp(session));
  }

  JsAppInfo get _voiceChatAppInfo => JsAppInfo(
    id: voiceChatPanelAppId,
    name: processL10n().voiceChatAppName,
    description: processL10n().voiceChatAppDescription,
    icon: '🎙️',
    nameText: LocalizedText.parse('Voice Chat', const {
      'en': 'Voice Chat',
      'ru': 'Голосовой чат',
    }),
    declaredPermissions: AppPermissions.fromJson(const {}),
  );

  /// Presents the native Voice Chat app through the presentation pipeline
  /// shared with JSR apps, inheriting its chrome and behaviour 1:1. On
  /// narrow, a covering root route (the pushed chat) sits ABOVE the shell's
  /// Stack, so the surface additionally rides the full-screen route layer.
  @visibleForTesting
  Future<void> presentVoiceChatApp(FlutterManagedSession session) async {
    if (!mounted) return;
    panelRegistry.closeDock(PanelDock.right);
    final samePanel = panelRegistry.placementFor(voiceChatPanelAppId);
    if (samePanel != null) panelRegistry.close(voiceChatPanelAppId);
    final app = _voiceChatAppInfo;
    setState(() {
      if (section == WideShellSection.apps &&
          FaDuoControlRail.widthOf(context) > 0) {
        section = WideShellSection.chats;
      }
      final current = appPresentation;
      if (current?.app.id == app.id) {
        current!.fullScreen = isNarrow;
      } else {
        current?.fullScreen = false;
        filesPresentation = null;
        final existing = runningApps
            .where((presentation) => presentation.app.id == app.id)
            .firstOrNull;
        final presentation =
            existing ??
            MessengerAppPresentation(
              app: app,
              service: session.service,
              appService: session.service,
              permissionsStore: AppPermissionsStore(
                session.service.env,
                const {},
              ),
              nativeBody: (_) => buildVoiceChatPanelView(),
              panelSecondaryMenuLabel: processL10n().voiceChatVoiceModelsMenu,
              panelSecondaryMenuIcon: FaIconThemeData().resolve(
                FaSemanticIcon.tune,
              ),
              onPanelSecondaryMenu: openVoiceChatModelsSettings,
            );
        if (existing == null) runningApps.add(presentation);
        presentation.fullScreen = isNarrow;
        appPresentation = presentation;
      }
    });
    presentSurface();
    await presentNarrowPresentationAboveRoute();
  }

  /// Opens the Voice Chat app for the active chat session without
  /// starting a call (used by the launcher's Voice Chat tile).
  void openVoiceChatForActiveSession() {
    final active = widget.manager.active;
    if (active == null) return;
    _openVoiceChatFor(active);
  }

  void _openVoiceChatFor(FlutterManagedSession active) {
    final entry = chatController.localEntryFor(active.id);
    final parent = _voiceParentOf(entry);
    if (parent != null) {
      openVoiceChatPanelFor(parent.id);
      return;
    }
    if (_isSubagentEntry(entry)) {
      // No loaded parent: keep the current roster; never register the
      // child as an agent.
      unawaited(presentVoiceChatApp(active));
      return;
    }
    openVoiceChatPanelFor(active.id);
  }

  /// Empty-state CTA in the Voice Chat panel: registers the active chat
  /// session's voice agent, opens the panel and starts its call.
  void startVoiceForActiveSession() {
    final active = widget.manager.active;
    if (active == null) return;
    _startVoiceFor(active);
  }

  void _startVoiceFor(FlutterManagedSession active) {
    final entry = chatController.localEntryFor(active.id);
    final parent = _voiceParentOf(entry);
    if (parent != null) {
      startVoiceForActiveSessionFor(parent);
      return;
    }
    if (!_isSubagentEntry(entry)) startVoiceForActiveSessionFor(active);
  }

  FlutterManagedSession? _voiceParentOf(ChatListEntry? entry) {
    final parentId = entry?.parentId;
    if (parentId == null) return null;
    return widget.manager.sessions.where((s) => s.id == parentId).firstOrNull;
  }

  bool _isSubagentEntry(ChatListEntry? entry) => entry?.isSubagent ?? false;

  void startVoiceForActiveSessionFor(FlutterManagedSession active) {
    final live = voiceLiveFor(active);
    openVoiceChatPanelFor(active.id);
    if (!live.isActive) unawaited(live.toggle());
  }

  /// Surfaces the presented app ABOVE a covering narrow root route
  /// (gh-2863). No-op on wide, with no covering route, and when the layer
  /// is already the top surface. A layer buried under a newer route (the
  /// chat the user opened from the voice panel's session switcher) is
  /// swapped to a fresh layer above it in the same frame, so the live view
  /// reparents instead of double-mounting its GlobalKey.
  @visibleForTesting
  Future<void> presentNarrowPresentationAboveRoute() async {
    if (!mounted || !isNarrow) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    if (!navigator.canPop()) return;
    final existing = narrowPresentationRoute;
    if (existing != null) {
      if (existing.isCurrent) return;
      narrowPresentationRoute = null;
      navigator.removeRoute(existing);
    }
    final route = PageRouteBuilder<void>(
      settings: const RouteSettings(name: '/narrow-voice-presentation'),
      // Not opaque: during the reveal fade the covering chat stays painted
      // underneath, exactly like the shell-Stack surface fades over its
      // section. The panel paints its own opaque canvas once revealed.
      opaque: false,
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (routeContext, animation, secondaryAnimation) => Material(
        type: MaterialType.transparency,
        child: _NarrowPresentationHost(shell: this),
      ),
    );
    narrowPresentationRoute = route;
    unawaited(
      navigator.push(route).whenComplete(() {
        if (identical(narrowPresentationRoute, route)) {
          narrowPresentationRoute = null;
        }
      }),
    );
  }

  /// The narrow-route branch of [minimizePresentedApp] (route-owned
  /// surface): fades the layer out, removes it, and clears the active
  /// presentation in the SAME frame so the shell's offstage keep-alive copy
  /// reparents the live view without ever double-mounting its GlobalKey.
  /// Returns true when handled. The fade runs on the LAYER's own controller
  /// — the shell's [presentationReveal] ticker is muted while the shell
  /// route sits under the covering route, so it cannot animate here.
  /// Internal: shared across the wide_layout_shell facade files.
  Future<bool> minimizePresentedAppOverNarrowRoute(
    MessengerAppPresentation presentation,
    int epoch,
  ) async {
    final route = narrowPresentationRoute;
    if (route == null || !mounted) return false;
    await narrowPresentationFadeOut?.call();
    if (!mounted || presentationEpoch != epoch) return true;
    await teardownNarrowPresentationRoute();
    setState(() {
      appPresentation = null;
      restoreSidebarAfterPresentation();
    });
    return true;
  }

  /// The narrow-route branch of [dismissPresentedSurface] (route-owned
  /// surface): the existing close lifecycle (remove from [runningApps])
  /// after the layer fades out and is removed. Returns true when handled.
  /// Internal: shared across the wide_layout_shell facade files.
  Future<bool> dismissPresentedSurfaceOverNarrowRoute(
    MessengerAppPresentation? closingApp,
    int epoch,
  ) async {
    final route = narrowPresentationRoute;
    if (route == null || !mounted) return false;
    await narrowPresentationFadeOut?.call();
    if (!mounted || presentationEpoch != epoch) return true;
    await teardownNarrowPresentationRoute();
    setState(() {
      if (closingApp != null) runningApps.remove(closingApp);
      appPresentation = null;
      filesPresentation = null;
      restoreSidebarAfterPresentation();
    });
    return true;
  }

  /// Removes the presentation layer route (instant, no pop disposition —
  /// the hosted JsAppView vetoes pops while chrome-embedded). Removal and
  /// the shell's next build land in the same frame, so the live view
  /// reparents from the layer to the shell's keep-alive copy instead of
  /// remounting across frames.
  @visibleForTesting
  Future<void> teardownNarrowPresentationRoute() async {
    final route = narrowPresentationRoute;
    if (route == null || !mounted) return;
    narrowPresentationRoute = null;
    Navigator.of(context, rootNavigator: true).removeRoute(route);
  }

  /// Folds the presentation layer back into the wide shell once the window
  /// stopped being narrow (the same fold window as the narrow chat route).
  /// Two frames: the route unmounts first ([narrowPresentationFoldPending]
  /// suppresses wide composition that frame — reparenting the live view
  /// across the resize frame mutates render objects mid-layout), then the
  /// wide body recomposes the presented app docked, like every other
  /// presented app.
  /// Internal: shared across the wide_layout_shell facade files.
  void foldNarrowPresentationIntoWide() {
    if (!mounted || isNarrow) return;
    final route = narrowPresentationRoute;
    if (route == null) return;
    setState(() {
      narrowPresentationRoute = null;
      narrowPresentationFoldPending = true;
      presentationReveal.value = 0;
      appPresentation?.fullScreen = false;
    });
    Navigator.of(context, rootNavigator: true).removeRoute(route);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !narrowPresentationFoldPending) return;
      setState(() => narrowPresentationFoldPending = false);
      // AC5/E5: the fold parked the reveal at 0 for the reparenting frame;
      // re-arm the wide dock's entrance now that the wide body owns the
      // surface again — otherwise a live call stays invisible (zero-width,
      // Opacity(0), pointer-transparent) after narrow→wide.
      if (appPresentation != null) presentSurface();
    });
  }
}

/// The route layer's content host: renders the shell's presented surface
/// and refreshes it whenever the shell's presentation state mutates (the
/// shell's setState funnel calls [WideLayoutShellState.narrowPresentationRefresh]).
final class _NarrowPresentationHost extends StatefulWidget {
  const _NarrowPresentationHost({required this.shell});

  final WideLayoutShellState shell;

  @override
  State<_NarrowPresentationHost> createState() =>
      _NarrowPresentationHostState();
}

final class _NarrowPresentationHostState extends State<_NarrowPresentationHost>
    with SingleTickerProviderStateMixin {
  /// The layer's OWN entrance/exit controller: the shell's
  /// [WideLayoutShellState.presentationReveal] ticker is muted while the
  /// shell route sits under the covering chat route, so the layer animates
  /// on its own clock (its subtree is the top route — tickers enabled).
  late final AnimationController reveal = AnimationController(
    vsync: this,
    duration: WideLayoutShellState.presentationRevealDuration,
    value: 0,
  );

  bool _entranceArmed = true;

  @override
  void initState() {
    super.initState();
    widget.shell.narrowPresentationRefresh = _refresh;
    widget.shell.narrowPresentationFadeOut = _fadeOut;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_entranceArmed) return;
    _entranceArmed = false;
    if (FaMotion.reduceMotionOf(context)) {
      reveal.value = 1;
    } else {
      reveal.forward();
    }
  }

  @override
  void dispose() {
    if (identical(widget.shell.narrowPresentationRefresh, _refresh)) {
      widget.shell.narrowPresentationRefresh = null;
    }
    if (identical(widget.shell.narrowPresentationFadeOut, _fadeOut)) {
      widget.shell.narrowPresentationFadeOut = null;
    }
    reveal.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _fadeOut() {
    if (FaMotion.reduceMotionOf(context)) {
      reveal.value = 0;
      return Future<void>.value();
    }
    return reveal.reverse();
  }

  @override
  Widget build(BuildContext context) {
    // The same fade the shell's Stack applies to the presented surface —
    // the layer fades in on present and out on minimize/close.
    return AnimatedBuilder(
      key: narrowVoicePresentationSurfaceKey,
      animation: reveal,
      builder: (context, _) {
        final t = Curves.easeInOutCubic.transform(reveal.value);
        return IgnorePointer(
          ignoring: t < .02,
          child: Opacity(
            opacity: t,
            child: widget.shell.buildPresentedSurface(),
          ),
        );
      },
    );
  }
}
