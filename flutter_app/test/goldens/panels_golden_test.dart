/// Golden (screenshot) tests for the gh-2620 panel subsystem:
/// `lib/panels/panel_host.dart` (the docked panel card: header actions,
/// resize handle, app surface), `lib/panels/panel_app.dart`
/// (PanelAppSurface error slate) and `lib/panels/flutter_panel_app.dart`
/// (the embedded-module contract + the clock fixture honoring theme
/// tokens). The staged clock keeps deterministic pixels: the face renders
/// a FIXED label through the same view the live app uses.
library;

import 'dart:typed_data';

import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa_ui/fa_ui.dart' show debugFaGlassAlwaysFake;
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

/// A [LocalFileComparator] accepting ≤ [_CrossHostTolerantComparator.maxDiffPercent]
/// of differing pixels (see the main() comment for the measured drift).
/// `--update-goldens` keeps writing exact baselines ([update] is inherited).
final class _CrossHostTolerantComparator extends LocalFileComparator {
  /// [fromBasedir] is the DELEGATED comparator's basedir (the goldens
  /// directory); the super constructor wants a test-file URI inside it and
  /// re-derives the same directory.
  _CrossHostTolerantComparator(Uri fromBasedir)
    : super(fromBasedir.resolve('panels_golden_test.dart'));

  /// 1.5% of the frame — 1.6× the largest measured cross-rasterizer drift
  /// (0.94%), still tiny against a real layout regression.
  static const double maxDiffPercent = 0.015;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final ComparisonResult result = await GoldenFileComparator.compareLists(
      imageBytes,
      await getGoldenBytes(golden),
    );
    if (result.passed || result.diffPercent <= maxDiffPercent) {
      return true;
    }
    final String error = await generateFailureOutput(result, golden, basedir);
    throw FlutterError(error);
  }
}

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
  // seam debugFaGlassAlwaysFake gives the widget tests); with the glass
  // seam pinned, the residual macOS drift is pure rasterizer AA — the
  // macOS runner (Impeller) anti-aliases rounded corners, icon paths and
  // canvas-drawn glyphs a few hundred pixels differently from the Linux
  // capture host (Skia), measured at 0.16-0.94% of the frame. The four
  // baselines pin LAYOUT, not cross-rasterizer AA — the visual language
  // is covered by the widget/glass suites — so comparison runs with a
  // small tolerance instead of demanding byte-identical frames. Real
  // regressions (a missing header, a shifted card, a wrong locale) exceed
  // the cap by orders of magnitude; every other golden suite keeps the
  // exact comparator.
  goldenFileComparator = _CrossHostTolerantComparator(
    (goldenFileComparator as LocalFileComparator).basedir,
  );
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

  testWidgets('an app icon and full-present action use the app chrome', (
    tester,
  ) async {
    await _pump(
      tester,
      PanelHost(
        dock: PanelDockSide.left,
        app: FlutterPanelApp(
          id: 'pricing',
          title: 'Pricing',
          entry: const FaProductFlutterApp(
            id: 'pricing',
            entry: 'buildPricing',
            title: 'Pricing',
            icon: FaProductMaterialIcon('sell'),
          ),
          widgetBuilder: (context) => const Center(child: Text('JSR app')),
        ),
        width: 360,
        collapsed: false,
        onPresent: () {},
        onSwap: () {},
        onToggleCollapse: () {},
        onClose: () {},
        onResize: (_) {},
      ),
    );
    await expectGolden(tester, 'panel_host_app_chrome');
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
