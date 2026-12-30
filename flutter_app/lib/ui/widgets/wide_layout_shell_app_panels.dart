// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_engine.dart' show JsAppEngine;
import 'package:fa/apps/js_app_navigation.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_host.dart';
import 'package:fa/panels/panel_messaging.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/screens/asr_settings_navigation.dart';
import 'package:fa/ui/widgets/wide_layout_shell_session_info.dart';
import 'package:fa/voice/voice_chat_panel.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/wide_layout_shell_narrow.dart';
import 'package:fa/ui/widgets/wide_layout_shell_voice_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// gh-2620 dock panels: the shell's left/right panel slots, the rail
/// `app` entry handler, and the panel app resolution (JSR runtime or an
/// embedded Flutter module). Stock shells never open a panel — the dock
/// slots render nothing and the rail gains no rows (REG-STOCK-1).
extension WideLayoutShellAppPanels on WideLayoutShellState {
  /// Builds the native Voice Chat body hosted in the shared app chrome by
  /// the app-presentation path (same header/actions as every other app).

  /// Overflow-menu action for the hosted Voice Chat app (open the shared
  /// voice-model settings for the active session's service).
  void openVoiceChatModelsSettings() {
    final service = widget.manager.active?.service;
    if (service != null) unawaited(openModelSettings(service));
  }

  Widget buildVoiceChatPanelView() => VoiceChatPanelView(
    hub: voiceAgentsHub,
    onOpenSlotSettings: (service, slot) => openMediaSlotSettings(
      context,
      service: service,
      slot: slot,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
    ),
    onOpenModelsSettings: openModelSettings,
    onStartActiveVoice: startVoiceForActiveSession,
    onOpenSession: (sessionId) => unawaited(openSessionById(sessionId)),
  );

  /// The placement rendered on [side]. Single-panel mode (I2) renders the
  /// ONE open panel on the LEFT position regardless of its dock request.
  PanelPlacement? panelPlacementForSide(PanelDockSide side) {
    final placements = panelRegistry.placements;
    if (panelRegistry.singlePanel) {
      if (side != PanelDockSide.left) return null;
      return placements.values.singleOrNull;
    }
    final dock = side == PanelDockSide.left ? PanelDock.left : PanelDock.right;
    return placements[dock];
  }

  /// The resolved PanelApp for [placement] — cached per id so collapse/
  /// reveal never remounts the app (AC3 state preservation).
  PanelApp? panelAppFor(PanelPlacement placement) {
    final cached = panelApps[placement.appId];
    if (cached != null) return cached;
    return switch (placement.kind) {
      PanelKind.flutter => _flutterPanelApp(placement.appId),
      PanelKind.jsr => _jsrPanelApp(placement),
    };
  }

  /// The embedded module for a profile `flutterApps` id — its builder
  /// must be registered by the product build (I3: build-time only). A
  /// missing builder is a product-build bug: log it and render nothing
  /// rather than crashing the shell.
  PanelApp? _flutterPanelApp(String appId) {
    final product = ProductConfigScope.of(context);
    final declared = product.flutterApps
        .where((app) => app.id == appId)
        .singleOrNull;
    final builder = FlutterPanelApps.builderFor(appId);
    if (declared == null || builder == null) {
      AppLog.i(
        'panels',
        'flutter panel "$appId" has no build-registered '
            'builder — the product build must register flutterApps entries',
      );
      return null;
    }
    final app = FlutterPanelApp(
      id: declared.id,
      title: declared.title,
      entry: declared,
      widgetBuilder: builder,
      // gh-2620 messaging: the embedded twin over the shell hub — gated
      // by the module's declared `panels` permission (I7 both sides).
      messaging: declared.permissions.contains('panels')
          ? PanelMessaging(hub: panelMessages, appId: declared.id)
          : null,
    );
    // The module is a messaging target only when it declared the panels
    // permission; acceptsFrom is deny-by-default (its own declaration).
    if (app.messaging != null) {
      panelMessages.register(
        PanelMessageTarget(
          appId: declared.id,
          acceptsFrom: declared.acceptsFrom,
          panelsPermitted: true,
          deliver: app.messaging!.deliver,
        ),
      );
    }
    return panelApps[appId] = app;
  }

  /// A JSR app docked in a panel: the same [JsrPanelApp] wiring the
  /// center Apps surface uses (same engine, same permission gate). The
  /// rail tap resolves the app info first ([togglePanelApp]) and caches
  /// it in [WideLayoutShellState.panelJsrApps].
  PanelApp? _jsrPanelApp(PanelPlacement placement) {
    final info = panelJsrApps[placement.appId];
    final service = widget.manager.active?.service;
    if (info == null || service == null) return null;
    final app = JsrPanelApp(
      app: info,
      env: service.env,
      permissionsStore: _panelPermissionsStore(service),
      llmHandler: service.completeOnce,
      // gh-2620: the docked app may dock/move itself (jsr.fa.panels.*).
      panelsHost: panelsBridgeCall,
      onSendToAgent: (message) =>
          forwardAppMessageToAgent(widget.manager, message),
      fsRevision: service.fsRevision,
      appService: service,
      onClose: () => panelRegistry.close(placement.appId),
      // gh-2620 messaging: the live engine registers as a message target
      // (re-armed on every reload — the map always holds the running
      // engine).
      onEngine: (engine) => _registerJsrPanelTarget(info, engine),
    );
    return panelApps[placement.appId] = app;
  }

  /// gh-2620 messaging: wires the JSR panel app into the message hub —
  /// the engine handle delivers `panels.message` events; `acceptsFrom`
  /// and the `panels` permission come from the app's manifest (I7: the
  /// fence is deny-by-default).
  void _registerJsrPanelTarget(JsAppInfo info, JsAppEngine engine) {
    panelEngines[info.id] = engine;
    panelMessages.register(
      PanelMessageTarget(
        appId: info.id,
        acceptsFrom: info.acceptsFrom,
        panelsPermitted: info.declaredPermissions.panels,
        deliver: (envelope) => engine.callEvent('panels.message', envelope),
      ),
    );
  }

  AppPermissionsStore _panelPermissionsStore(AgentService service) =>
      panelPermissionsStore ??= AppPermissionsStore(service.env, const {});

  /// The LEFT dock slot (between the sidebar and the chat) — null unless
  /// a panel is open.
  Widget? buildPanelDockSlot(
    PanelDockSide side, {
    required BoxConstraints constraints,
    required double railLeading,
    required double sidebarWidthNow,
    required double presentationWidthNow,
  }) {
    final placement = panelPlacementForSide(side);
    if (placement == null) return null;
    final app = panelAppFor(placement);
    if (app == null) return null;
    // Keep the viewport signal flowing (I2 single-panel mode) without
    // notifying during build.
    if (panelRegistry.viewportWidth != constraints.maxWidth) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        panelRegistry.setViewport(constraints.maxWidth);
      });
    }
    final otherDock = panelPlacementForSide(
      side == PanelDockSide.left ? PanelDockSide.right : PanelDockSide.left,
    );
    final presentationConsumes =
        side == PanelDockSide.right && presentationMounted;
    final available =
        constraints.maxWidth -
        railLeading -
        sidebarWidthNow -
        panelChatMinWidth -
        (otherDock?.width ?? 0) -
        (presentationConsumes ? presentationWidthNow : 0);
    final jsrInfo = panelJsrApps[placement.appId];
    final service = widget.manager.active?.service;
    final present = jsAppPanelPresenter;
    return PanelHost(
      key: ValueKey('panelDock-${side.name}'),
      dock: side,
      app: app,
      width: placement.width,
      collapsed: placement.collapsed,
      onPresent: _panelPresentCallback(jsrInfo, service, present),
      onSwap: () => panelRegistry.swap(placement.appId),
      onToggleCollapse: () =>
          panelRegistry.setCollapsed(placement.appId, !placement.collapsed),
      onClose: () => panelRegistry.close(placement.appId),
      onResize: (width) =>
          panelRegistry.setWidth(placement.appId, width, available: available),
    );
  }

  VoidCallback? _panelPresentCallback(
    JsAppInfo? info,
    AgentService? service,
    JsAppPanelPresenter? present,
  ) {
    if (info == null) return null;
    return _panelPresentForService(info, service, present);
  }

  VoidCallback? _panelPresentForService(
    JsAppInfo info,
    AgentService? service,
    JsAppPanelPresenter? present,
  ) {
    if (service == null || present == null) return null;
    return () => unawaited(
      present(
        context: context,
        app: info,
        service: service,
        appService: service,
        permissionsStore: _panelPermissionsStore(service),
      ),
    );
  }

  /// The rail `app` entry tap (gh-2620 AC1): opens the app in its dock;
  /// a second tap toggles it closed. Resolves the app kind: an embedded
  /// `flutterApps` id or a JSR app (bundled/installed — info cached for
  /// the slot).
  Future<void> togglePanelApp(FaProductRailApp entry) async {
    if (!mounted) return;
    final product = ProductConfigScope.of(context);
    final embedded = product.flutterApps
        .where((app) => app.id == entry.appId)
        .singleOrNull;
    if (embedded != null) {
      _toggleResolvedPanelApp(entry, PanelKind.flutter, embedded.title);
      return;
    }
    final info = panelJsrApps[entry.appId] ?? await _resolveRailJsrApp(entry);
    if (!mounted || info == null) return;
    panelJsrApps[entry.appId] = info;
    await _openResolvedRailApp(entry, info);
  }

  /// Resolves a JSR rail app from the running presentations first, then from
  /// the store — [AppsStore.findInstalledApp] seeds the bundled apps, so the
  /// product's FIRST Apps surface can be a rail tap.
  Future<JsAppInfo?> _resolveRailJsrApp(FaProductRailApp entry) async {
    final running = runningApps
        .where((presentation) => presentation.app.id == entry.appId)
        .firstOrNull
        ?.app;
    if (running != null) return running;
    final service = widget.manager.active?.service;
    if (service == null) return null;
    try {
      final resolved = await AppsStore(
        service.env,
      ).findInstalledApp(entry.appId);
      if (resolved == null) {
        AppLog.i(
          'panels',
          'rail app "${entry.appId}" is neither a flutterApps id nor an '
              'installed JSR app — nothing to dock',
        );
      }
      return resolved;
    } on Object catch (error) {
      AppLog.i('panels', 'rail app "${entry.appId}" lookup failed: $error');
      return null;
    }
  }

  Future<void> _openResolvedRailApp(
    FaProductRailApp entry,
    JsAppInfo info,
  ) async {
    if (!mounted) return;
    if (entry.present) {
      await pushJsApp(
        context,
        manager: widget.manager,
        app: info,
        source: 'launcher',
      );
      return;
    }
    _toggleResolvedPanelApp(entry, PanelKind.jsr, info.name);
  }

  void _toggleResolvedPanelApp(
    FaProductRailApp entry,
    PanelKind kind,
    String title,
  ) {
    if (!mounted) return;
    _closeCenterInstance(entry.appId);
    // Last wins (OQ-1): docking on the right displaces a docked right
    // presentation; the left dock and the right presentation coexist.
    final resolvedDock = _enforceDeclaredDocks(
      entry.appId,
      panelRegistry.resolveDock(entry.dock, entry.appId),
      declared: _declaredDocksFor(
        entry.appId,
        embedded: ProductConfigScope.of(
          context,
        ).flutterApps.where((app) => app.id == entry.appId).singleOrNull,
      ),
    );
    if (resolvedDock == PanelDock.right && appPresentation != null) {
      unawaited(dismissPresentedSurface());
    }
    panelRegistry.toggle(
      appId: entry.appId,
      kind: kind,
      dock: resolvedDock == PanelDock.left
          ? FaProductPanelDock.left
          : FaProductPanelDock.right,
    );
  }

  /// gh-2620 E1: docking an app that is open in the center closes the
  /// center instance (one instance per app) — the panel opens with its
  /// persisted state (jsr.storage).
  void _closeCenterInstance(String appId) {
    if (section != WideShellSection.apps) return;
    updateShell(() => section = WideShellSection.chats);
    final navigator = appsNavigatorKey.currentState;
    navigator?.popUntil((route) => route.isFirst);
  }

  /// gh-2620: the open_app `dock` arg seam — opens the app in the
  /// requested dock (open, NOT toggle) and returns true; false lets the
  /// caller keep its center push (e.g. the shell cannot dock right now).
  Future<bool> presentDockedJsApp({
    required BuildContext context,
    required JsAppInfo app,
    required FaProductPanelDock dock,
  }) async {
    if (!mounted) return false;
    final product = ProductConfigScope.of(context);
    final embedded = product.flutterApps
        .where((candidate) => candidate.id == app.id)
        .singleOrNull;
    if (embedded != null && FlutterPanelApps.builderFor(app.id) == null) {
      return false;
    }
    final resolvedDock = _enforceDeclaredDocks(
      app.id,
      panelRegistry.resolveDock(dock, app.id),
      declared: _declaredDocksFor(app.id, embedded: embedded),
    );
    if (resolvedDock == PanelDock.right && appPresentation != null) {
      unawaited(dismissPresentedSurface());
    }
    _closeCenterInstance(app.id);
    panelJsrApps[app.id] = app;
    panelRegistry.open(
      appId: app.id,
      kind: embedded != null ? PanelKind.flutter : PanelKind.jsr,
      dock: FaProductPanelDock.values.byName(resolvedDock.name),
    );
    return true;
  }

  /// The declared docks for [appId] (review T5): an embedded module's
  /// profile declaration, or both docks for a JSR app (no declaration).
  List<FaProductPanelDock> _declaredDocksFor(
    String appId, {
    required FaProductFlutterApp? embedded,
  }) =>
      embedded?.docks ??
      const [FaProductPanelDock.left, FaProductPanelDock.right];

  /// T5: the declared docks gate every open seam. A request outside the
  /// declaration falls back to the first declared dock (logged) — a
  /// product that said `docks: ["left"]` is never opened right, no
  /// matter which seam asked (rail, open_app, or the app's own bridge).
  PanelDock _enforceDeclaredDocks(
    String appId,
    PanelDock requested, {
    required List<FaProductPanelDock> declared,
  }) {
    final dock = switch (requested) {
      PanelDock.left => FaProductPanelDock.left,
      PanelDock.right => FaProductPanelDock.right,
    };
    if (declared.contains(dock)) return requested;
    final fallback = switch (declared.first) {
      FaProductPanelDock.left => PanelDock.left,
      _ => PanelDock.right,
    };
    AppLog.i(
      'panels',
      'app "$appId" declared docks '
          '[${declared.map((d) => d.name).join(', ')}] — the "$dock" '
          'request falls back to "${fallback.name}"',
    );
    return fallback;
  }

  /// The `jsr.fa.panels.*` bridge host seam: the CALLING app asks the
  /// shell to dock itself. An app may target only its own content id
  /// (I5) — the engine passes the calling app's id, so there is nothing
  /// else to authorize here beyond the permission gate.
  Future<Map<String, Object?>> panelsBridgeCall(
    String appId, {
    required String method,
    required Map<String, Object?> args,
  }) async {
    if (!mounted) {
      return {'__error': 'the shell is not ready'};
    }
    // One case per seam keeps every branch in a small, separately
    // testable piece (app-crap-gate: each CC stays ≤ 12).
    switch (method) {
      case 'panels.open':
        return _panelsBridgeOpen(appId, args);
      case 'panels.close':
        panelRegistry.close(appId);
        return {'open': false};
      case 'panels.dock':
        return _panelsBridgeDock(appId, args);
      case 'panels.isOpen':
        return {'open': panelRegistry.isOpen(appId)};
      case 'panels.post':
        return _panelsPost(appId, args);
      case 'panels.onMessage':
        // The JS bootstrap calls this when the app assigns its listener.
        // Registration itself is bookkeeping — the hub delivers to any
        // registered TARGET; a miss drops harmlessly host-side.
        return {'listening': args['registered'] == true};
    }
    return {'__error': 'unknown panels method "$method"'};
  }

  /// `jsr.fa.panels.open` — the app asks the shell to dock itself.
  Future<Map<String, Object?>> _panelsBridgeOpen(
    String appId,
    Map<String, Object?> args,
  ) async {
    final side = switch (args['side']) {
      'right' => FaProductPanelDock.right,
      _ => FaProductPanelDock.left,
    };
    final embedded = ProductConfigScope.of(
      context,
    ).flutterApps.where((app) => app.id == appId).singleOrNull;
    final kind = embedded != null ? PanelKind.flutter : PanelKind.jsr;
    final blocked = kind == PanelKind.jsr
        ? await _resolvePanelJsrApp(appId)
        : null;
    if (blocked != null) return blocked;
    // T5: the declared docks gate the app's own open call too — a
    // product that declared `docks: ["left"]` cannot bridge its way
    // right.
    final allowedDock = _enforceDeclaredDocks(
      appId,
      panelRegistry.resolveDock(side, appId),
      declared: _declaredDocksFor(appId, embedded: embedded),
    );
    if (allowedDock == PanelDock.right && appPresentation != null) {
      unawaited(dismissPresentedSurface());
    }
    panelRegistry.open(
      appId: appId,
      kind: kind,
      dock: allowedDock == PanelDock.left
          ? FaProductPanelDock.left
          : FaProductPanelDock.right,
    );
    return {'open': true};
  }

  /// The JSR app info for a bridge open — cached, else resolved from the
  /// store. Returns an error map when the app is unknown/unresolvable
  /// (the caller short-circuits), null when nothing blocks the open.
  Future<Map<String, Object?>?> _resolvePanelJsrApp(String appId) async {
    if (panelJsrApps[appId] != null) return null;
    final service = widget.manager.active?.service;
    if (service == null) return null;
    try {
      final apps = await AppsStore(service.env).listApps();
      final resolved = apps.where((app) => app.id == appId).singleOrNull;
      if (resolved == null) {
        return {'__error': 'unknown app "$appId"'};
      }
      panelJsrApps[appId] = resolved;
    } on Object catch (error) {
      return {'__error': error.toString()};
    }
    return null;
  }

  /// `jsr.fa.panels.dock` — move this app's open panel to a dock.
  Future<Map<String, Object?>> _panelsBridgeDock(
    String appId,
    Map<String, Object?> args,
  ) async {
    final side = switch (args['side']) {
      'right' => PanelDock.right,
      _ => PanelDock.left,
    };
    if (!panelRegistry.isOpen(appId)) {
      return {'__error': 'the app has no open panel to move'};
    }
    // T5: a move to an undeclared dock rejects typed (the app
    // cannot relocate itself outside its product declaration).
    final declared = _declaredDocksFor(
      appId,
      embedded: ProductConfigScope.of(
        context,
      ).flutterApps.where((app) => app.id == appId).singleOrNull,
    );
    final requested = switch (side) {
      PanelDock.left => FaProductPanelDock.left,
      PanelDock.right => FaProductPanelDock.right,
    };
    if (!declared.contains(requested)) {
      return {'__error': 'dock-not-declared'};
    }
    panelRegistry.moveTo(appId, side);
    return {'side': side.name};
  }

  /// `jsr.fa.panels.post` — the app posts one message to another open
  /// app. The hub stamps `from` (the engine passes the CALLING app's id;
  /// a `from` can never be spoofed), enforces the I7 fence (the target's
  /// `acceptsFrom` + the `panels` permission on both sides), the 64 KiB
  /// JSON budget, E8 (self = typed no-op) and E9 (per-pair backpressure).
  Future<Map<String, Object?>> _panelsPost(
    String appId,
    Map<String, Object?> args,
  ) async {
    final to = (args['to'] ?? '').toString();
    final type = (args['type'] ?? '').toString();
    final outcome = await panelMessages.send(
      from: appId,
      to: to,
      type: type,
      payload: args['payload'],
    );
    if (outcome.accepted) {
      return {
        'delivered': true,
        if (outcome.backpressured) 'backpressured': true,
      };
    }
    return switch (outcome.rejection!) {
      PanelSendRejection.targetNotOpen => {'__error': 'target-not-open'},
      PanelSendRejection.payloadTooLarge => {'__error': 'payload-too-large'},
      PanelSendRejection.invalidArgument => {'__error': 'invalid-argument'},
      // E8: messaging to self resolves as a typed no-op, not a loop.
      PanelSendRejection.selfNoOp => {
        'delivered': false,
        'reason': 'self-no-op',
      },
      // I7: dropped host-side with a log — never delivered.
      PanelSendRejection.notAccepted => {
        'delivered': false,
        'reason': 'not-accepted',
      },
    };
  }

  /// The rail label for an app entry: the flutterApps title or the JSR
  /// app's name (cached from the last lookup), else the raw id.
  String panelRailLabel(FaProductRailApp entry) {
    final product = ProductConfigScope.of(context);
    for (final app in product.flutterApps) {
      if (app.id == entry.appId) return app.title;
    }
    final locale = Localizations.localeOf(context).toLanguageTag();
    return entry.titleFor(locale) ??
        panelJsrApps[entry.appId]?.displayName(locale) ??
        entry.appId;
  }
}
