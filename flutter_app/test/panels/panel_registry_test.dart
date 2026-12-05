import 'package:fa/panels/panel_registry.dart';
import 'package:fa/panels/panel_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PanelRegistry state machine (gh-2620 UT-DOCK-1)', () {
    test('open/close round-trips per dock', () {
      final registry = PanelRegistry();
      expect(registry.placements, isEmpty);
      registry.open(
        appId: 'pricing',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      expect(registry.isOpen('pricing'), isTrue);
      expect(registry.placements[PanelDock.left]?.appId, 'pricing');
      registry.close('pricing');
      expect(registry.isOpen('pricing'), isFalse);
      expect(registry.placements, isEmpty);
    });

    test('opening on an occupied dock replaces the occupant (last wins)', () {
      final registry = PanelRegistry();
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.open(
        appId: 'b',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      expect(registry.placements[PanelDock.left]?.appId, 'b');
      expect(registry.isOpen('a'), isFalse);
    });

    test('toggle opens a closed app and closes an open one', () {
      final registry = PanelRegistry();
      expect(
        registry.toggle(
          appId: 'a',
          kind: PanelKind.jsr,
          dock: FaProductPanelDock.right,
        ),
        isTrue,
      );
      expect(registry.isOpen('a'), isTrue);
      expect(
        registry.toggle(
          appId: 'a',
          kind: PanelKind.jsr,
          dock: FaProductPanelDock.right,
        ),
        isFalse,
      );
      expect(registry.isOpen('a'), isFalse);
    });

    test('swap moves an app to the other dock and displaces its occupant', () {
      final registry = PanelRegistry();
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.open(
        appId: 'b',
        kind: PanelKind.flutter,
        dock: FaProductPanelDock.right,
      );
      registry.swap('a');
      expect(registry.placements[PanelDock.right]?.appId, 'a');
      // The occupant was displaced (one instance per app, OQ-1).
      expect(registry.placements[PanelDock.left], isNull);
      expect(registry.isOpen('b'), isFalse);
    });

    test('swap flips the dock of the only open app', () {
      final registry = PanelRegistry();
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.swap('a');
      expect(registry.placements[PanelDock.right]?.appId, 'a');
      expect(registry.placements[PanelDock.left], isNull);
    });

    test('panels: single mode replaces the open panel (I2)', () {
      final registry = PanelRegistry(mode: FaProductPanelMode.single);
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.open(
        appId: 'b',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.right,
      );
      expect(registry.placements, hasLength(1));
      expect(registry.placements[PanelDock.right]?.appId, 'b');
    });

    test('a narrow viewport forces single-panel mode (I2)', () {
      final registry = PanelRegistry(viewportWidth: 1024);
      expect(registry.singlePanel, isTrue);
      registry.setViewport(1280);
      expect(registry.singlePanel, isFalse);
    });

    test('opening without `available` yields to the chat readable minimum '
        '(I1: a persisted 720 width on a 1100px viewport)', () {
      final registry = PanelRegistry(viewportWidth: 1100)
        // Simulate the persisted geometry: the app is known with a 720
        // width, then re-opened on the narrow viewport.
        ..setViewport(1100);
      registry.open(
        appId: 'wide-app',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
        width: 720,
      );
      final width = registry.placements[PanelDock.left]?.width ?? 0;
      // available = 1100 - 480 (chat minimum) - 320 (chrome budget).
      expect(width, lessThanOrEqualTo(1100 - panelChatMinWidth));
      // The chat keeps at least its readable minimum.
      expect(
        1100 - panelChromeWidthBudget - width,
        greaterThanOrEqualTo(panelChatMinWidth),
      );
    });

    test('collapsing to a narrow viewport keeps the left dock (I2)', () {
      final registry = PanelRegistry(viewportWidth: 1600);
      registry.open(
        appId: 'left-app',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.open(
        appId: 'right-app',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.right,
      );
      registry.setViewport(1000);
      expect(registry.placements, hasLength(1));
      expect(registry.placements[PanelDock.left]?.appId, 'left-app');
    });

    test('setWidth clamps to the panel bounds', () {
      final registry = PanelRegistry();
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.setWidth('a', 100);
      expect(registry.placements[PanelDock.left]!.width, panelMinWidth);
      registry.setWidth('a', 100000);
      expect(registry.placements[PanelDock.left]!.width, panelMaxWidth);
    });

    test('clampPanelWidth respects the available width', () {
      expect(clampPanelWidth(400, available: 800), 400);
      expect(clampPanelWidth(10000, available: 800), panelMaxWidth);
      expect(clampPanelWidth(100, available: 200), panelMinWidth);
      expect(
        clampPanelWidth(panelMaxWidth + 100, available: 10000),
        panelMaxWidth,
      );
    });

    test('open persists geometry per app id (AC7)', () async {
      final env = MemoryExecutionEnv();
      final registry = PanelRegistry(store: PanelStore(env));
      registry.open(
        appId: 'pricing',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
        width: 420,
      );
      registry.setCollapsed('pricing', true);
      // A fresh registry restores the geometry.
      final revived = PanelRegistry(store: PanelStore(env));
      await revived.restore();
      final placement = revived.placements[PanelDock.left];
      expect(
        placement?.appId,
        isNull,
        reason: 'restore brings geometry, not open state',
      );
      revived.open(
        appId: 'pricing',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.auto,
      );
      final opened = revived.placements[PanelDock.left]!;
      expect(
        opened.dock,
        PanelDock.left,
        reason: 'auto resolves to the persisted dock',
      );
      expect(opened.width, 420);
      expect(opened.collapsed, isTrue);
    });

    test('closeAllJsr keeps embedded flutter panels open (AC9)', () {
      final registry = PanelRegistry();
      registry.open(
        appId: 'jsr',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.open(
        appId: 'clock',
        kind: PanelKind.flutter,
        dock: FaProductPanelDock.right,
      );
      registry.closeAllJsr();
      expect(registry.isOpen('jsr'), isFalse);
      expect(registry.isOpen('clock'), isTrue);
    });

    test('mutations notify listeners', () {
      final registry = PanelRegistry();
      var notified = 0;
      registry.addListener(() => notified++);
      registry.open(
        appId: 'a',
        kind: PanelKind.jsr,
        dock: FaProductPanelDock.left,
      );
      registry.close('a');
      expect(notified, 2);
    });
  });
}
