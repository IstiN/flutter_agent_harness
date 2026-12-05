import 'package:fa/apps/apps_store.dart';
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/apps/js_app_view.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('FlutterPanelApp lifecycle (gh-2620 IT-FLUTTERAPP-1)', () {
    testWidgets('the fixture clock mounts and honours theme tokens', (
      tester,
    ) async {
      final clock = ClockPanelApp();
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(colorSchemeSeed: const Color(0xFF4ADE80)),
          home: PanelAppSurface(app: clock),
        ),
      );
      expect(clock.mounted, isTrue);
      expect(find.textContaining(':'), findsOneWidget);
      // Theme token flows through: the clock paints with the seed color.
      final text = tester.widget<Text>(find.textContaining(':'));
      expect(text.style?.color, isNotNull);
    });

    testWidgets('resize forwards the panel size to the app', (tester) async {
      final sizes = <Size>[];
      final clock = _RecordingPanelApp(onResize: sizes.add);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 300,
              height: 500,
              child: PanelAppSurface(app: clock),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(sizes, contains(const Size(300, 500)));
    });

    testWidgets('unmount stops the clock timer (dispose on close)', (
      tester,
    ) async {
      final clock = ClockPanelApp();
      await tester.pumpWidget(MaterialApp(home: PanelAppSurface(app: clock)));
      expect(clock.mounted, isTrue);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      expect(clock.mounted, isFalse);
      expect(clock.unmounted, isTrue);
    });

    test('the build-time registry resolves only registered ids (I3)', () {
      FlutterPanelApps.register('clock', (context) => const SizedBox());
      expect(FlutterPanelApps.builderFor('clock'), isNotNull);
      expect(FlutterPanelApps.builderFor('never-installed'), isNull);
      FlutterPanelApps.unregisterForTest('clock');
      expect(FlutterPanelApps.builderFor('clock'), isNull);
    });

    test('a FlutterPanelApp carries id/title/docks from the profile', () {
      final app = FlutterPanelApp(
        id: 'billing',
        title: 'Billing',
        entry: const FaProductFlutterApp(
          id: 'billing',
          entry: 'billingPanelEntry',
          title: 'Billing',
          docks: [FaProductPanelDock.right],
        ),
        widgetBuilder: (context) => const SizedBox(),
      );
      expect(app.appId, 'billing');
      expect(app.title, 'Billing');
      expect(app.docks, [FaProductPanelDock.right]);
    });

    testWidgets('JsrPanelApp mounts the existing JsAppView wiring', (
      tester,
    ) async {
      final app = JsrPanelApp(
        app: JsAppInfo.fromManifest(
          const {'id': 'demo', 'name': 'Demo'},
          bundled: false,
          fallbackId: 'demo',
        ),
        env: MemoryExecutionEnv(),
        permissionsStore: AppPermissionsStore(MemoryExecutionEnv(), const {}),
        onClose: () {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PanelAppSurface(app: app)),
        ),
      );
      await tester.pump();
      expect(find.byType(JsAppView), findsOneWidget);
      expect(app.appId, 'demo');
    });
  });
}

final class _RecordingPanelApp implements PanelApp {
  _RecordingPanelApp({required this.onResize});

  final void Function(Size size) onResize;

  @override
  String get appId => 'recorder';

  @override
  String get title => 'Recorder';

  @override
  Widget build(BuildContext context) =>
      const ColoredBox(color: Colors.amber, child: SizedBox.expand());

  @override
  void resize(Size size) => onResize(size);

  @override
  void unmount() {}
}
