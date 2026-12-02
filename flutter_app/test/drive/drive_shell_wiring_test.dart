@TestOn('vm')
/// The drive slot's persistence wiring (gh-2573 review fix): the shell must
/// mount the drive controller over the PERSISTENT [LocalDriveStore] — the
/// restart-proof substrate — never the memory-only reference store.
///
/// The store is injected through the shell's `driveStore` seam (the same
/// injection pattern as `uploadPicker`); this test passes an
/// [EnvLocalDriveStore] over a [MemoryExecutionEnv] and asserts the
/// mounted controller exposes exactly that store. (The restart proof for
/// the queued bytes themselves lives at the engine level —
/// test/drive/env_local_drive_store_test.dart.)
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa_ui/fa_ui.dart'
    show buildFaTheme, debugFaGlassAlwaysFake, FaVisualDirection;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AgentService _service(ExecutionEnv env) => AgentService(
  agent: Agent(
    model: Model(
      id: 'test-model',
      api: 'test-api',
      provider: 'test',
      baseUrl: 'https://example.com',
      contextWindow: 100000,
      maxTokens: 4096,
    ),
    systemPrompt: 'You are Fa.',
    streamFunction: (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      final message = AssistantMessage(
        content: [TextContent(text: 'ok')],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      );
      stream.push(DoneEvent(reason: StopReason.stop, message: message));
      stream.end();
      return stream;
    },
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
);

Future<DrivePanelController> pumpDriveShell(WidgetTester tester) async {
  debugFaGlassAlwaysFake = true;
  addTearDown(() => debugFaGlassAlwaysFake = false);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);

  final env = MemoryExecutionEnv();
  final store = EnvLocalDriveStore(env: env);
  final service = _service(env);
  final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
    ..addSession('product-session', service);
  addTearDown(() async {
    service.abort();
    manager.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
  });

  // `example-drive` is the app bridge's built-in reference provider
  // (drive_provider_factory.dart), so the product profile below resolves
  // a live provider through the SAME seam the app boots with.
  final product = FaProductConfig(
    productId: 'drive-host',
    displayName: 'Drive Host',
    featureFlags: const {'drive'},
    driveConfig: FaDriveConfig.fromJson(const {
      'provider': 'jsr',
      'extensionId': 'example-drive',
    }),
  );

  await tester.pumpWidget(
    MaterialApp(
      theme: buildFaTheme(
        direction: FaVisualDirection.glass,
        brightness: Brightness.dark,
      ),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) =>
          ProductConfigScope(productConfig: product, child: child!),
      home: WideLayoutShell(manager: manager, driveStore: Future.value(store)),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();

  // Select the Drive rail destination (the wide-rail row the drive slot
  // appends when the product enables the feature).
  final railRow = find.byKey(const ValueKey('messengerPrimaryNav-drive'));
  expect(
    railRow,
    findsOneWidget,
    reason: 'drive-enabled product renders the rail row',
  );
  await tester.tap(railRow);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();

  // The panel keeps its controller private; read it through the shell's
  // shared slot (the exact instance the panel was built with).
  final shell = tester.state<WideLayoutShellState>(
    find.byType(WideLayoutShell),
  );
  return shell.driveController!;
}

void main() {
  testWidgets('the drive controller mounts the injected persistent store', (
    tester,
  ) async {
    final controller = await pumpDriveShell(tester);
    expect(controller.store, isA<EnvLocalDriveStore>());
  });
}
