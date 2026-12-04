/// Golden (screenshot) tests for the gh-2620 panel subsystem:
/// `lib/panels/panel_host.dart` (the docked panel card: header actions,
/// resize handle, app surface), `lib/panels/panel_app.dart`
/// (PanelAppSurface error slate) and `lib/panels/flutter_panel_app.dart`
/// (the embedded-module contract + the clock fixture honoring theme
/// tokens). The staged clock keeps deterministic pixels: the face renders
/// a FIXED label through the same view the live app uses.
library;

import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa_ui/fa_ui.dart' show debugFaGlassAlwaysFake;
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

/// A clock whose face never ticks — deterministic pixels for the golden.
final class _FixedClockPanelApp implements PanelApp {
  @override
  String get appId => 'clock';

  @override
  String get title => 'Clock';

  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.schedule, color: Theme.of(context).colorScheme.primary),
        const SizedBox(height: 8),
        const Text('12:34'),
      ],
    ),
  );

  @override
  void resize(Size size) {}

  @override
  void unmount() {}
}

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(420, 600),
}) async {
  // pumpGolden wraps in its own MaterialApp+Scaffold.
  await pumpGolden(tester, child, size: size);
}

final class _CrashingPanelApp implements PanelApp {
  @override
  String get appId => 'crash';

  @override
  String get title => 'Crashing';

  @override
  Widget build(BuildContext context) => throw StateError('golden crash');

  @override
  void resize(Size size) {}

  @override
  void unmount() {}
}

void main() {
  setUpAll(ensureGoldenFonts);
  // HOST-INDEPENDENCE (gh-2620 CI): the panel card renders REAL backdrop
  // glass (GlassQuality.standard — a BackdropFilter group whose output is
  // platform-specific: the macOS runner's blur drifted 0.16-0.94% from
  // the Linux capture). Goldens pin the minimal glass quality (the same
  // seam debugFaGlassAlwaysFake gives the widget tests) so the four
  // baselines are pixel-identical on every host; the visual language is
  // covered by the widget/glass suites, not by cross-host blur noise.
  setUp(() => debugFaGlassAlwaysFake = true);
  tearDown(() => debugFaGlassAlwaysFake = false);

  testWidgets('an open panel renders header + app surface', (tester) async {
    await _pump(
      tester,
      PanelHost(
        dock: PanelDockSide.left,
        app: _FixedClockPanelApp(),
        width: 360,
        collapsed: false,
        onSwap: () {},
        onToggleCollapse: () {},
        onClose: () {},
        onResize: (_) {},
      ),
    );
    await expectGolden(tester, 'panel_host_open');
  });

  testWidgets('a collapsed panel renders the slim header state', (
    tester,
  ) async {
    await _pump(
      tester,
      PanelHost(
        dock: PanelDockSide.left,
        app: _FixedClockPanelApp(),
        width: 360,
        collapsed: true,
        onSwap: () {},
        onToggleCollapse: () {},
        onClose: () {},
        onResize: (_) {},
      ),
    );
    await expectGolden(tester, 'panel_host_collapsed');
  });

  testWidgets('a right-docked crashed app shows the in-panel slate', (
    tester,
  ) async {
    await _pump(
      tester,
      PanelHost(
        dock: PanelDockSide.right,
        app: _CrashingPanelApp(),
        width: 360,
        collapsed: false,
        onSwap: () {},
        onToggleCollapse: () {},
        onClose: () {},
        onResize: (_) {},
      ),
    );
    await expectGolden(tester, 'panel_host_error_slate');
  });

  testWidgets('the embedded clock fixture honors theme tokens', (tester) async {
    final clock = ClockPanelApp();
    // Deterministic face: pin the clock source to a fixed instant.
    clock.state.now = () => DateTime(2026, 12, 4, 12, 34);
    clock.state.mounted = true;
    await _pump(
      tester,
      PanelAppSurface(app: clock),
      size: const Size(360, 240),
    );
    await tester.pump();
    await expectGolden(tester, 'flutter_panel_app_clock');
  });
}
