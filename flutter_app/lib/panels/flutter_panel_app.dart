// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'panel_app.dart';
import 'panel_messaging.dart';

/// Build-time registry of embedded Flutter panel modules (gh-2620 I3):
/// products register their `flutterApps` builders while compiling — there
/// is NO runtime install path. A `builderFor` miss is final: an id the
/// product build did not register can never appear as a panel.
final class FlutterPanelApps {
  FlutterPanelApps._();

  static final Map<String, WidgetBuilder> _builders = {};

  /// Build wiring (the product build script's generated registration) —
  /// never app code at runtime.
  static void register(String id, WidgetBuilder builder) =>
      _builders[id] = builder;

  static WidgetBuilder? builderFor(String id) => _builders[id];

  /// Test seam only (the registry itself has no uninstall API).
  static void unregisterForTest(String id) => _builders.remove(id);
}

/// One embedded Dart module docked in a panel: fully trusted product code
/// (it ships inside the signed build), resolved through [FlutterPanelApps]
/// at build time — never installable at runtime (I3).
class FlutterPanelApp implements PanelApp {
  FlutterPanelApp({
    required this.id,
    required this.title,
    required this.entry,
    required this.widgetBuilder,
    this.messaging,
  }) : docks = entry.docks
           .where(
             (dock) =>
                 dock == FaProductPanelDock.left ||
                 dock == FaProductPanelDock.right,
           )
           .toList();

  @override
  String get appId => id;

  final String id;

  @override
  final String title;

  /// The parsed profile declaration (`flutterApps[i]`): its [FaProductFlutterApp.entry]
  /// names the build-registered symbol this app was constructed from.
  final FaProductFlutterApp entry;

  final List<FaProductPanelDock> docks;

  /// The build-registered widget factory (the `entry` symbol's target).
  final WidgetBuilder widgetBuilder;

  /// gh-2620: this module's [PanelMessaging] twin (send/listen over the
  /// shell's message hub) — the module receives it from its registered
  /// builder closure at product-build time. Null = the module opted out
  /// of messaging.
  final PanelMessaging? messaging;

  bool unmounted = false;

  @override
  Widget build(BuildContext context) {
    unmounted = false;
    return widgetBuilder(context);
  }

  @override
  void resize(Size size) {}

  @override
  void unmount() => unmounted = true;
}

/// The contract's first fixture app (gh-2620 AC6): a clock panel honoring
/// the shell theme tokens. Products register it explicitly
/// (`FlutterPanelApps.register('clock', (context) => ClockPanelApp()...)`);
/// it demonstrates the full contract — mount, resize, theme, unmount.
class ClockPanelApp implements PanelApp {
  final ClockPanelViewState state = ClockPanelViewState();

  bool get mounted => state.mounted;
  bool get unmounted => state.unmounted;

  @override
  String get appId => 'clock';

  @override
  String get title => 'Clock';

  @override
  Widget build(BuildContext context) {
    state.mounted = true;
    return ClockPanelView(state: state);
  }

  @override
  void resize(Size size) {}

  @override
  void unmount() {
    state
      ..mounted = false
      ..unmounted = true
      ..dispose();
  }
}

/// The clock's timer owner: started on mount, cancelled on unmount — the
/// no-orphan-timer shape the panel lifecycle demands (AC3 by analogy).
class ClockPanelViewState {
  bool mounted = false;
  bool unmounted = false;
  Timer? _ticker;
  void Function()? onTick;

  /// Test/golden seam: pin the face's time source for determinism.
  DateTime Function() now = DateTime.now;

  void _ensureTicker() {
    if (_ticker != null || !mounted) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => onTick?.call());
  }

  void dispose() {
    _ticker?.cancel();
    _ticker = null;
  }
}

/// The clock face: theme-token driven (no hardcoded shell colors).
class ClockPanelView extends StatefulWidget {
  const ClockPanelView({super.key, required this.state});

  final ClockPanelViewState state;

  @override
  State<ClockPanelView> createState() => _ClockPanelViewState();
}

class _ClockPanelViewState extends State<ClockPanelView> {
  String _time = '';

  @override
  void initState() {
    super.initState();
    _tick();
    widget.state.onTick = _tick;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() => widget.state._ensureTicker());
      }
    });
  }

  void _tick() {
    final now = widget.state.now();
    final text =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}';
    if (text == _time) return;
    if (mounted) setState(() => _time = text);
  }

  @override
  void dispose() {
    widget.state.onTick = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Text(
        _time,
        style: Theme.of(context).textTheme.displayMedium?.copyWith(
          color: colors.primary,
          fontFeatures: const [],
        ),
      ),
    );
  }
}
