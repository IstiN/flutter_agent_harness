@TestOn('vm')
/// The drive slot's persistence wiring (gh-2573 review fix): the shell must
/// mount the drive controller over the PERSISTENT [LocalDriveStore] — the
/// restart-proof substrate — never the memory-only reference store.
///
/// The store is injected through the shell's `driveStore` seam (the same
/// injection pattern as `uploadPicker`); this test passes an
/// [EnvLocalDriveStore] over a [MemoryExecutionEnv] and asserts the
/// mounted controller exposes exactly that store. (The restart proof for
/// the queued bytes themselves live at the engine level —
/// test/drive/env_local_drive_store_test.dart.)
///
/// gh-2608 E3: opening Drive while the boot extension load is still in
/// flight resolves the first creation null; when the load completes the
/// shell must re-resolve the slot — without any further interaction.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/drive/drive_provider_factory.dart';
import 'package:fa/services/ext/extension_boot.dart';
import 'package:fa/services/ext/web_ext_store.dart';
import 'package:fa/ui/widgets/drive_panel.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa_ui/fa_ui.dart'
    show buildFaTheme, debugFaGlassAlwaysFake, FaVisualDirection;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../network/fakes.dart';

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

Future<NetworkSessionManager> _refreshRejectedManager({
  int status = 401,
}) async {
  final wallet = await KeyWallet.load(MemoryWalletBackend());
  await wallet.saveAccount(
    WalletAccount(
      provider: 'google',
      login: 'a@b.dev',
      displayName: 'Alice',
      accessToken: '[REDACTED:Sensitive-Value]',
      refreshToken: '[REDACTED:Sensitive-Value]',
      accessExpiresAt: DateTime.utc(2026, 2, 1, 11),
      refreshExpiresAt: DateTime.utc(2026, 3, 1),
    ),
  );
  final manager = NetworkSessionManager(
    baseUrl: Uri.parse('https://example.com'),
    wallet: wallet,
    httpClient: FakeHttpClient()..respond(status, body: '{"error":"rejected"}'),
    wsConnector: FakeWsConnector(),
    clock: () => DateTime.utc(2026, 2, 1, 12),
  );
  expect(await manager.accountClient(), isNull);
  return manager;
}

/// gh-2719 follow-up: an ADOPTED host session whose access token expired and
/// whose host bridge has nothing fresh to hand back — the real AIN state on
/// 2026-12-29 (a 24h access token, the cabinet app not opened since).
Future<NetworkSessionManager> _adoptedExpiredManager() async {
  final wallet = await KeyWallet.load(MemoryWalletBackend());
  final manager = NetworkSessionManager(
    baseUrl: Uri.parse('https://example.com'),
    wallet: wallet,
    httpClient: FakeHttpClient(),
    wsConnector: FakeWsConnector(),
    clock: () => DateTime.utc(2026, 2, 12),
  );
  await manager.adoptAccount(
    WalletAccount(
      provider: 'host',
      login: 'a@b.dev',
      displayName: 'Alice',
      accessToken: 'jwt-expired',
      refreshToken: '',
      accessExpiresAt: DateTime.utc(2026, 2, 11),
    ),
  );
  expect(await manager.ensureFreshJwt(), isNull);
  return manager;
}

/// Pumps the wide shell for a drive-enabled product whose provider comes
/// from [extensionId] (default: the built-in reference `example-drive`,
/// registered into the app bridge at build time). Selects the Drive rail
/// row and returns (shell state, boot env, product config) so a test can
/// drive the boot extension runtime against the same scope.
///
/// [syncWiring] wraps the shell in a [DriveSyncScope] (gh-2657): pass a
/// wiring whose identity never lands to stage the awaiting-identity Files
/// surface. With [driveSyncProduct] the product also carries the
/// driveSync flag + block (the wiring's own gate). [productConfig]
/// overrides the built product entirely (the host-only banner surface,
/// gh-2657 review thread).
Future<(WideLayoutShellState, MemoryExecutionEnv, FaProductConfig)>
pumpDriveShell(
  WidgetTester tester, {
  String extensionId = 'example-drive',
  DriveSyncWiring? syncWiring,
  bool driveSyncProduct = false,
  FaProductConfig? productConfig,
  NetworkSessionManager? networkSessions,
}) async {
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

  // The product resolves its drive provider through the SAME seam the
  // app boots with (`appDriveBridge`): [extensionId] names the bridge
  // registration it needs — `example-drive` ships registered; any other
  // id is absent until an extension registers (the E3 race window).
  final product =
      productConfig ??
      FaProductConfig(
        productId: 'drive-host',
        displayName: 'Drive Host',
        featureFlags: {'drive', if (driveSyncProduct) 'driveSync'},
        driveConfig: FaDriveConfig.fromJson(<String, String>{
          'provider': 'jsr',
          'extensionId': extensionId,
        }),
        driveSyncConfig: driveSyncProduct
            ? FaDriveSyncConfig.fromJson(<String, Object?>{
                'endpoint': 'https://platform.example/v1',
              })
            : null,
      );

  await tester.pumpWidget(
    MaterialApp(
      theme: buildFaTheme(
        direction: FaVisualDirection.glass,
        brightness: Brightness.dark,
      ),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => ProductConfigScope(
        productConfig: product,
        child: DriveSyncScope(wiring: syncWiring, child: child!),
      ),
      home: WideLayoutShell(
        manager: manager,
        networkSessions: networkSessions,
        driveStore: Future.value(store),
      ),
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

  return (
    tester.state<WideLayoutShellState>(find.byType(WideLayoutShell)),
    env,
    product,
  );
}

/// The staged `ain-drive` extension the E3 test loads through the boot
/// runtime (manifest + derived product trust, the IT-boot-1 shape).
Map<String, String> stagedDriveExt() => {
  'ext/ext_manifest.json': jsonEncode({
    'schemaVersion': 1,
    'extensions': [
      {'name': 'ain-drive', 'version': '1.0.0'},
    ],
  }),
  'ext/ain-drive/manifest.json': jsonEncode({
    'name': 'ain-drive',
    'version': '1.0.0',
    'capabilities': {'drive': true, 'network': true},
  }),
  'ext/ain-drive/main.js': '// drive extension (mirrored)\n',
  'ext/ain-drive/trust.json': jsonEncode({
    'source': 'product',
    'sourceRef': 'host-product',
    'contentSha256': 'deadbeef',
    'capabilities': <String, dynamic>{
      'network': true,
      'allowedCommands': <String>[],
      'keys': false,
      'fs': false,
      'tools': false,
      'menus': false,
      'drive': true,
      'hooks': <String>[],
    },
    'grantedAt': '2026-12-03T00:00:00.000Z',
  }),
};

void main() {
  testWidgets('the drive controller mounts the injected persistent store', (
    tester,
  ) async {
    final (shell, _, _) = await pumpDriveShell(tester);
    expect(shell.driveController!.store, isA<EnvLocalDriveStore>());
  });

  testWidgets(
    'E3: the drive slot re-resolves when the boot extension load completes '
    '(no further interaction)',
    (tester) async {
      // The product needs a drive provider that is NOT registered yet —
      // `ain-drive` is absent until the staged extension loads.
      addTearDown(kProductExtensions.unload);
      final (shell, env, product) = await pumpDriveShell(
        tester,
        extensionId: 'ain-drive',
      );
      // The user opened Drive while the async staged-index fetch + engine
      // start were still in flight: the first creation resolved null and
      // the slot renders hidden (BR1/BR2) — the E3 race window.
      expect(shell.driveController, isNull);
      expect(find.byType(DrivePanel), findsNothing);

      // The boot load completes now: the staged extension registers its
      // drive through the app bridge and the runtime reports the load.
      final runtime = FakeJsrRuntime('fake');
      runtime.onGlobal(
        '__extCommit',
        (_) async => <String, Object?>{
          'drives': [
            {
              'id': 'ain-drive',
              'capabilities': {'changes': true},
              'methods': {'list': 11, 'quota': 12, 'changes': 14},
            },
          ],
        },
      );
      runtime.onGlobal('__extInvoke', (args) async => {'items': <Object?>[]});
      final report = await kProductExtensions.load(
        env: env,
        productConfig: product,
        web: true,
        store: WebExtStore(readAsset: (path) async => stagedDriveExt()[path]),
        runtimeFactory: (_) => runtime,
      );
      expect(report?.loaded, ['ain-drive']);

      // NO user interaction — the load completion itself must rebuild the
      // shell and mount the panel (ticket E3: never a race where the slot
      // hides permanently).
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(shell.driveController, isNotNull);
      expect(find.byType(DrivePanel), findsOneWidget);
    },
  );

  testWidgets(
    'gh-2657: the drive area shows the «Sign in to sync» prompt while the '
    'wiring awaits an identity',
    (tester) async {
      final env = MemoryExecutionEnv();
      // A driveSync-enabled product whose identity never lands (no
      // network session manager wired into the wiring).
      final awaitingProduct = FaProductConfig(
        productId: 'sync-host',
        displayName: 'Sync Host',
        featureFlags: const {'drive', 'driveSync'},
        driveConfig: FaDriveConfig.fromJson(<String, String>{
          'provider': 'jsr',
          'extensionId': 'example-drive',
        }),
        driveSyncConfig: FaDriveSyncConfig.fromJson(<String, Object?>{
          'endpoint': 'https://platform.example/v1',
        }),
      );
      final wiring = DriveSyncWiring(
        productConfig: awaitingProduct,
        innerEnv: env,
        syncEnv: HydratingEnv(inner: env, sandboxRoot: '/'),
        driveBridge: JsrDriveBridge(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
      );
      addTearDown(wiring.dispose);
      // `ain-drive` never registers in this test (the E3 window): the
      // drive controller stays absent, so the awaiting-identity prompt is
      // the surface instead of the silent blank area.
      final (shell, _, _) = await pumpDriveShell(
        tester,
        extensionId: 'ain-drive',
        syncWiring: wiring,
      );
      expect(
        find.byKey(const ValueKey('driveSignInPrompt')),
        findsOneWidget,
        reason: 'no identity → the truthful sign-in affordance',
      );
      expect(find.byType(DrivePanel), findsNothing);
      // A non-host-only product falls back to the settings action.
      await tester.tap(find.byKey(const ValueKey('driveSignInPromptAction')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(shell.section, WideShellSection.settings);
    },
  );

  testWidgets(
    'gh-2657 review: the DrivePanel auth banner sign-in launches the host '
    'signInUrl on host-only channels (never the settings dead end)',
    (tester) async {
      // The provider answers every read with the typed unauthenticated
      // envelope → the panel mounts over the unauthenticated state and the
      // banner (the AC2 re-login affordance) is the surface under test.
      appDriveBridge.registerProvider(
        extensionId: 'drive-auth-it',
        descriptor: {
          'id': 'drive-auth-it',
          'capabilities': <String, Object?>{'changes': false},
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => method == 'list'
            ? {
                'error': {'code': 'unauthenticated'},
              }
            : {
                'error': {'code': 'invalidMethod'},
              },
      );
      final launcher = _RecordingUrlLauncher();
      final previousLauncher = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      // Host-only channels + signInUrl: every entry to the network
      // sign-in dialog is gated behind networksVisible (false here), so
      // the product's reachable sign-in path is the external launch.
      final product = FaProductConfig.fromJson(<String, Object?>{
        'productId': 'drive-host-only',
        'displayName': 'Drive Host Only',
        'channels': 'host-only',
        'featureFlags': ['drive'],
        'apiEndpoint': 'https://api.example/v1',
        'authEndpoint': 'https://auth.example/authorize',
        'signInUrl': 'https://host.example/signin',
        'hostConnection': {
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
          'defaultModel': 'host/flash',
        },
        'drive': {'provider': 'jsr', 'extensionId': 'drive-auth-it'},
      });
      final (shell, _, _) = await pumpDriveShell(
        tester,
        extensionId: 'drive-auth-it',
        productConfig: product,
      );
      expect(shell.driveController, isNotNull);
      expect(find.byKey(const ValueKey('driveAuthBanner')), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('driveAuthBanner')),
          matching: find.byType(TextButton),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        launcher.launches.map((record) => record.$1),
        contains('https://host.example/signin'),
        reason:
            'host-only: the banner sign-in must launch the host signInUrl '
            'externally — the settings sign-in dialog is unreachable here',
      );
      expect(
        shell.section,
        WideShellSection.drive,
        reason: 'no dead-end navigation to the settings surface',
      );
    },
  );

  testWidgets(
    'gh-2657 review: the DrivePanel auth banner sign-in keeps the settings '
    'fallback on non-host-only channels',
    (tester) async {
      appDriveBridge.registerProvider(
        extensionId: 'drive-auth-it',
        descriptor: {
          'id': 'drive-auth-it',
          'capabilities': <String, Object?>{'changes': false},
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => method == 'list'
            ? {
                'error': {'code': 'unauthenticated'},
              }
            : {
                'error': {'code': 'invalidMethod'},
              },
      );
      final launcher = _RecordingUrlLauncher();
      final previousLauncher = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      final (shell, _, _) = await pumpDriveShell(
        tester,
        extensionId: 'drive-auth-it',
      );
      expect(find.byKey(const ValueKey('driveAuthBanner')), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('driveAuthBanner')),
          matching: find.byType(TextButton),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        shell.section,
        WideShellSection.settings,
        reason: 'non-host-only: the in-app sign-in dialog stays reachable',
      );
      expect(launcher.launches, isEmpty);
    },
  );

  testWidgets('terminal refresh rejection blocks the shell for host OAuth', (
    tester,
  ) async {
    final launcher = _RecordingUrlLauncher();
    final previousLauncher = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = launcher;
    addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
    final manager = await _refreshRejectedManager();
    expect(manager.sessionTerminallyRejected, isTrue);
    final product = FaProductConfig.fromJson(<String, Object?>{
      'productId': 'host-gate',
      'displayName': 'AIIN',
      'channels': 'host-only',
      'apiEndpoint': 'https://api.aiin.by/v1',
      'authEndpoint': 'https://auth.aiin.by/authorize',
      'featureFlags': ['drive'],
      'signInUrl': 'https://www.aiin.by/app/?return=%2Fagent%2F',
      'hostConnection': {
        'baseUrl': 'https://api.aiin.by/v1',
        'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
        'defaultModel': 'aiin/aiin_flash',
      },
      'drive': {'provider': 'jsr', 'extensionId': 'example-drive'},
    });

    await pumpDriveShell(
      tester,
      productConfig: product,
      networkSessions: manager,
    );

    expect(
      find.byKey(const ValueKey('hostSessionExpiredGate')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hostSessionExpiredSignIn')));
    await tester.pump();
    expect(launcher.launches, hasLength(1));
    expect(
      launcher.launches.single.$1,
      'https://www.aiin.by/app/?return=%2Fagent%2F',
    );
    expect(launcher.launches.single.$2.webOnlyWindowName, '_self');
  });

  testWidgets('a transient refresh failure never blocks the shell', (
    tester,
  ) async {
    final manager = await _refreshRejectedManager(status: 500);
    expect(manager.sessionExpired, isTrue);
    expect(manager.sessionTerminallyRejected, isFalse);
    final product = FaProductConfig.fromJson(<String, Object?>{
      'productId': 'host-gate',
      'displayName': 'AIIN',
      'channels': 'host-only',
      'apiEndpoint': 'https://api.aiin.by/v1',
      'authEndpoint': 'https://auth.aiin.by/authorize',
      'featureFlags': ['drive'],
      'signInUrl': 'https://www.aiin.by/app/?return=%2Fagent%2F',
      'hostConnection': {
        'baseUrl': 'https://api.aiin.by/v1',
        'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
        'defaultModel': 'aiin/aiin_flash',
      },
      'drive': {'provider': 'jsr', 'extensionId': 'example-drive'},
    });

    await pumpDriveShell(
      tester,
      productConfig: product,
      networkSessions: manager,
    );
    expect(find.byKey(const ValueKey('hostSessionExpiredGate')), findsNothing);
  });

  testWidgets(
    'an adopted host session the bridge cannot refresh blocks the shell '
    'for host OAuth (gh-2719 follow-up)',
    (tester) async {
      final launcher = _RecordingUrlLauncher();
      final previousLauncher = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = launcher;
      addTearDown(() => UrlLauncherPlatform.instance = previousLauncher);
      final manager = await _adoptedExpiredManager();
      expect(manager.sessionExpired, isTrue);
      expect(manager.sessionTerminallyRejected, isFalse);
      expect(manager.adoptedSessionExpired, isTrue);
      final product = FaProductConfig.fromJson(<String, Object?>{
        'productId': 'host-gate',
        'displayName': 'AIIN',
        'channels': 'host-only',
        'apiEndpoint': 'https://api.aiin.by/v1',
        'authEndpoint': 'https://auth.aiin.by/authorize',
        'featureFlags': ['drive'],
        'signInUrl': 'https://www.aiin.by/app/?return=%2Fagent%2F',
        'hostConnection': {
          'baseUrl': 'https://api.aiin.by/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
          'defaultModel': 'aiin/aiin_flash',
        },
        'drive': {'provider': 'jsr', 'extensionId': 'example-drive'},
      });

      await pumpDriveShell(
        tester,
        productConfig: product,
        networkSessions: manager,
      );

      expect(
        find.byKey(const ValueKey('hostSessionExpiredGate')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('hostSessionExpiredSignIn')));
      await tester.pump();
      expect(launcher.launches, hasLength(1));
      expect(
        launcher.launches.single.$1,
        'https://www.aiin.by/app/?return=%2Fagent%2F',
      );
    },
  );

  testWidgets('a settled pull never replaces an explicit young empty chat', (
    tester,
  ) async {
    final (shell, env, _) = await pumpDriveShell(tester);
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final session = await repo.create(
      const JsonlSessionCreateOptions(id: 'remote-session', cwd: '/work'),
    );
    await session.appendMessage(UserMessage.text('from the other device'));
    shell.persistedSessions = [await session.getMetadata()];

    await shell.debugReloadActiveAfterRemoteChange();
    await tester.pump();

    expect(shell.widget.manager.active?.id, 'product-session');
    expect(shell.widget.manager.active?.service.messages, isEmpty);
    expect(
      shell.widget.manager.sessions.map((session) => session.id),
      isNot(contains('remote-session')),
    );
    expect(shell.pendingOpenId, isNull);
    shell.widget.manager.active?.service.dispose();
  });

  testWidgets('a settled pull reloads the matching active metadata', (
    tester,
  ) async {
    final (shell, env, _) = await pumpDriveShell(tester);
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final session = await repo.create(
      const JsonlSessionCreateOptions(id: 'product-session', cwd: '/work'),
    );
    await session.appendMessage(UserMessage.text('remote update'));
    final metadata = await session.getMetadata();
    shell.persistedSessions = [metadata];
    final transcriptPath = shell.debugSessionDrivePath(metadata);
    expect(transcriptPath, isNotNull);
    expect(
      shell.shouldReloadAfterRemotePaths(metadata, {transcriptPath!}),
      isTrue,
    );
    expect(
      shell.shouldReloadAfterRemotePaths(metadata, {
        '$transcriptPath.lease.json',
        '/drive/sessions/another-chat.jsonl',
      }),
      isFalse,
    );

    await shell.debugReloadActiveAfterRemoteChange();
    await tester.pump();

    expect(shell.widget.manager.active?.id, 'product-session');
    expect(shell.pendingOpenId, isNull);
    shell.widget.manager.active?.service.dispose();
  });

  testWidgets('a Drive refresh does not cancel an in-flight user open', (
    tester,
  ) async {
    final (shell, env, _) = await pumpDriveShell(tester);
    final currentService = shell.widget.manager.active!.service;
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final current = await repo.create(
      const JsonlSessionCreateOptions(id: 'product-session', cwd: '/work'),
    );
    await current.appendMessage(UserMessage.text('current transcript'));
    final target = await repo.create(
      const JsonlSessionCreateOptions(id: 'remote-session', cwd: '/work'),
    );
    await target.appendMessage(UserMessage.text('target transcript'));
    final currentMetadata = await current.getMetadata();
    final targetMetadata = await target.getMetadata();
    shell.persistedSessions = [currentMetadata, targetMetadata];

    final openGate = Completer<void>();
    FlutterSessionManager.debugOpenSessionGate = (id) =>
        id == targetMetadata.id ? openGate.future : Future<void>.value();
    addTearDown(() => FlutterSessionManager.debugOpenSessionGate = null);
    final userOpen = shell.openPersistedSession(targetMetadata);
    await tester.pump();
    expect(shell.pendingOpenId, targetMetadata.id);
    expect(shell.widget.manager.activeId, currentMetadata.id);

    await shell.debugReloadActiveAfterRemoteChange();
    expect(shell.pendingOpenId, targetMetadata.id);
    expect(shell.widget.manager.activeId, currentMetadata.id);

    openGate.complete();
    await userOpen;
    await tester.pump();
    expect(shell.widget.manager.activeId, targetMetadata.id);
    expect(shell.pendingOpenId, isNull);
    shell.widget.manager.active?.service.dispose();
    currentService.dispose();
  });

  testWidgets('missing metadata and no active session are quiet skips', (
    tester,
  ) async {
    final (shell, _, _) = await pumpDriveShell(tester);
    shell.persistedSessions = const [];

    await shell.debugReloadActiveAfterRemoteChange();
    await shell.debugReloadActiveAfterRemoteChange();
    await shell.widget.manager.closeSession('product-session');
    await shell.debugReloadActiveAfterRemoteChange();

    expect(shell.widget.manager.active, isNull);
  });
}

/// Mock seam for `url_launcher` (the dev dependency
/// url_launcher_platform_interface exists exactly for this).
final class _RecordingUrlLauncher extends UrlLauncherPlatform {
  final launches = <(String, LaunchOptions)>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launches.add((url, options));
    return true;
  }
}
