// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_navigation.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_host.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// gh-2620 dock panels: the shell's left/right panel slots, the rail
/// `app` entry handler, and the panel app resolution (JSR runtime or an
/// embedded Flutter module). Stock shells never open a panel — the dock
/// slots render nothing and the rail gains no rows (REG-STOCK-1).
extension WideLayoutShellAppPanels on WideLayoutShellState {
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
    );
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
    );
    return panelApps[placement.appId] = app;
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
        (presentationConsumes ? presentationWidth : 0);
    return PanelHost(
      key: ValueKey('panelDock-${side.name}'),
      dock: side,
      app: app,
      width: placement.width,
      collapsed: placement.collapsed,
      onSwap: () => panelRegistry.swap(placement.appId),
      onToggleCollapse: () =>
          panelRegistry.setCollapsed(placement.appId, !placement.collapsed),
      onClose: () => panelRegistry.close(placement.appId),
      onResize: (width) =>
          panelRegistry.setWidth(placement.appId, width, available: available),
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
    final info =
        panelJsrApps[entry.appId] ??
        runningApps
            .where((presentation) => presentation.app.id == entry.appId)
            .firstOrNull
            ?.app;
    if (info != null) {
      panelJsrApps[entry.appId] = info;
      _toggleResolvedPanelApp(entry, PanelKind.jsr, info.name);
      return;
    }
    final service = widget.manager.active?.service;
    if (service == null) return;
    try {
      final apps = await AppsStore(service.env).listApps();
      final resolved = apps.where((app) => app.id == entry.appId).singleOrNull;
      if (!mounted) return;
      if (resolved == null) {
        AppLog.i(
          'panels',
          'rail app "${entry.appId}" is neither a flutterApps id nor an '
              'installed JSR app — nothing to dock',
        );
        return;
      }
      panelJsrApps[entry.appId] = resolved;
      _toggleResolvedPanelApp(entry, PanelKind.jsr, resolved.name);
    } on Object catch (error) {
      AppLog.i('panels', 'rail app "${entry.appId}" lookup failed: $error');
    }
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
    final resolvedDock = panelRegistry.resolveDock(entry.dock, entry.appId);
    if (resolvedDock == PanelDock.right && appPresentation != null) {
      unawaited(dismissPresentedSurface());
    }
    panelRegistry.toggle(appId: entry.appId, kind: kind, dock: entry.dock);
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
    final resolvedDock = panelRegistry.resolveDock(dock, app.id);
    if (resolvedDock == PanelDock.right && appPresentation != null) {
      unawaited(dismissPresentedSurface());
    }
    _closeCenterInstance(app.id);
    panelJsrApps[app.id] = app;
    panelRegistry.open(
      appId: app.id,
      kind: embedded != null ? PanelKind.flutter : PanelKind.jsr,
      dock: dock,
    );
    return true;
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
    switch (method) {
      case 'panels.open':
        final side = switch (args['side']) {
          'right' => FaProductPanelDock.right,
          _ => FaProductPanelDock.left,
        };
        final embedded = ProductConfigScope.of(
          context,
        ).flutterApps.where((app) => app.id == appId).singleOrNull;
        final kind = embedded != null ? PanelKind.flutter : PanelKind.jsr;
        if (kind == PanelKind.jsr && panelJsrApps[appId] == null) {
          final service = widget.manager.active?.service;
          if (service != null) {
            try {
              final apps = await AppsStore(service.env).listApps();
              final resolved = apps
                  .where((app) => app.id == appId)
                  .singleOrNull;
              if (resolved == null) {
                return {'__error': 'unknown app "$appId"'};
              }
              panelJsrApps[appId] = resolved;
            } on Object catch (error) {
              return {'__error': error.toString()};
            }
          }
        }
        if (side == FaProductPanelDock.right && appPresentation != null) {
          unawaited(dismissPresentedSurface());
        }
        panelRegistry.open(appId: appId, kind: kind, dock: side);
        return {'open': true};
      case 'panels.close':
        panelRegistry.close(appId);
        return {'open': false};
      case 'panels.dock':
        final side = switch (args['side']) {
          'right' => PanelDock.right,
          _ => PanelDock.left,
        };
        if (!panelRegistry.isOpen(appId)) {
          return {'__error': 'the app has no open panel to move'};
        }
        panelRegistry.moveTo(appId, side);
        return {'side': side.name};
      case 'panels.isOpen':
        return {'open': panelRegistry.isOpen(appId)};
    }
    return {'__error': 'unknown panels method "$method"'};
  }

  /// The rail label for an app entry: the flutterApps title or the JSR
  /// app's name (cached from the last lookup), else the raw id.
  String panelRailLabel(FaProductRailApp entry) {
    final product = ProductConfigScope.of(context);
    for (final app in product.flutterApps) {
      if (app.id == entry.appId) return app.title;
    }
    return panelJsrApps[entry.appId]?.name ?? entry.appId;
  }
}
