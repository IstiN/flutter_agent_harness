// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;

import 'package:fa/services/app_log.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'panel_store.dart';

/// Which side of the chat a gh-2620 panel docks on.
enum PanelDock { left, right }

/// Which runtime backs a panel app: a JSR app (runtime-installable) or an
/// embedded Flutter module (build-time only, I3).
enum PanelKind { jsr, flutter }

/// The persisted per-app geometry (gh-2620 AC7): the dock the user docked
/// the app on, its width and its collapse state — keyed by app id.
final class PanelGeometry {
  const PanelGeometry({
    required this.dock,
    required this.width,
    required this.collapsed,
  });

  factory PanelGeometry.fromJson(Map<String, Object?> json) => PanelGeometry(
    dock: switch (json['dock']) {
      'right' => PanelDock.right,
      _ => PanelDock.left,
    },
    width: (json['width'] as num?)?.toDouble() ?? panelDefaultWidth,
    collapsed: json['collapsed'] == true,
  );

  final PanelDock dock;
  final double width;
  final bool collapsed;

  Map<String, Object?> toJson() => {
    'dock': dock.name,
    'width': width,
    'collapsed': collapsed,
  };
}

/// One open panel placement: the app on one side with its live geometry.
@immutable
final class PanelPlacement {
  const PanelPlacement({
    required this.appId,
    required this.kind,
    required this.dock,
    required this.width,
    required this.collapsed,
  });

  final String appId;
  final PanelKind kind;
  final PanelDock dock;
  final double width;
  final bool collapsed;

  PanelPlacement withDock(PanelDock dock) => PanelPlacement(
    appId: appId,
    kind: kind,
    dock: dock,
    width: width,
    collapsed: collapsed,
  );

  PanelPlacement withWidth(double width) => PanelPlacement(
    appId: appId,
    kind: kind,
    dock: dock,
    width: width,
    collapsed: collapsed,
  );

  PanelPlacement withCollapsed(bool collapsed) => PanelPlacement(
    appId: appId,
    kind: kind,
    dock: dock,
    width: width,
    collapsed: collapsed,
  );
}

/// Panel geometry bounds (gh-2620 I1): the chat never shrinks below its
/// readable minimum, so a panel clamps to the width the shell's layout can
/// give it ([clampPanelWidth]); a panel itself never collapses below
/// [panelMinWidth].
const double panelMinWidth = 280;
const double panelMaxWidth = 720;
const double panelDefaultWidth = 360;

/// Below this viewport (or in `panels: "single"` mode) only ONE dock
/// exists (gh-2620 I2) — the same breakpoint the shell's floating
/// presentation uses.
const double panelSingleModeMaxViewport = 1080;

/// The chat's readable minimum the docks must respect (gh-2620 I1): the
/// shell computes a slot's available width as everything left of this.
const double panelChatMinWidth = 480;

/// Clamps a requested panel width to the bounds and the width the current
/// layout can give the panel ([available]) — the shell computes
/// `available` as everything left of the chat's readable minimum.
double clampPanelWidth(double requested, {required double available}) {
  final ceiling = math.max(panelMinWidth, math.min(panelMaxWidth, available));
  return requested.clamp(panelMinWidth, ceiling).toDouble();
}

/// The chrome (rail + sidebar + gutters) the open seams cannot account
/// for precisely — the registry's fallback budget when a caller opens a
/// panel without an explicit [clampPanelWidth] `available` (gh-2620 I1:
/// a persisted width must never push the chat below its readable
/// minimum).
const double panelChromeWidthBudget = 320;

/// The registry's fallback available: everything left of the chat's
/// readable minimum and the chrome budget.
double fallbackPanelAvailable(double viewportWidth) =>
    math.max(0, viewportWidth - panelChatMinWidth - panelChromeWidthBudget);

/// The panel state machine (gh-2620): at most one panel per side, one
/// instance per app, single-panel fallback (I2), geometry persisted per
/// app id (AC7) via [PanelStore].
class PanelRegistry extends ChangeNotifier {
  PanelRegistry({
    PanelStore? store,
    FaProductPanelMode mode = FaProductPanelMode.auto,
    double viewportWidth = double.infinity,
  }) {
    _store = store;
    _mode = mode;
    _viewportWidth = viewportWidth;
  }

  PanelStore? _store;

  /// Late wiring: the service env (and so the store) becomes available
  /// after the first shell dependencies resolve.
  void attachStore(PanelStore store) {
    if (identical(_store, store)) return;
    _store = store;
  }

  FaProductPanelMode _mode = FaProductPanelMode.auto;
  double _viewportWidth = double.infinity;
  final Map<PanelDock, PanelPlacement> _placements = {};
  final Map<String, PanelGeometry> _geometry = {};

  /// The open placements keyed by dock. In single-panel mode at most one
  /// entry exists (the most recently opened dock request).
  Map<PanelDock, PanelPlacement> get placements =>
      Map.unmodifiable(_placements);

  /// Whether only one dock exists right now (I2: `panels: "single"` or a
  /// viewport at/below the wide threshold).
  bool get singlePanel =>
      _mode == FaProductPanelMode.single ||
      _viewportWidth <= panelSingleModeMaxViewport;

  /// Applies the product's panel mode (profile `panels`).
  set mode(FaProductPanelMode mode) {
    if (_mode == mode) return;
    _mode = mode;
    _enforceSingleMode();
    notifyListeners();
  }

  /// The configured panel mode (profile `panels`).
  FaProductPanelMode get mode => _mode;

  /// The current viewport width; shrinking into single-panel mode keeps
  /// the LEFT dock and drops the right one (I2: left wins).
  set viewportWidth(double width) {
    if (_viewportWidth == width) return;
    _viewportWidth = width;
    _enforceSingleMode();
    notifyListeners();
  }

  /// Shell-layout viewport updates.
  void setViewport(double width) => viewportWidth = width;

  /// The last applied viewport width (the shell re-checks per layout).
  double get viewportWidth => _viewportWidth;

  void _enforceSingleMode() {
    if (!singlePanel || _placements.length <= 1) return;
    final left = _placements.remove(PanelDock.left);
    final right = _placements.remove(PanelDock.right);
    if (left != null) {
      _placements[PanelDock.left] = left;
    } else if (right != null) {
      _placements[PanelDock.left] = right;
    }
  }

  PanelPlacement? placementFor(String appId) => _placements.values
      .where((placement) => placement.appId == appId)
      .firstOrNull;

  bool isOpen(String appId) => placementFor(appId) != null;

  /// `auto` resolves to the app's persisted dock (AC7) or left — the same
  /// rule [open] applies, exposed for pre-open displacement checks.
  PanelDock resolveDock(FaProductPanelDock dock, String appId) =>
      switch (dock) {
        FaProductPanelDock.left => PanelDock.left,
        FaProductPanelDock.right => PanelDock.right,
        FaProductPanelDock.auto => _geometry[appId]?.dock ?? PanelDock.left,
      };

  /// Opens (or replaces) the panel on [dock]. `dock: auto` resolves to the
  /// app's persisted dock (AC7) or left. Geometry (width/collapsed) comes
  /// from the persisted per-app geometry when present.
  void open({
    required String appId,
    required PanelKind kind,
    required FaProductPanelDock dock,
    double? width,
    double? available,
  }) {
    final persisted = _geometry[appId];
    final resolvedDock = resolveDock(dock, appId);
    final placement = PanelPlacement(
      appId: appId,
      kind: kind,
      dock: resolvedDock,
      width: clampPanelWidth(
        width ?? persisted?.width ?? panelDefaultWidth,
        available: available ?? fallbackPanelAvailable(_viewportWidth),
      ),
      collapsed: persisted?.collapsed ?? false,
    );
    _openPlacement(placement);
    _persist(placement);
  }

  void _openPlacement(PanelPlacement placement) {
    // Single instance per app (OQ-1): drop the app from the other dock
    // first, then take the requested dock.
    _placements.removeWhere((_, value) => value.appId == placement.appId);
    if (singlePanel) _placements.clear();
    _placements[placement.dock] = placement;
    notifyListeners();
  }

  /// Rail-tap semantics: open the app when closed, close it when open.
  /// Returns whether the app is open afterwards.
  bool toggle({
    required String appId,
    required PanelKind kind,
    required FaProductPanelDock dock,
  }) {
    if (isOpen(appId)) {
      close(appId);
      return false;
    }
    open(appId: appId, kind: kind, dock: dock);
    return true;
  }

  /// Closes the app's panel (disposal is the host's job on notification).
  void close(String appId) {
    final had = isOpen(appId);
    if (!had) return;
    _placements.removeWhere((_, value) => value.appId == appId);
    notifyListeners();
  }

  /// The panel header «⇄»: moves the app to the other dock (displacing
  /// its occupant — one instance per app).
  void swap(String appId) {
    final placement = placementFor(appId);
    if (placement == null) return;
    final other = placement.dock == PanelDock.left
        ? PanelDock.right
        : PanelDock.left;
    _placements.remove(placement.dock);
    final moved = placement.withDock(other);
    _placements
      ..removeWhere((_, value) => value.appId == appId)
      ..[other] = moved;
    _persist(moved);
    notifyListeners();
  }

  /// Resize (drag handle): clamped by [clampPanelWidth] against
  /// [available] — the width the layout can give the panel after the
  /// chat's readable minimum (I1).
  void setWidth(String appId, double width, {double? available}) {
    final placement = placementFor(appId);
    if (placement == null) return;
    final clamped = placement.withWidth(
      clampPanelWidth(
        width,
        available: available ?? fallbackPanelAvailable(_viewportWidth),
      ),
    );
    _placements[clamped.dock] = clamped;
    _persist(clamped);
    notifyListeners();
  }

  /// Closes every panel docked on [dock] (a dock is single-tenant: a
  /// presentation taking the right side displaces its panel, last wins).
  void closeDock(PanelDock dock) {
    if (!_placements.containsKey(dock)) return;
    _placements.remove(dock);
    notifyListeners();
  }

  /// The panels-bridge `dock(side)`: moves the app to [dock] exactly —
  /// displacing that dock's occupant (single instance, last wins).
  void moveTo(String appId, PanelDock dock) {
    final placement = placementFor(appId);
    if (placement == null || placement.dock == dock) return;
    final moved = placement.withDock(dock);
    _placements
      ..remove(placement.dock)
      ..removeWhere((_, value) => value.appId == appId)
      ..[dock] = moved;
    _persist(moved);
    notifyListeners();
  }

  void setCollapsed(String appId, bool collapsed) {
    final placement = placementFor(appId);
    if (placement == null) return;
    final updated = placement.withCollapsed(collapsed);
    _placements[updated.dock] = updated;
    _persist(updated);
    notifyListeners();
  }

  /// Session fence (AC9): sign-out/account switch closes every JSR panel;
  /// embedded Flutter panels stay (they re-resolve identity from the
  /// product session).
  void closeAllJsr() {
    final before = Map.of(_placements);
    _placements.removeWhere((_, value) => value.kind == PanelKind.jsr);
    if (before.length == _placements.length) return;
    notifyListeners();
  }

  /// Loads the persisted per-app geometry (side, width, collapsed) — NOT
  /// open placements: a reload never force-opens panels, it only restores
  /// their geometry for the next open (AC7).
  Future<void> restore() async {
    final store = _store;
    if (store == null) return;
    final loaded = await store.load();
    if (identical(loaded, _geometry)) return;
    _geometry
      ..clear()
      ..addAll(loaded);
  }

  /// Fire-and-forget persistence: a failed write must never fail the UI
  /// interaction that produced it.
  void _persist(PanelPlacement placement) {
    final store = _store;
    if (store == null) return;
    _geometry[placement.appId] = PanelGeometry(
      dock: placement.dock,
      width: placement.width,
      collapsed: placement.collapsed,
    );
    unawaited(
      store.save(_geometry).catchError((Object error) {
        AppLog.i('panels', 'panel geometry persist failed: $error');
      }),
    );
  }
}
