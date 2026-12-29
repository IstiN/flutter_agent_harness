import 'package:firebase_analytics/firebase_analytics.dart';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'dart:async' show unawaited;
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/image_pipeline_factory.dart';
import 'package:fa/services/relay_agent_service.dart';
import 'package:fa/services/relay/ext_runtime.dart';
import 'package:fa/services/relay/relay_probe.dart';
import 'package:fa/boot/app_boot.dart';
import 'package:fa/analytics/product_analytics_bridge.dart';
import 'package:fa/boot/boot_config_codec.dart';
import 'package:fa/boot/boot_watchdog.dart';
import 'package:fa/network/network_mode.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/widget_publication_resume_refresh.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/downloaded_models_quick_start.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/services/launcher_layout_store.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/app_tile_host.dart';
import 'package:fa/ui/widgets/fa_mark.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/sandbox/env_factory.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/l10n/locale_override.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/boot/host_connection_resolver.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/services/onboarding_store.dart';
import 'package:fa/services/ondevice_config_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/product_config_loader.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/services/session_workspace_policy.dart';
import 'package:fa/services/sessions_root.dart';
import 'package:fa/services/skills_access_store.dart';
import 'package:fa/services/task_models_store.dart';
import 'package:fa/services/chat_text_store.dart';
import 'package:fa/services/image_preview_store.dart';
import 'package:fa/services/theme_controller.dart';
import 'package:fa/services/theme_pack_store.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:fa/ui/screens/onboarding_screen.dart';
import 'package:fa/ui/screens/settings.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_types.dart';
import 'package:fa_ui/fa_ui.dart'
    show
        buildFaTheme,
        FaDuoLayoutScope,
        MediaSlotPickerCatalogScope,
        MediaModelsScope,
        SandboxAudioControllerFactory,
        SandboxVideoControllerFactory,
        TaskModelsScope;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/services/openrouter_oauth_links_stub.dart'
    if (dart.library.io) 'package:fa/services/openrouter_oauth_links_io.dart'
    if (dart.library.html) 'package:fa/services/openrouter_oauth_links_web.dart';

/// The extension-panel relay factory (issue #34 item 1): when this build
/// runs inside the browser extension panel (a `chrome.runtime.id` page),
/// the chat is served by the service-worker agent over the worker relay —
/// the UI holds no keys and gains the SW's browser tools. Null for plain
/// web/desktop, which keeps the local [AgentService.create] path.
///
/// The host is decided by [decideRelay]: the build flag
/// (`--dart-define=FA_HOST=extension`, set by `build_browser_ext.sh
/// --with-app`) wins over the runtime probe, and the decision + reason are
/// ALWAYS logged — a silent fallthrough here once cost a debugging session
/// ("extension panel, but the local web agent answered").
Future<RelayAgentService?> createRelayServiceIfHosted() async {
  final decision = decideRelay(buildHost: kFaBuildHost, probe: isExtensionHost);
  debugPrint('[fah] relay probe: ${decision.reason}');
  if (!decision.hosted) return null;
  final relay = await RelayAgentService.create();
  debugPrint(
    relay == null
        ? '[fah] relay: hosted, but no port channel (SW unreachable?)'
        : '[fah] relay: worker transport created',
  );
  return relay;
}

Future<void> main() async {
  // gh-2645: heavy media decode (read + inspect_image, package:image)
  // rides background isolates on IO platforms, bounded at 2 concurrent
  // decodes; web keeps the inline default (the factory returns null).
  final imagePipeline = createImagePipelineExecutor();
  if (imagePipeline != null) imagePipelineExecutor = imagePipeline;
  return FaAppBoot(
    productConfig: loadInjectedProductConfig(),
    routes: bootAppRoutes,
  ).run();
}

/// The routes stage: mounts [MyApp] and attaches the OpenRouter OAuth
/// listeners. Lives beside [MyApp] — the boot module (issue #483) stays
/// UI-free.
Future<void> bootAppRoutes(
  BootStores stores,
  FirebaseAnalytics? analytics,
) async {
  debugPrint('[fah] starting runApp');
  runApp(
    MyApp(
      env: stores.env,
      registry: stores.registry,
      lastConnectionStore: stores.lastConnection,
      themeController: stores.themeController,
      themePackStore: stores.themePacks,
      onboardingStore: stores.onboarding,
      skillsAccessStore: stores.skillsAccess,
      sessionKeysStore: stores.sessionKeys,
      mediaModelsStore: stores.mediaModels,
      taskModelsStore: stores.taskModels,
      onDeviceConfigStore: stores.onDeviceConfig,
      imagePreviewStore: stores.imagePreviews,
      trajectorySettingsStore: stores.trajectorySettings,
      networkMode: stores.networkMode,
      networkSessions: stores.networkSessions,
      productConfig: stores.productConfig,
      hostSession: stores.hostSession,
      driveSync: stores.driveSync,
      analytics: analytics,
    ),
  );
  // Attach the single mobile deep-link router (issue #2395) and the
  // postMessage (web) listeners for the OpenRouter OAuth callback. This is
  // fire-and-forget: the router forwards links to each flow's registered
  // receiver; the coordinator singleton forwards codes to any in-flight
  // settings-sheet flow.
  unawaited(attachOAuthDeepLinks());
  _exchangeOpenRouterWebRedirect(stores.sessionKeys);
}

/// On mobile web (iOS Safari / PWA) the popup cannot reliably hand the code
/// back, so OpenRouter redirects to the app URL with `?code=...&state=...`.
/// Exchange it after the first frame and persist the key.
void _exchangeOpenRouterWebRedirect(SessionKeysStore sessionKeys) {
  if (!kIsWeb) return;
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    final key = await completeOpenRouterOAuthFromRedirect();
    await _saveOpenRouterRedirectKey(sessionKeys, key);
  });
}

/// Persists a redirect-carried key; blank/absent redirects are ignored
/// (gh-1848 split).
Future<void> _saveOpenRouterRedirectKey(
  SessionKeysStore sessionKeys,
  String? key,
) async {
  if (key == null || key.isEmpty) return;
  await sessionKeys.set('OPENROUTER_API_KEY', key);
  debugPrint('[Fa] OpenRouter key saved from redirect');
}

/// Native deep links are delivered as route names even though authentication
/// consumes them through AppLinks. Absorb those platform routes transparently
/// instead of replacing the visible home or throwing an unknown-route error.
///
/// A stock `PageRouteBuilder(opaque: false, SizedBox.shrink)` is NOT enough:
/// [ModalRoute] still installs a [ModalBarrier], and that barrier blocks
/// every tap on the route below even while visually transparent. iOS delivers
/// the engine-side route copy of `fah://oauth/network` exactly this way, so
/// the OAuth callback used to leave a fully rendered but untouchable shell
/// (issue #2392). This route owns no chrome, so it owns no barrier either.
Route<void> _unknownAppRoute(RouteSettings settings) =>
    _TransparentPassThroughRoute(settings);

final class _TransparentPassThroughRoute extends PageRouteBuilder<void> {
  _TransparentPassThroughRoute(RouteSettings settings)
    : super(
        settings: settings,
        opaque: false,
        transitionDuration: Duration.zero,
        reverseTransitionDuration: Duration.zero,
        pageBuilder: (_, _, _) => const SizedBox.shrink(),
      );

  @override
  Widget buildModalBarrier() => const SizedBox.shrink();
}

class MyApp extends StatelessWidget {
  const MyApp({
    super.key,
    this.env,
    this.registry,
    this.lastConnectionStore,
    this.themeController,
    this.themePackStore,
    this.onboardingStore,
    this.skillsAccessStore,
    this.sessionKeysStore,
    this.mediaModelsStore,
    this.taskModelsStore,
    this.onDeviceConfigStore,
    this.chatTextStore,
    this.imagePreviewStore,
    this.trajectorySettingsStore,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.analytics,
    this.networkMode,
    this.networkSessions,
    this.productConfig = FaProductConfig.stock,
    this.hostSession,
    this.driveSync,
  });

  /// The shared execution env; `null` lets [AgentService.create] build the
  /// platform one (tests never reach that path).
  final ExecutionEnv? env;

  /// The persisted custom-provider registry; `null` falls back to an
  /// in-memory one (tests).
  final ProviderRegistry? registry;

  /// The persisted last-connection store; `null` skips prefill and
  /// persistence (tests).
  final LastConnectionStore? lastConnectionStore;

  /// The persisted appearance choice; `null` falls back to a shared
  /// in-memory controller defaulting to [FahThemeMode.system] (tests).
  final ThemeController? themeController;

  /// The installed theme packs; `null` skips the scope (the settings themes
  /// section hides and the stock look stays, tests).
  final ThemePackStore? themePackStore;

  /// The persisted first-launch onboarding flag; `null` skips onboarding
  /// entirely (tests, and any host that never shows it).
  final OnboardingStore? onboardingStore;

  /// The persisted third-party skills consent store; `null` skips the
  /// one-time boot dialog (tests).
  final SkillsAccessStore? skillsAccessStore;

  /// The persisted saved-keys store; `null` skips the scope (the settings
  /// Keys section and form prefill hide, tests).
  final SessionKeysStore? sessionKeysStore;

  /// The persisted media-model overrides store; `null` skips the scope (the
  /// settings Media models section hides, tests).
  final MediaModelsStore? mediaModelsStore;

  /// The persisted task-model overrides store; `null` skips the scope (the
  /// settings Task models section hides, tests).
  final TaskModelsStore? taskModelsStore;

  /// The on-device engines the user configured (drives Providers rows); null
  /// skips the scope (tests).
  final OnDeviceConfigStore? onDeviceConfigStore;

  /// The persisted chat text-size choice; `null` skips the scope (the
  /// settings Chat text section hides, transcripts render at the default).
  final ChatTextStore? chatTextStore;

  /// The persisted "High-quality image previews" choice (issue #207);
  /// `null` skips the scope (the settings section hides, previews stay
  /// downscaled — the default).
  final ImagePreviewStore? imagePreviewStore;

  /// Product default plus persisted user override for trajectory capture;
  /// null keeps the stock ON default in isolated hosts/tests.
  final TrajectorySettingsStore? trajectorySettingsStore;

  /// Engine overrides for the on-device providers (tests); default to the
  /// platform singletons.
  final WebLlmEngineApi? webLlmEngine;
  final TransformersJsEngineApi? transformersJsEngine;

  /// Firebase Analytics instance; null when Firebase is not initialized
  /// (e.g., tests or placeholder firebase_options.dart).
  final FirebaseAnalytics? analytics;

  /// The network-mode state machine (issue #955); null disables network
  /// mode entirely (tests, hosts that never boot the network stores) and
  /// the home renders exactly the classic local tree.
  final NetworkModeController? networkMode;

  /// The fa_network session manager (issue #955); must accompany
  /// [networkMode].
  final NetworkSessionManager? networkSessions;

  /// Host product identity; existing tests/hosts default to stock Fa.
  final FaProductConfig productConfig;

  /// The gh-2631 Files = Drive wiring (null = stock/off). Mounted as the
  /// ambient [DriveSyncScope] so Files surfaces read the controller.
  final DriveSyncWiring? driveSync;

  /// The resolved host session (issue #2391); null keeps every stock boot
  /// decision byte-identical.
  final HostSessionState? hostSession;

  /// Fallback for [themeController] when none is injected (tests): a single
  /// shared in-memory controller so every [MyApp] build sees the same one.
  static final ThemeController _fallbackThemeController =
      ThemeController.inMemory();
  @override
  Widget build(BuildContext context) {
    final theme = _resolvedThemeController;
    Widget child = _themeListenable(theme);
    return _wrapScopes(theme, child);
  }

  /// The controller this [MyApp] renders with: the injected one, or the
  /// shared in-memory fallback (tests).
  ThemeController get _resolvedThemeController =>
      themeController ?? _fallbackThemeController;

  /// The theme/branding reactive subtree (the [MaterialApp] inside).
  Widget _themeListenable(ThemeController theme) {
    final packs = themePackStore;
    return ListenableBuilder(
      listenable: packs == null ? theme : Listenable.merge([theme, packs]),
      builder: (context, _) {
        // The active theme pack (null → stock look). Stale ids (pack
        // removed elsewhere) resolve to the stock FaUiTheme, never a crash.
        final uiTheme = packs
            ?.byId(productConfig.themePackId ?? theme.packId)
            ?.spec
            .toFaUiTheme(lockAccents: productConfig.themePickerLocked);
        return FaUiThemeProvider(
          data: uiTheme ?? const FaUiTheme(),
          child: _materialApp(theme, uiTheme),
        );
      },
    );
  }

  Widget _materialApp(ThemeController theme, FaUiTheme? uiTheme) {
    // Resolved on every shell build and published for the context-free
    // callers (the 429 rate-limit bubble): the whole process shares one
    // locale decision — see [appLocaleOverride].
    final localeOverride = appLocaleOverride = loadAppLocaleOverride(
      productConfig,
    );
    return MaterialApp(
      title: productConfig.displayName,
      theme: buildFaTheme(
        direction: theme.visualDirection,
        brightness: Brightness.light,
        uiTheme: uiTheme,
        fontPreset: theme.fontPreset,
      ),
      darkTheme: buildFaTheme(
        direction: theme.visualDirection,
        brightness: Brightness.dark,
        uiTheme: uiTheme,
        fontPreset: theme.fontPreset,
      ),
      themeMode: theme.themeMode,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      // Some embedded browsers (CI containers, stripped webviews)
      // report an EMPTY navigator.language; resolving through intl
      // then throws "Incorrect locale information provided" and the
      // app never boots. Fall back to English for a bogus device
      // locale.
      localeResolutionCallback: (deviceLocale, supported) =>
          resolveAppLocale(deviceLocale, localeOverride: localeOverride),
      navigatorObservers: analytics != null
          ? [FirebaseAnalyticsObserver(analytics: analytics!)]
          : const <NavigatorObserver>[],
      // macOS desktop: the unified titlebar's traffic lights float
      // over Flutter content (fullSizeContentView). The content fills
      // the ENTIRE window — each screen handles its own
      // traffic-light clearance. A transparent drag strip overlays
      // the top so the window can still be moved.
      builder: _navigatorBuilder,
      onUnknownRoute: _unknownAppRoute,
      home: BootstrapScreen(
        env: env,
        registry: registry,
        lastConnectionStore: lastConnectionStore,
        onboardingStore: onboardingStore,
        skillsAccessStore: skillsAccessStore,
        sessionKeysStore: sessionKeysStore,
        taskModelsStore: taskModelsStore,
        webLlmEngine: webLlmEngine,
        transformersJsEngine: transformersJsEngine,
        networkMode: networkMode,
        networkSessions: networkSessions,
        productConfig: productConfig,
        hostSession: hostSession,
        mediaModelsStore: mediaModelsStore,
        driveSync: driveSync,
      ),
    );
  }

  Widget _navigatorBuilder(BuildContext context, Widget? navigatorChild) {
    // The ambient product identity scope (issue #2391 addendum): every
    // surface — the work bar, the chat overlay, js apps, settings — reads
    // ProductConfigScope.of(context), so branded builds never render the
    // stock Fa mark and stock Fa renders it unchanged.
    // gh-2391 review r3: the AIN-only picker restriction rides the same
    // ambient layer — one scope above the navigator restricts EVERY
    // MediaSlotProviderPickerPage (model chip, roles, slots, queues,
    // ASR), so no construction site can leak the third-party zoo.
    final child = MediaSlotPickerCatalogScope(
      restrictToProviderId: productConfig.hostOnlyProviderCatalog
          ? 'host'
          : null,
      child: DriveSyncScope(
        wiring: driveSync,
        child: ProductConfigScope(
          productConfig: productConfig,
          child: navigatorChild ?? const SizedBox.shrink(),
        ),
      ),
    );
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      return child;
    }
    return Stack(
      children: [
        Positioned.fill(child: child),
        // Transparent drag strip for window movement.
        const Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 28,
          child: _MacOSDragStrip(),
        ),
      ],
    );
  }

  /// The scope wrappers over the optional stores: every present store gets
  /// its InheritedWidget down the tree.
  Widget _wrapScopes(ThemeController theme, Widget child) {
    child = FaDuoLayoutScope(
      child: FahThemeScope(controller: theme, child: child),
    );
    return _wrapPreviewScopes(_wrapModelScopes(_wrapCoreScopes(child)));
  }

  Widget _wrapCoreScopes(Widget child) {
    final packs = themePackStore;
    final sessionKeys = sessionKeysStore;
    final onDeviceConfig = onDeviceConfigStore;
    if (packs != null) {
      child = ThemePackScope(store: packs, child: child);
    }
    if (sessionKeys != null) {
      child = SessionKeysScope(store: sessionKeys, child: child);
    }
    if (onDeviceConfig != null) {
      child = OnDeviceConfigScope(store: onDeviceConfig, child: child);
    }
    return child;
  }

  Widget _wrapModelScopes(Widget child) {
    final mediaModels = mediaModelsStore;
    final taskModels = taskModelsStore;
    if (mediaModels != null) {
      child = MediaModelsScope(store: mediaModels, child: child);
    }
    if (taskModels != null) {
      child = TaskModelsScope(store: taskModels, child: child);
    }
    return child;
  }

  Widget _wrapPreviewScopes(Widget child) {
    final chatText = chatTextStore;
    final imagePreviews = imagePreviewStore;
    final trajectorySettings = trajectorySettingsStore;
    if (trajectorySettings != null) {
      child = TrajectorySettingsScope(store: trajectorySettings, child: child);
    }
    if (chatText != null) {
      child = ChatTextScope(store: chatText, child: child);
    }
    if (imagePreviews != null) {
      child = ImagePreviewScope(store: imagePreviews, child: child);
    }
    return child;
  }
}

/// A transparent 28px strip at the top of the macOS window that allows
/// dragging the window. The traffic lights float over this area (they're
/// drawn by the OS); the strip's only job is to register drag gestures.
class _MacOSDragStrip extends StatelessWidget {
  const _MacOSDragStrip();

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) {
        // Trigger native window drag.
      },
      child: const SizedBox.expand(),
    );
  }
}

/// The app home after a successful connect. [WideLayoutShell] owns both
/// responsive forms: the messenger conversation list and bottom navigation
/// on phones, and the sidebar + content area on wider screens.
Widget faHomeScreen({
  required BuildContext context,
  required FlutterSessionManager manager,
  ProviderRegistry? registry,
  LastConnectionStore? lastConnectionStore,
  SessionNamesStore? sessionNamesStore,
  UploadPicker? uploadPicker,
  AsrApi? asr,
  AsrTranscriber? asrTranscriber,
  SandboxAudioControllerFactory? audioControllerFactory,
  SandboxVideoControllerFactory? videoControllerFactory,
  TileEngineFactory? tileEngineFactory,
  LauncherLayoutStore? layoutStore,
  AppsStore? appsStore,

  /// Optional network auth/management wiring. Network selection is a filter
  /// inside the one messenger list; legacy mode never replaces this home.
  NetworkModeController? networkMode,
  NetworkSessionManager? networkSessions,
}) {
  // One messenger home across responsive layouts and network filters.
  final localHome = WidgetPublicationResumeRefresher(
    env: manager.env,
    child: WideLayoutShell(
      manager: manager,
      registry: registry,
      lastConnectionStore: lastConnectionStore,
      sessionNamesStore: sessionNamesStore,
      uploadPicker: uploadPicker,
      asr: asr,
      asrTranscriber: asrTranscriber,
      audioControllerFactory: audioControllerFactory,
      videoControllerFactory: videoControllerFactory,
      tileEngineFactory: tileEngineFactory,
      layoutStore: layoutStore,
      appsStore: appsStore,
      networkMode: networkMode,
      networkSessions: networkSessions,
    ),
  );
  return localHome;
}

/// Boot decision screen: the setup form shows only when nothing was ever
/// configured (first run) or the last connection cannot be restored (its
/// key is gone, or it was an on-device model — those re-offer the quick
/// start instead of silently loading multi-GB weights at boot). A
/// restorable last connection goes straight to chat.
///
/// First launch (no restorable connection AND the onboarding flag unseen,
/// see [OnboardingStore]) shows the [OnboardingScreen] first; completing or
/// skipping it sets the flag and boot continues — a model preset applied
/// during onboarding persists a restorable connection, so boot re-evaluates
/// and can go straight to chat.
class BootstrapScreen extends StatefulWidget {
  const BootstrapScreen({
    super.key,
    this.env,
    this.registry,
    this.lastConnectionStore,
    this.onboardingStore,
    this.skillsAccessStore,
    this.sessionKeysStore,
    this.taskModelsStore,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.networkMode,
    this.networkSessions,
    this.productConfig = FaProductConfig.stock,
    this.hostSession,
    this.mediaModelsStore,
    this.hostBridge,
    this.driveSync,
  });

  final FaProductConfig productConfig;

  /// The resolved host session (issue #2391): a populated bridge boots the
  /// product's own connection straight to the workspace — no provider
  /// gate, no onboarding, no connect flow. Null keeps the stock decisions.
  final HostSessionState? hostSession;

  /// The media-model overrides store (gh-2391 addendum 4): the onboarding
  /// return path needs it to resolve a host session that appeared AFTER
  /// boot (sign-in at the host cabinet, back to the shell).
  final MediaModelsStore? mediaModelsStore;

  /// The host-session bridge reader (gh-2391 addendum 4); injectable for
  /// tests, defaults to the platform reader.
  final HostSessionBridge? hostBridge;

  /// gh-2699: the Files = Drive wiring. The session manager subscribes to
  /// [DriveSyncWiring.remoteContentReady] so the chats a second device
  /// pulled at boot become visible without a restart.
  final DriveSyncWiring? driveSync;

  /// The shared execution env handed to [AgentService.create].
  final ExecutionEnv? env;

  /// The persisted custom-provider registry (its keys ride the Keychain on
  /// iOS/macOS — that is what makes a hosted auto-connect possible).
  final ProviderRegistry? registry;

  /// The persisted last-connection record being restored.
  final LastConnectionStore? lastConnectionStore;

  /// The persisted first-launch onboarding flag; `null` never shows
  /// onboarding (tests).
  final OnboardingStore? onboardingStore;

  /// The persisted third-party skills consent store; when onboarding was
  /// already seen and no consent is recorded, the boot flow asks once
  /// (non-blocking, after the first frame). `null` never asks (tests).
  final SkillsAccessStore? skillsAccessStore;

  /// The persisted saved-keys store (hosted key resolution).
  final SessionKeysStore? sessionKeysStore;

  /// The persisted task-model overrides store, passed to [AgentService.create].
  final TaskModelsStore? taskModelsStore;

  /// Engine overrides for the on-device providers (tests).
  final WebLlmEngineApi? webLlmEngine;
  final TransformersJsEngineApi? transformersJsEngine;

  /// Network mode (issue #955), forwarded to [faHomeScreen].
  final NetworkModeController? networkMode;

  /// The fa_network session manager (issue #955), forwarded with
  /// [networkMode].
  final NetworkSessionManager? networkSessions;

  @override
  State<BootstrapScreen> createState() => _BootstrapScreenState();
}

class _BootstrapScreenState extends State<BootstrapScreen> {
  /// The connection being restored; null renders the setup form directly
  /// (no navigation, so the first frame already shows it).
  AgentConfig? _config;

  /// Set once the onboarding flow finishes (completed or skipped) so the
  /// boot continues to the setup form or the auto-connect.
  var _onboardingDone = false;

  /// The boot-time read of the third-party skills consent (started in
  /// [initState], so the dialog never waits on disk). Discovery is ON by
  /// default — the dialog fires only for an explicit `ask` choice (Settings),
  /// never on a fresh install.
  Future<SkillsAccess?>? _skillsAccessFuture;

  /// First-launch onboarding shows only when nothing can be restored
  /// (upgraders with a saved connection never see it) and the persisted
  /// flag is still unseen.
  /// Whether this boot will actually render the stock onboarding flow
  /// (the source: stock analytics case — fresh, nothing restorable).
  bool _stockOnboardingWillShow() {
    final store = widget.onboardingStore;
    final restorableNetwork =
        widget.networkMode?.mode == AppMode.network &&
        widget.networkMode?.networkId != null;
    return store != null && !store.seen && !restorableNetwork;
  }

  bool get _showOnboarding {
    final store = widget.onboardingStore;
    final restorableNetwork =
        widget.networkMode?.mode == AppMode.network &&
        widget.networkMode?.networkId != null;
    return !_onboardingDone &&
        _config == null &&
        !restorableNetwork &&
        store != null &&
        !store.seen;
  }

  @override
  void initState() {
    super.initState();
    // Extension panel (issue #34): the SW owns providers, config and the
    // session — local onboarding/restore paths never apply, whatever they
    // persisted on previous builds.
    if (isExtensionHost()) {
      debugPrint('[fah] extension host detected: booting the SW relay');
      _onboardingDone = true;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_bootRelay()),
      );
      return;
    }
    _config = bootConfigWithHostSession(
      restorable: restorableBootConfig(
        connection: widget.lastConnectionStore?.connection,
        registry: widget.registry,
        sessionKeysStore: widget.sessionKeysStore,
      ),
      hostSession: widget.hostSession,
    );
    // Product analytics (gh-2391 addendum 3): the boot's session source,
    // once per process. The bridge is a no-op without the host hook.
    if (widget.hostSession != null) {
      ProductAnalyticsBridge.instance.track('agent_session_started', {
        'source': 'host',
      });
    } else if (_config == null && _stockOnboardingWillShow()) {
      ProductAnalyticsBridge.instance.track('agent_session_started', {
        'source': 'stock',
      });
    }
    // The skills-consent dialog fires only for an EXPLICIT `ask` choice
    // (Settings) — discovery is on by default, so a fresh install never
    // sees it. Mobile never asks: the third-party roots don't exist there.
    final onboarding = widget.onboardingStore;
    final skillsStore = widget.skillsAccessStore;
    if (skillsConsentSurfacesVisible &&
        onboarding != null &&
        onboarding.seen &&
        skillsStore != null) {
      _skillsAccessFuture = skillsStore.load();
      if (_config == null) {
        // No navigation ahead (the empty-manager home renders in place) —
        // ask right after the first frame, never blocking the build.
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(_maybeAskSkillsAccess(context)),
        );
      }
    }
    if (_config != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_boot()));
    }
  }

  /// Shows the third-party skills consent dialog when the user explicitly
  /// chose "ask" in Settings. Allow persists `granted`; Not now persists
  /// `denied` (a boot-dialog answer must stick or the dialog would fire on
  /// every launch); a dismissed dialog stays `ask` and asks again next
  /// launch. Boot is never blocked on it.
  Future<void> _maybeAskSkillsAccess(BuildContext dialogContext) async {
    final future = _skillsAccessFuture;
    final store = widget.skillsAccessStore;
    if (future == null || store == null) return;
    _skillsAccessFuture = null;
    if (await future != SkillsAccess.ask) return; // only an explicit "ask"
    if (!dialogContext.mounted) return;
    AppAnalytics.instance.screenOpened('skills_access_dialog');
    final allow = await showDialog<bool>(
      context: dialogContext,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.skillsAccessDialogTitle),
        content: Text(context.l10n.skillsAccessDialogBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.skillsAccessNotNow),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.skillsAccessAllow),
          ),
        ],
      ),
    );
    if (allow == null) return; // dismissed — ask again next launch
    final access = allow ? SkillsAccess.granted : SkillsAccess.denied;
    AppAnalytics.instance.skillsAccessChanged(access.name);
    await store.save(access);
  }

  /// Extension-panel boot: connect to the service-worker agent and go
  /// straight to chat — no provider form (the SW's chrome.storage config
  /// is edited in Settings, which round-trips `settings_put`), no local
  /// session store. The orchestration lives in the boot module
  /// ([bootExtensionRelay]); this wrapper owns the widget shell —
  /// navigation and `mounted`-guarded error state.
  Future<void> _bootRelay() async {
    try {
      // gh-1507: same restore-phase coverage as [_boot] — the SW relay
      // restores the session too.
      kBootWatchdog.beginRestore();
      await bootExtensionRelay(
        env: widget.env,
        onHome: (manager, registry) async {
          // The relay restore (attach + converge + registry seed) is done
          // by the time onHome runs — disarm the restore phase BEFORE the
          // home navigation: pushReplacement stays pending for as long as
          // the user sits on home, and bootExtensionRelay awaits onHome, so
          // the finally below cannot disarm a healthy boot until home is
          // popped (spurious "restore not completed" breadcrumbs from 10 s
          // after every launch). The finally stays as the failure-path net
          // (restoreDone is idempotent): a relay boot that threw never
          // reached here.
          kBootWatchdog.restoreDone();
          if (!mounted) return;
          AppAnalytics.instance.bootstrapResult('chat');
          final navigator = Navigator.of(context);
          await navigator.pushReplacement(
            MaterialPageRoute(
              builder: (_) => faHomeScreen(
                context: navigator.context,
                manager: manager,
                registry: registry,
                networkMode: widget.networkMode,
                networkSessions: widget.networkSessions,
              ),
            ),
          );
        },
        onError: (message) {
          if (mounted) setState(() => _relayError = message);
        },
      );
    } finally {
      kBootWatchdog.restoreDone();
    }
  }

  /// Set when the extension-panel relay could not attach (SW dead/broken
  /// build): the screen shows the error with a retry instead of onboarding.
  String? _relayError;

  Future<void> _boot() async {
    final config = _config!;
    try {
      // gh-1507: arm the watchdog's restore phase for the whole restore
      // chain — a wedge after the first frame (the reported freeze shape)
      // breadcrumbs instead of sitting silent.
      kBootWatchdog.beginRestore();
      BootSteps.begin('restore:env');
      final env = widget.env ?? await createPlatformEnv();
      BootSteps.mark('restore:env');
      BootSteps.begin('restore:manager');
      final manager = FlutterSessionManager(
        env: env,
        sessionsRoot: defaultSessionsRootForEnv(env),
        // #2138 HOLE-1: desktop builds ALWAYS enforce ownership — a
        // store-less manager drove live-leased sessions unchecked.
        leaseStore: defaultLeaseStore(env),
        // gh-2699: the boot listing may run before the Drive wiring
        // resolves; refresh it once the wiring's first pull settles.
        externalContentChanged: widget.driveSync?.remoteContentReady,
        driveSettled: widget.driveSync?.settled,
      );
      BootSteps.mark('restore:manager');
      // Resume the day's session (or an untouched empty one) instead of
      // stacking a fresh empty session on every cold launch.
      BootSteps.begin('restore:session');
      // Drive sync must never block app boot (slow network, 402 quota, or
      // 409 upload_in_progress must not hold an infinite boot spinner). The
      // wiring runs in the background; FlutterSessionManager refreshes live
      // via externalContentChanged / driveSettled when remote content arrives.
      final driveSync = widget.driveSync;
      if (driveSync != null) unawaited(driveSync.start());
      await manager.createOrResumeSession(
        config: config,
        createFactory: () => AgentService.create(
          config: config,
          env: env,
          workspacePolicy: SessionWorkspacePolicy.fromProduct(
            widget.productConfig,
          ),
          trajectorySettingsStore: TrajectorySettingsScope.maybeOf(context),
          sessionKeys: widget.sessionKeysStore,
          providerRegistry: widget.registry,
          taskModelsStore: widget.taskModelsStore,
          mediaModelsStore: widget.mediaModelsStore,
        ),
        openFactory: () => AgentService.create(
          config: config,
          env: env,
          workspacePolicy: SessionWorkspacePolicy.fromProduct(
            widget.productConfig,
          ),
          trajectorySettingsStore: TrajectorySettingsScope.maybeOf(context),
          sessionKeys: widget.sessionKeysStore,
          providerRegistry: widget.registry,
          taskModelsStore: widget.taskModelsStore,
          mediaModelsStore: widget.mediaModelsStore,
        ),
      );
      BootSteps.mark('restore:session');
      // The restore chain is done — disarm the watchdog's restore phase
      // HERE, not in the finally below: `await navigator.pushReplacement`
      // stays pending for as long as the user sits on home, so a
      // finally-disarm would keep the phase armed for the whole session —
      // every healthy launch would breadcrumb "restore not completed"
      // from 10 s after boot (and widget tests that end parked on home
      // would die on the pending restore timer). The finally remains the
      // failure-path net (restoreDone is idempotent): a restore that
      // THREW never reached here and is disarmed on the way out.
      kBootWatchdog.restoreDone();
      if (!mounted) return;
      AppAnalytics.instance.bootstrapResult('chat');
      // Use the Navigator's context, not the State's — after a hot restart
      // the State is defunct but the Navigator's context stays valid.
      final navigator = Navigator.of(context);
      final navigatorContext = navigator.context;
      await navigator.pushReplacement(
        MaterialPageRoute(
          builder: (_) => faHomeScreen(
            context: navigatorContext,
            manager: manager,
            registry: widget.registry,
            lastConnectionStore: widget.lastConnectionStore,
            networkMode: widget.networkMode,
            networkSessions: widget.networkSessions,
          ),
        ),
      );
      // The skills-consent dialog (undecided upgraders) rides above the
      // freshly pushed home — the BootstrapScreen state is defunct by now,
      // so the Navigator's context is the valid one.
      if (navigatorContext.mounted) {
        unawaited(_maybeAskSkillsAccess(navigatorContext));
      }
    } on Object catch (error, stack) {
      // A failed restore (endpoint down, key rejected) lands on the setup
      // form — prefilled by the same last-connection record. Log it: a
      // silent catch here used to leave the boot spinner up forever with
      // no clue why.
      debugPrint('[fah] boot restore failed: $error\n$stack');
      if (mounted) {
        AppAnalytics.instance.bootstrapResult('setup_restore_failed');
        setState(() => _config = null);
      }
    } finally {
      // gh-1507: failure-path net for the restore phase (restoreDone is
      // idempotent — the success path already disarmed above, before the
      // home navigation). A restore that THREW — landing on the setup
      // form, no wedge — is disarmed here on the way out.
      kBootWatchdog.restoreDone();
    }
  }

  /// Lands the user on the home screen with an empty manager after
  /// onboarding (no provider applied during the walkthrough) — the
  /// launcher's empty state prompts them to open Settings → Providers
  /// rather than dumping them back into the legacy "Connect to Fa"
  /// form they just left.
  Widget _buildHomeWithEmptyManager() {
    AppAnalytics.instance.setupShown('onboarding_done_no_provider');
    return _EmptyManagerHome(
      env: widget.env,
      productConfig: widget.productConfig,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
      networkMode: widget.networkMode,
      networkSessions: widget.networkSessions,
      driveSync: widget.driveSync,
      mediaModelsStore: widget.mediaModelsStore,
    );
  }

  Widget _buildSetupScreen() {
    AppAnalytics.instance.setupShown(
      widget.lastConnectionStore?.connection != null
          ? 'restore_unavailable'
          : 'first_run',
    );
    return SetupScreen(
      env: widget.env,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
      sessionKeysStore: widget.sessionKeysStore,
      webLlmEngine: widget.webLlmEngine,
      transformersJsEngine: widget.transformersJsEngine,
      networkMode: widget.networkMode,
      networkSessions: widget.networkSessions,
      productConfig: widget.productConfig,
      driveSync: widget.driveSync,
      mediaModelsStore: widget.mediaModelsStore,
    );
  }

  Widget _buildOnboardingScreen() {
    return OnboardingScreen(
      onboardingStore: widget.onboardingStore,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
      networkMode: widget.networkMode,
      networkSessions: widget.networkSessions,
      productConfig: widget.productConfig,
      hostBridge: widget.hostBridge,
      onFinished: ({required bool skipped}) => _onboardingFinished(),
    );
  }

  /// The onboarding flow ended (completed or skipped — the screen already
  /// persisted the seen flag). A model preset applied during onboarding
  /// saves a restorable last connection, so boot re-evaluates: restorable →
  /// auto-connect, otherwise the setup form.
  void _onboardingFinished() {
    final config = restorableBootConfig(
      connection: widget.lastConnectionStore?.connection,
      registry: widget.registry,
      sessionKeysStore: widget.sessionKeysStore,
    );
    setState(() {
      _onboardingDone = true;
      _config = config;
    });
    if (config != null) {
      unawaited(_boot());
    } else {
      unawaited(_resolveHostSessionAfterOnboarding());
    }
  }

  /// The host-only return path (gh-2391 addendum 4): the visitor signed in
  /// at the host cabinet and came back with a fresh bridge key — no
  /// restorable connection exists, so resolve the host session NOW and
  /// boot straight into the workspace. A still-empty bridge is the stock
  /// post-onboarding state (home with an empty manager).
  Future<void> _resolveHostSessionAfterOnboarding() async {
    final connection = widget.productConfig.hostConnection;
    final registry = widget.registry;
    final taskModels = widget.taskModelsStore;
    final mediaModels = widget.mediaModelsStore;
    if (connection == null || registry == null) return;
    final state = await resolveHostSession(
      productConfig: widget.productConfig,
      registry: registry,
      taskModels: taskModels ?? TaskModelsStore.inMemory(),
      mediaModels: mediaModels ?? MediaModelsStore.inMemory(),
      bridge: widget.hostBridge,
    );
    if (state == null || !mounted) return;
    HostSessionHandle.instance.install(state, registry: registry);
    setState(() {
      _config = state.bootConfig;
    });
    unawaited(_boot());
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    if (config != null) return _bootSpinner;
    return _buildWaiting(context);
  }

  /// The shared boot spinner (restoring a connection, extension relay
  /// booting).
  Widget get _bootSpinner => const Scaffold(
    body: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FaBrandTile(size: 48),
          SizedBox(height: 24),
          CircularProgressIndicator(),
        ],
      ),
    ),
  );

  /// No restorable connection: wait for the relay (extension hosts) or
  /// render the unconfigured surfaces.
  Widget _buildWaiting(BuildContext context) {
    // Extension panel with an unreachable service worker: retry in place,
    // never fall back to the local provider/onboarding flow.
    if (isExtensionHost() && _relayError == null) return _bootSpinner;
    if (_relayError != null) return _buildRelayError(context);
    return _buildUnconfiguredScreen();
  }

  /// The relay error with an in-place retry — the SW is the only way
  /// forward on an extension panel.
  Widget _buildRelayError(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const FaBrandTile(size: 48),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(_relayError!, textAlign: TextAlign.center),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () {
                setState(() => _relayError = null);
                _bootRelay();
              },
              child: Text(context.l10n.bootstrapRetry),
            ),
          ],
        ),
      ),
    );
  }

  /// Nothing to restore: onboarding (first launch), the post-onboarding
  /// home with an empty manager, or the legacy setup form.
  Widget _buildUnconfiguredScreen() {
    if (_showOnboarding) return _buildOnboardingScreen();
    // After onboarding (seen flag set) the user has already walked
    // through the provider-first flow. Land them on the home screen
    // with an empty manager — the launcher's empty-state prompts
    // them to open Settings → Providers — rather than dumping them
    // back into the legacy "Connect to Fa" form. The pre-onboarding
    // (onboardingStore == null) path keeps the legacy SetupScreen
    // for upgraders / first-launch-without-onboarding.
    if (widget.onboardingStore != null) {
      return _buildHomeWithEmptyManager();
    }
    return _buildSetupScreen();
  }
}

/// Home with an empty session manager (post-onboarding, no provider yet).
///
/// The env + manager + placeholder session are created ONCE in [initState]:
/// the previous FutureBuilder-in-build version minted a new manager and a
/// new session future on every rebuild (duplicate sessions stacked up) and
/// showed an infinite spinner when session creation failed (a FutureBuilder
/// error has no data). Errors now surface with a retry.
class _EmptyManagerHome extends StatefulWidget {
  const _EmptyManagerHome({
    this.env,
    this.productConfig = FaProductConfig.stock,
    this.registry,
    this.lastConnectionStore,
    this.networkMode,
    this.networkSessions,
    this.driveSync,
    this.mediaModelsStore,
  });

  final ExecutionEnv? env;
  final FaProductConfig productConfig;
  final ProviderRegistry? registry;
  final LastConnectionStore? lastConnectionStore;

  /// gh-2699: the Files = Drive wiring — its first pull may land after this
  /// screen's boot listing, so the manager refreshes on
  /// [DriveSyncWiring.remoteContentReady].
  final DriveSyncWiring? driveSync;

  /// Media overrides forwarded to newly created placeholder services.
  final MediaModelsStore? mediaModelsStore;

  /// Network mode (issue #955), forwarded to [faHomeScreen].
  final NetworkModeController? networkMode;
  final NetworkSessionManager? networkSessions;

  /// A placeholder session so the home never lands empty: user always has
  /// an active session, apps render + open, the sessions list shows
  /// something to pick from. The placeholder uses a no-op stream (the LLM
  /// call errors gracefully) — when the user actually connects a provider
  /// via Settings, reconfigure takes over. The shape is the registry's
  /// NON-RUNNABLE marker ([isPlaceholderConnection], gh-2640): a run on it
  /// is refused at the send guard with the localized "no provider
  /// connected" message — it never produces a network request.
  static final placeholderConfig = AgentConfig(
    providerKind: 'openai-completions',
    modelId: placeholderModelId,
    baseUrl: '',
    apiKey: '',
  );

  @override
  State<_EmptyManagerHome> createState() => _EmptyManagerHomeState();
}

class _EmptyManagerHomeState extends State<_EmptyManagerHome> {
  FlutterSessionManager? _manager;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final env = widget.env ?? await createPlatformEnv();
      final manager = FlutterSessionManager(
        env: env,
        sessionsRoot: defaultSessionsRootForEnv(env),
        // #2138 HOLE-1: desktop builds ALWAYS enforce ownership.
        leaseStore: defaultLeaseStore(env),
        // gh-2699: refresh the boot listing when the wiring's first pull
        // materializes the Drive-held sessions.
        externalContentChanged: widget.driveSync?.remoteContentReady,
        driveSettled: widget.driveSync?.settled,
      );
      await manager.createSession(
        config: _EmptyManagerHome.placeholderConfig,
        serviceFactory: () => AgentService.create(
          config: _EmptyManagerHome.placeholderConfig,
          env: env,
          workspacePolicy: SessionWorkspacePolicy.fromProduct(
            widget.productConfig,
          ),
          trajectorySettingsStore: TrajectorySettingsScope.maybeOf(context),
          providerRegistry: widget.registry,
          mediaModelsStore: widget.mediaModelsStore,
        ),
      );
      if (!mounted) return;
      setState(() {
        _manager = manager;
        _error = null;
      });
    } on Object catch (error, stack) {
      debugPrint('[fah] empty-manager home failed: $error\n$stack');
      if (mounted) setState(() => _error = error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = _manager;
    if (manager != null) {
      return faHomeScreen(
        context: context,
        manager: manager,
        registry: widget.registry,
        lastConnectionStore: widget.lastConnectionStore,
        networkMode: widget.networkMode,
        networkSessions: widget.networkSessions,
      );
    }
    final error = _error;
    if (error != null) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const FaBrandTile(size: 48),
              const SizedBox(height: 24),
              Text(context.l10n.bootstrapSessionStartError(error)),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () {
                  setState(() => _error = null);
                  unawaited(_start());
                },
                child: Text(context.l10n.bootstrapRetry),
              ),
            ],
          ),
        ),
      );
    }
    return const Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FaBrandTile(size: 48),
            SizedBox(height: 24),
            CircularProgressIndicator(),
          ],
        ),
      ),
    );
  }
}

/// First-run screen: bring-your-own-key connection form (see
/// [AgentSettingsForm]) with a one-tap "Downloaded models" quick start above
/// it (see [DownloadedModelsQuickStart]). Keys typed here stay in memory for
/// the session (explicit saving happens in the settings Keys section, see
/// [SessionKeysStore]); saved custom providers persist (see
/// [ProviderRegistry]) and are offered in the picker, and the last
/// successful connection persists (see [LastConnectionStore]) and
/// pre-selects the form.
class SetupScreen extends StatelessWidget {
  const SetupScreen({
    super.key,
    this.env,
    this.registry,
    this.lastConnectionStore,
    this.sessionKeysStore,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.isWeb,
    this.networkMode,
    this.networkSessions,
    this.productConfig = FaProductConfig.stock,
    this.driveSync,
    this.mediaModelsStore,
  });

  final FaProductConfig productConfig;

  /// gh-2699: the Files = Drive wiring (see
  /// [BootstrapScreen.driveSync]) — a connect finished before the first
  /// pull still refreshes the listing when the pull lands.
  final DriveSyncWiring? driveSync;

  /// Media overrides forwarded to services created by the setup flow.
  final MediaModelsStore? mediaModelsStore;

  /// The shared execution env handed to [AgentService.create].
  final ExecutionEnv? env;

  /// The persisted custom-provider registry shown in the settings form.
  final ProviderRegistry? registry;

  /// The persisted last-connection store: pre-selects the form and is
  /// updated on every successful connect (quick start included).
  final LastConnectionStore? lastConnectionStore;

  /// The persisted saved-keys store: prefills key fields not covered by
  /// `--dart-define` or `.env` (see [SessionKeysStore]).
  final SessionKeysStore? sessionKeysStore;

  /// Engine overrides for the on-device providers (tests); default to the
  /// platform singletons.
  final WebLlmEngineApi? webLlmEngine;
  final TransformersJsEngineApi? transformersJsEngine;

  /// Overrides `kIsWeb` for tests that need to exercise the web provider
  /// picker on a host test platform.
  final bool? isWeb;

  /// Network mode (issue #955), forwarded to [faHomeScreen].
  final NetworkModeController? networkMode;

  /// The fa_network session manager (issue #955), forwarded with
  /// [networkMode].
  final NetworkSessionManager? networkSessions;

  Future<void> _connect(BuildContext context, AgentConfig config) async {
    // An on-device connect marks the engine configured — its provider row
    // appears in the settings list from now on.
    const onDeviceKinds = {webLlmProviderKind, transformersJsProviderKind};
    if (onDeviceKinds.contains(config.providerKind)) {
      await OnDeviceConfigScope.maybeOf(
        context,
      )?.markConfigured(config.providerKind);
    }
    final resolvedEnv = env ?? await createPlatformEnv();
    final manager = FlutterSessionManager(
      env: resolvedEnv,
      sessionsRoot: defaultSessionsRootForEnv(resolvedEnv),
      // #2138 HOLE-1: desktop builds ALWAYS enforce ownership (null =
      // web, where no atomic publish exists — E5).
      leaseStore: defaultLeaseStore(resolvedEnv),
      // gh-2699: a connect on a second device can finish before the
      // wiring's first pull — refresh the listing when it lands.
      externalContentChanged: driveSync?.remoteContentReady,
      driveSettled: driveSync?.settled,
    );
    // Inside the extension panel the relay serves the chat (no local
    // agent, no keys in the UI); null keeps the plain-web local path.
    final relay = await createRelayServiceIfHosted();
    if (relay != null) {
      // Issue #327: the mixed-row guard in reconfigure reads these rows.
      relay.providerRegistry = registry;
      // The relay session id is the SW's; the manager only needs a stable
      // key for the tile/active-session bookkeeping. The local session
      // lifecycle below does not apply — the SW owns the JSONL session.
      // A session_new/session_open from ANY surface arrives as an attach
      // broadcast; re-key the slot so active-dots and labels follow. The
      // hostedLiveId notifier is the single selection source every session
      // UI reads (wide sidebar + narrow drawer) — set it FIRST so the
      // rebuild triggered by the rekey already sees the new truth.
      relay.onLiveSessionIdChanged = (newId) {
        manager.hostedLiveId.value = newId;
        manager.rekeyActiveSession(newId);
      };
      manager.addSession(
        relay.relaySessionId.isEmpty ? 'relay' : relay.relaySessionId,
        relay,
      );
      // The hello/attach handshake completes inside
      // RelayAgentService.create — BEFORE the callback above exists — so
      // the boot-time resync fired into the void; converge once now that
      // the slot exists (no-op when the slot is already keyed right).
      final hostedLiveAtBoot = relay.liveSessionId;
      if (hostedLiveAtBoot != null && hostedLiveAtBoot.isNotEmpty) {
        manager.hostedLiveId.value = hostedLiveAtBoot;
        manager.rekeyActiveSession(hostedLiveAtBoot);
      }
    } else {
      await driveSync?.start();
      await manager.createOrResumeSession(
        config: config,
        createFactory: () => AgentService.create(
          config: config,
          env: env,
          workspacePolicy: SessionWorkspacePolicy.fromProduct(productConfig),
          trajectorySettingsStore: TrajectorySettingsScope.maybeOf(context),
          sessionKeys: sessionKeysStore,
          providerRegistry: registry,
          mediaModelsStore: mediaModelsStore,
        ),
        openFactory: () => AgentService.create(
          config: config,
          env: env,
          workspacePolicy: SessionWorkspacePolicy.fromProduct(productConfig),
          trajectorySettingsStore: TrajectorySettingsScope.maybeOf(context),
          sessionKeys: sessionKeysStore,
          providerRegistry: registry,
          mediaModelsStore: mediaModelsStore,
        ),
      );
    }
    // Connected — remember where we landed for the next boot (non-secret;
    // the key never reaches the store). Saved before navigation: the push
    // below completes only when the chat screen pops, which may be never.
    await lastConnectionStore?.saveFromConfig(config);
    if (!context.mounted) return;
    final navigator = Navigator.of(context);
    await navigator.pushReplacement(
      MaterialPageRoute(
        builder: (_) => faHomeScreen(
          context: navigator.context,
          manager: manager,
          registry: registry,
          lastConnectionStore: lastConnectionStore,
          networkMode: networkMode,
          networkSessions: networkSessions,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: productConfig.isStock
            ? Text(context.l10n.setupAppBarTitle)
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ProductBrandMark(productConfig: productConfig, size: 24),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      context.l10n.setupAppBarTitle.replaceAll(
                        'Fa',
                        productConfig.displayName,
                      ),
                    ),
                  ),
                ],
              ),
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DownloadedModelsQuickStart(
                  onConnect: (config) => _connect(context, config),
                  webLlmEngine: webLlmEngine,
                  transformersJsEngine: transformersJsEngine,
                ),
                AgentSettingsForm(
                  registry: registry,
                  initialConnection: lastConnectionStore?.connection,
                  keysStore: sessionKeysStore,
                  webLlmEngine: webLlmEngine,
                  transformersJsEngine: transformersJsEngine,
                  isWeb: isWeb,
                  onConnect: (config) => _connect(context, config),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
