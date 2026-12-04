import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pumpHost(
    WidgetTester tester, {
    required PanelDockSide side,
    required VoidCallback onSwap,
    required VoidCallback onToggleCollapse,
    required VoidCallback onClose,
    List<double>? resizeDeltas,
    bool collapsed = false,
  }) async {
    final clock = ClockPanelApp();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PanelHost(
            key: const ValueKey('panelHost'),
            dock: side,
            app: clock,
            width: 360,
            collapsed: collapsed,
            onSwap: onSwap,
            onToggleCollapse: onToggleCollapse,
            onClose: onClose,
            onResize: (width) => resizeDeltas?.add(width),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('the header exposes swap, collapse and close actions', (
    tester,
  ) async {
    var swapped = false;
    var collapsed = false;
    var closed = false;
    await pumpHost(
      tester,
      side: PanelDockSide.left,
      onSwap: () => swapped = true,
      onToggleCollapse: () => collapsed = true,
      onClose: () => closed = true,
    );
    expect(find.byKey(const ValueKey('panelHostHeader')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('panelHostSwap')));
    await tester.tap(find.byKey(const ValueKey('panelHostCollapse')));
    await tester.tap(find.byKey(const ValueKey('panelHostClose')));
    expect(swapped, isTrue);
    expect(collapsed, isTrue);
    expect(closed, isTrue);
  });

  testWidgets('the app content mounts and keeps state while collapsed', (
    tester,
  ) async {
    final clock = ClockPanelApp();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PanelHost(
            dock: PanelDockSide.left,
            app: clock,
            width: 360,
            collapsed: true,
            onSwap: () {},
            onToggleCollapse: () {},
            onClose: () {},
            onResize: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    // Collapsed: the app stays MOUNTED (state preserved — AC3) but hidden.
    expect(clock.mounted, isTrue);
  });

  testWidgets('a left-dock drag toward the right grows the panel', (
    tester,
  ) async {
    final deltas = <double>[];
    await pumpHost(
      tester,
      side: PanelDockSide.left,
      onSwap: () {},
      onToggleCollapse: () {},
      onClose: () {},
      resizeDeltas: deltas,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('panelHostResizeHandle'))),
    );
    await gesture.moveBy(const Offset(24, 0));
    await gesture.up();
    expect(deltas.last, greaterThan(360));
  });

  testWidgets('a right-dock drag toward the right shrinks the panel', (
    tester,
  ) async {
    final deltas = <double>[];
    await pumpHost(
      tester,
      side: PanelDockSide.right,
      onSwap: () {},
      onToggleCollapse: () {},
      onClose: () {},
      resizeDeltas: deltas,
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('panelHostResizeHandle'))),
    );
    await gesture.moveBy(const Offset(24, 0));
    await gesture.up();
    expect(deltas.last, lessThan(360));
  });

  testWidgets('a crashed embedded app shows the error slate inside the panel', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PanelHost(
            dock: PanelDockSide.right,
            app: _ExplodingPanelApp(),
            width: 360,
            collapsed: false,
            onSwap: () {},
            onToggleCollapse: () {},
            onClose: () {},
            onResize: (_) {},
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('This panel has crashed'), findsOneWidget);
  });
}

final class _ExplodingPanelApp implements PanelApp {
  @override
  String get appId => 'exploding';

  @override
  String get title => 'Exploding';

  @override
  Widget build(BuildContext context) => throw StateError('boom');

  @override
  void resize(Size size) {}

  @override
  void unmount() {}
}
