// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/material.dart';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_engine.dart'
    show FaLlmHandler, FaPanelsHost, JsAppEngine;
import 'package:fa/apps/js_app_view.dart';
import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'flutter_panel_app.dart';

/// The gh-2620 panel-app contract. Both kinds implement it: a JSR app
/// ([JsrPanelApp] — the existing `jsr.render` runtime mounted into a panel,
/// zero new engine) and an embedded Dart module ([FlutterPanelApp] —
/// build-time only, I3).
///
/// Lifecycle: [build] mounts the content into the panel surface,
/// [resize] forwards the panel's live size, [unmount] releases the app
/// (a JSR engine disposes with the widget tree; embedded apps release
/// their own resources). Theme tokens come from the shell's
/// [FahColors]/[FaDesignTokens]/[Theme] — apps never hardcode shell
/// colors; i18n follows the shell locale; storage stays namespaced per
/// app id (JSR: the existing `jsr.storage` per-app file; embedded: their
/// own namespaced keys).
abstract interface class PanelApp {
  /// The app id — the rail/`flutterApps` id space.
  String get appId;

  /// The panel header title.
  String get title;

  /// The panel content.
  Widget build(BuildContext context);

  /// The panel's size changed (dock resize / window resize).
  void resize(Size size);

  /// The panel closed: release everything the app owns.
  void unmount();
}

/// Host-side glue: mounts a [PanelApp] into the widget tree, forwards
/// resizes from the layout, and guarantees [PanelApp.unmount] on disposal.
class PanelAppSurface extends StatefulWidget {
  const PanelAppSurface({super.key, required this.app, this.errorBuilder});

  final PanelApp app;

  /// Builds the in-panel error slate for a crashed app; null rethrows.
  final Widget Function(Object error)? errorBuilder;

  @override
  State<PanelAppSurface> createState() => _PanelAppSurfaceState();
}

class _PanelAppSurfaceState extends State<PanelAppSurface> {
  @override
  void dispose() {
    widget.app.unmount();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        late final Widget content;
        try {
          widget.app.resize(size);
          content = widget.app.build(context);
        } on Object catch (error) {
          final builder = widget.errorBuilder;
          if (builder == null) rethrow;
          content = builder(error);
        }
        return content;
      },
    );
  }
}

/// A JSR app docked in a panel (gh-2620): the same [JsAppView] the center
/// Apps surface pushes — same engine, same manifest, same permission gate,
/// zero new runtime. The panel chrome wires close to the host's registry.
class JsrPanelApp implements PanelApp {
  JsrPanelApp({
    required this.app,
    required this.env,
    required this.permissionsStore,
    required this.onClose,
    this.llmHandler,
    this.panelsHost,
    this.onSendToAgent,
    this.fsRevision,
    this.appService,
    this.onEngine,
  });

  final JsAppInfo app;
  final ExecutionEnv env;
  final AppPermissionsStore permissionsStore;
  final FaLlmHandler? llmHandler;

  /// gh-2620: the shell's dock-panels seam — lets a panel-docked app
  /// dock/move ITSELF via `jsr.fa.panels.*`.
  final FaPanelsHost? panelsHost;
  final Future<AgentService?> Function(FaAppMessage message)? onSendToAgent;
  final ValueNotifier<int>? fsRevision;
  final AgentService? appService;
  final VoidCallback onClose;

  /// gh-2620 messaging: surfaces the live engine to the panel host (the
  /// `panels.message` delivery handle). Fires on every boot/reload.
  final void Function(JsAppEngine engine)? onEngine;

  @override
  String get appId => app.id;

  @override
  String get title => app.name;

  @override
  Widget build(BuildContext context) {
    return JsAppView(
      app: app,
      env: env,
      permissionsStore: permissionsStore,
      llmHandler: llmHandler,
      panelsHost: panelsHost,
      onSendToAgent: onSendToAgent,
      fsRevision: fsRevision,
      agentService: appService,
      onEngine: onEngine,
      // Panel-hosted: no shell route chrome; the PanelHost owns the header.
      embeddedInPanel: true,
      panelChrome: JsAppPanelChrome(
        fullScreen: false,
        pinned: false,
        onFullScreen: () {},
        onPin: () {},
        onClose: onClose,
      ),
    );
  }

  /// The view follows the panel's constraints; the resize hook is part of
  /// the shared contract (embedded apps need it, the JS view does not).
  @override
  void resize(Size size) {}

  /// Closing the panel removes this widget from the tree — JsAppView's own
  /// dispose path tears the engine down (no orphan timer, AC3).
  @override
  void unmount() {}
}
