import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:fa/analytics/product_analytics_bridge.dart';
import 'package:fa_ui/fa_ui.dart'
    show
        FaApprovalModeController,
        FaChatConnection,
        FaChatDelta,
        FaChatDeltaSource,
        FaChatExpandControl,
        FaChatMessage,
        FaChatService,
        TrajectoryServiceFeed;
import 'package:fa_ui/fa_ui.dart' as fa_ui show emptyResponsePlaceholder;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'power_guard.dart';
import 'app_log.dart';
import 'agent_service_notice_wiring.dart';
import 'app_config_loader.dart';
import 'image_registry_loader.dart';
import 'memory_config_loader.dart';
import 'context_window_config.dart';
import 'agent_tool_availability.dart';
import 'agent_service_compaction.dart';
import 'agent_service_events.dart';
import 'agent_service_sessions.dart';
import 'agent_service_connection_guard.dart';
import 'agent_service_history.dart';
import 'agent_service_wiring.dart';
import 'agent_service_inbox.dart';
import 'agent_service_host_builder.dart';
import 'agent_service_skills.dart';
import 'agent_service_lifecycle.dart';
import 'agent_service_media.dart';
import 'agent_service_office_readiness.dart';
import 'agent_service_custom_tools.dart';
import 'agent_service_background.dart';
import 'agent_service_config.dart';
import 'agent_service_deltas.dart';
import 'agent_service_prompt.dart';
import 'agent_service_runs.dart';
import 'agent_service_subagents.dart';
import 'relay/ext_runtime.dart';
import 'session_names_store.dart';
import 'package:fa/apps/app_preflight.dart';
import 'package:fa/apps/js_app_error_channel.dart';
import 'package:fa/apps/dynamic_messages.dart';
import 'package:fa/apps/open_app_tool.dart';
import 'package:fa/sandbox/env_factory.dart';
import 'package:fa/sandbox/host_web_shell_http.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/web_shell_http.dart';
import 'package:fa/services/approval_mode_store.dart';
import 'package:fa/services/platform_http_client.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/background_execution.dart';
import 'package:fa/services/live_activity.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/office/office_boot.dart';
import 'package:fa/services/agent_network_controller.dart';
import 'package:fa/services/task_models_store.dart';
import 'package:fa/services/video_service.dart';
import 'package:fa/services/video_tool.dart';
import 'package:fa/services/tools_availability_store.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/product_config_loader.dart';
import 'package:fa/services/session_parse_factory.dart';
import 'package:fa/services/session_listing.dart';
import 'package:fa/services/session_workspace_policy.dart';
import 'package:fa/services/sessions_root.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/services/skills_access_store.dart';
import 'package:fa/services/skills_toggles_store.dart';
import 'package:fa/sandbox/sandbox_registry.dart';
import 'package:fa/services/secrets_store.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/services/upload.dart';
import 'package:fa_office_agent/fa_office_agent.dart'
    show OfficeApi, officeToolApprovalOverrides;
import 'package:fa/webllm/webllm_types.dart';
export 'agent_service_compaction.dart'
    show
        AgentConfig,
        FahChatMessage,
        appCompactionFailureNoticeLead,
        appCompactionFailureNotice,
        StoreBackedRolesMap,
        CompactionWindowSizing;
export 'agent_service_events.dart' show AgentServiceEvents;
export 'agent_service_sessions.dart' show AgentServiceSessions;
export 'agent_service_connection_guard.dart'
    show
        isCodeMieProvider,
        ProviderConnectionException,
        providerConnectionProblem,
        modelRowMismatch,
        placeholderModelId,
        isPlaceholderConnection,
        liveConnectionConfig,
        noProviderConnectedMessage,
        decorateAuthErrors,
        hostQuotaMarkerPrefix,
        hostQuotaMarkerNoLink,
        hostQuotaMarker,
        decorateHostSession;
export 'agent_service_history.dart' show AgentServiceHistory;
export 'agent_service_wiring.dart' show AgentServiceWiring;
export 'agent_service_inbox.dart' show AgentServiceInbox;
export 'agent_service_host_builder.dart' show AgentServiceHostBuilder;
export 'agent_service_skills.dart'
    show AgentServiceSkills, seedBuiltinSkillPointers;
export 'agent_service_lifecycle.dart' show AgentServiceLifecycle;
export 'agent_service_transcript.dart' show AgentServiceTranscript;
export 'agent_service_assistant.dart' show AgentServiceAssistant;
export 'agent_service_background.dart' show AgentServiceBackground;
export 'agent_service_config.dart' show AgentServiceAppConfig;
export 'agent_service_deltas.dart' show AgentServiceDeltaDebug;
export 'agent_service_media.dart' show AgentServiceMedia;
export 'agent_service_persistence.dart' show AgentServicePersistence;
export 'agent_service_runs.dart'
    show
        AgentServiceRuns,
        completeOnceSystemPrompt,
        completeOnceConversation,
        completeOnceText;
export 'agent_service_subagents.dart' show AgentServiceSubagents;

typedef WindowSourceUncappedCap = ({
  int window,
  CapabilityWindowLayer source,
  int uncapped,
  int? cap,
});
typedef StringStringPair = (String, String);

/// A UI-facing chat message.
/// Shown in place of an assistant bubble when a completed turn produced
/// neither text nor tool calls — a small on-device model occasionally
/// returns an empty completion, and a blank bubble looks like a UI bug.
/// UI-only: the persisted session message keeps its real (empty) content.
/// Alias of the shared fa_ui constant.
const emptyResponsePlaceholder = fa_ui.emptyResponsePlaceholder;

/// A chat attachment already staged in the sandbox (see
/// [AgentService.stageAttachment]): [path] is the env-relative path the
/// outgoing message references; raster image attachments (see
/// [isInlineImageMimeType] — PNG/JPEG/GIF/WebP, never SVG) additionally
/// ride along inline for hosted providers.
typedef StagedAttachment = ({String path, Uint8List bytes, String mimeType});

/// Platforms whose agent runs without host-process spawning: MCP stdio
/// servers are "not applicable" there (the `config` tool refuses them —
/// issue #29 AC11); remote (`url`) MCP servers stay configurable.
/// Internal: shared across the agent_service facade files.
const noProcessPlatforms = {'web', 'android', 'ios'};

/// Wraps an [Agent] for the Flutter chat UI.
///
/// Persists sessions to [sessionsRoot] via [JsonlSessionRepo] and translates
/// agent lifecycle events into a list of [FahChatMessage].
class AgentService extends ChangeNotifier
    implements
        FaChatConnection,
        FaApprovalModeController,
        FaChatService,
        FaChatDeltaSource {
  /// The app's live service, when one exists (cleared on dispose).
  /// Settings surfaces that need agent-scoped state (the DAP page's
  /// agent-network row, issue #402) read it here instead of threading the
  /// service through widget trees. Null in widget tests.
  static AgentService? maybeCurrent;

  /// A hosted service (the SW relay) overrides this with a session-names
  /// store whose renames round-trip through the hosting backend so every
  /// surface sees them; `null` keeps the env-file store.
  SessionNamesStore? get namesStoreOverride => null;

  /// The agent's opt-in hub membership (issue #402) — surfaces read the
  /// live state and toggle the join from here.
  AgentNetworkController get agentNetwork =>
      agentNetworkValue ??
      (throw StateError('agentNetwork before initialize()'));

  /// The sleep-prevention guard (issue #325): acquired on `initialize`,
  /// released on `dispose`. Null (tests, web, `off` config) runs the
  /// session unguarded; failures only log.
  final PowerAssertionController? powerAssertion;

  /// Host web-search/fetch transport. Session clones must preserve this:
  /// withEnv uses null to mean the stock, unavailable browser shell relay.
  final WebSearchConfig? webSearchConfig;

  /// Resolves a loaded session's runtime cwd without changing its persisted
  /// metadata. Clones keep the same product policy across every open path.
  final SessionWorkspacePolicy workspacePolicy;

  /// Production provider functions close over this service's session id for
  /// prompt-cache affinity. Clones must rebuild that closure for their own
  /// session; injected test stream functions are deliberately reused.
  final bool _recreateStreamFunctionOnClone;

  /// Internal clone seam shared by the facade's session extension.
  bool get shouldRecreateStreamFunctionOnClone =>
      _recreateStreamFunctionOnClone;
  AgentService({
    required this.agent,
    required this.env,
    required this.sessionsRoot,
    JsonlSessionRepo? repo,
    SecretRedactor? redactor,
    this.config,
    this.webSearchConfig,
    this.workspacePolicy = const SessionWorkspacePolicy(),
    this.promptSuffix = '',
    Duration? responseTimeout,
    ApprovalMode? initialApprovalMode,
    @visibleForTesting bool watchExternalSessions = true,
    @visibleForTesting bool includeSharedSessionRoots = true,
    this.powerAssertion,

    /// Per-task-role model overrides for tests (gh-1077): when given, the
    /// store-backed roles resolver is built exactly like [withEnv]'s, so
    /// the IT suite can exercise the smol summarizer chain end to end.
    @visibleForTesting TaskModelsStore? taskModelsStore,

    /// Boot secrets for the roles resolver (and the redactor) on this
    /// constructor — the [SecretsExecutionEnv] snapshot equivalent.
    @visibleForTesting Map<String, String> bootSecrets = const {},

    /// The owner context-window cap (`agent.contextWindowCap`, gh-1077):
    /// drives the compaction wiring and the loop's over-window guard.
    @visibleForTesting int? contextWindowCap,

    /// Separate context limit for voice child sessions
    /// (`voice.contextWindowCap`); null reads the config/default at boot.
    @visibleForTesting int? voiceContextWindowCap,

    /// Test seam for the per-model capability override layer
    /// (`models.overrides`, gh-2479): injected INSTEAD of the config-file
    /// read so widget tests stay home-free. Null = the boot read (the
    /// production `withEnv` path) or the installed layer.
    @visibleForTesting ModelCapabilityOverrides? capabilityOverrides,

    /// Test seam for the roles resolver's stream factory (gh-1077 IT-1):
    /// lets the IT suite fake the smol summarizer's provider adapter
    /// instead of building a real HTTP one. Null = the default.
    @visibleForTesting
    StreamFunction Function(String kind, String apiKey)? rolesStreamFactory,

    /// Saved custom providers for the roles resolver's registry leg
    /// (issue #1552): chain entries may name these by name
    /// (`provider: aiai`). The [withEnv] boot maps the live
    /// [ProviderRegistry] instead.
    @visibleForTesting List<CustomProviderEntry> customProviders = const [],

    /// Shared product/user capture preference. Null preserves the legacy ON
    /// behavior unless [trajectoryEnabled] explicitly says otherwise.
    TrajectorySettingsStore? trajectorySettingsStore,
    bool trajectoryEnabled = true,

    /// gh-1745 request-blob spilling (`trajectory.requestBlobs` in the
    /// CLI; the app host carries the same policy with the same default).
    /// `false` restores the legacy inline persistence.
    this.trajectoryRequestBlobs = true,

    /// `trajectory.requestBlobMaxMb` — the per-session blob-dir byte
    /// budget in MB.
    this.trajectoryRequestBlobMaxMb = 50,

    /// `trajectory.requestBlobTtlDays` — the blob age bound in days.
    this.trajectoryRequestBlobTtlDays = 30,

    /// The `messaging:` section override (issue #2226): the wake-gating
    /// knobs. Defaults apply when absent; the production boot reads the
    /// config file inside [withEnv].
    @visibleForTesting
    MessagingConfig messagingConfig = const MessagingConfig(),

    /// Test seam for media-model overrides (voice sessions read their
    /// per-session TTS voice/speed from this store).
    @visibleForTesting MediaModelsStore? mediaModelsStore,
  }) : resolveSecretName = null,
       // ignore: prefer_initializing_formals
       mediaModelsStore = mediaModelsStore,
       bootProviderRegistry = null,
       // ignore: prefer_initializing_formals
       watchExternalSessions = watchExternalSessions,
       // ignore: prefer_initializing_formals
       includeSharedSessionRoots = includeSharedSessionRoots,
       secretsEnv = null,
       sessionKeys = null,
       // ignore: prefer_initializing_formals
       taskModelsStore = taskModelsStore,
       approvalModeStore = null,
       skillsAccessStore = null,
       skillsHomeDir = null,
       skillsAccessValue = SkillsAccess.granted,
       skillTogglesStore = null,
       toolsAvailabilityStore = null,
       // Pre-constructed-Agent path (tests): no Office bridge — the
       // outlook.* family stays absent unless a test wires the tools
       // itself (gh-2639).
       officeApi = null,
       _recreateStreamFunctionOnClone = false,
       _trajectoryEnabled =
           trajectorySettingsStore?.enabled ?? trajectoryEnabled,
       // ignore: prefer_initializing_formals
       contextWindowCap = contextWindowCap,
       // ignore: prefer_initializing_formals
       voiceContextWindowCap = voiceContextWindowCap,
       // ignore: prefer_initializing_formals
       _capabilityOverrides = capabilityOverrides,
       approval = ApprovalManager(
         mode: initialApprovalMode ?? ApprovalMode.write,
       ) {
    maybeCurrent = this;
    if (trajectorySettingsStore != null) {
      attachTrajectorySettingsStore(trajectorySettingsStore);
    }
    initializeDeltas();
    // Issue #2226: the wake-gating knobs (test seam — production boots
    // read the section inside [withEnv]).
    inboxWakePolicy = _policyFor(messagingConfig);
    // gh-2479: an injected override layer installs immediately (test
    // constructors boot no [withEnv] body); null keeps the installed
    // layer untouched (REG-1).
    final overrides = capabilityOverrides;
    if (overrides != null) modelCapabilityOverrides = overrides;
    // Issue #522: the deletion gate reads the shared live-session
    // heartbeats — the app must not delete a session a CLI owns.
    this.repo =
        repo ??
        JsonlSessionRepo(
          fs: env,
          sessionsRoot: sessionsRoot,
          // Resume diagnostics: session-open timings as `resume_timing`
          // lines in the app debug log (logs/app.log).
          timingLog: (line) => AppLog.i('resume', line),
          presenceStore: FileSessionPresenceStore(env: env, root: sessionsRoot),
          persistTransform: _persistTransform,
        );
    this.responseTimeout = responseTimeout ?? const Duration(seconds: 90);
    providerKindValue = agent.state.model.provider;
    // Seed the active endpoint from the model (reconfigure overwrites it) so
    // endpoint-aware UI never reads an uninitialized late field.
    activeBaseUrlValue = agent.state.model.baseUrl;
    activeApiKey = '';
    _wireImageDropNotice();
    wireTextOnlyImageDropNotice();
    wireOperativePinNotice();
    wireDeliverySloNotice();
    this.redactor = redactor;
    attachRedactor(redactor, bootSecrets);
    // gh-1077: the store-backed roles resolver — identical construction
    // to [withEnv]'s, so tests drive the real smol resolution path.
    if (taskModelsStore != null) {
      taskRolesResolver = ModelRolesResolver(
        config: ModelRolesConfig(roles: StoreBackedRolesMap(taskModelsStore)),
        secrets: bootSecrets,
        customProviders: customProviders,
        streamFactory: rolesStreamFactory,
      );
    }
    // gh-1077 AC4: the loop's over-window guard relief — one synchronous
    // compaction before the guard refuses (mutable knob: the agent
    // arrives pre-built here).
    agent.overWindowRelief = (overWindow) => relieveOverWindow(overWindow);
    attachApprovalPrompt();
    agent.subscribe(onAgentEvent);
    // Chat surfaces (the ✦ dynamic-messages list, inline widget tiles)
    // must never hit an uninitialized field on this path either.
    dynamicMessages = buildDynamicMessages();
    // Pre-constructed-Agent path (tests): the caller owns the registry, so
    // availability still resolves (capabilities from the agent's own tools)
    // but the registry is not re-synced on toggle.
    toolsAvailability = AgentToolAvailability(
      agent: agent,
      tools: agent.state.tools,
      onDevice: isOnDeviceKind(agent.state.model.provider),
      registry: null,
      rebuildPrompt: () {},
    );
  }

  /// F4 + issue #1889: cap drops are never silent — the app's debug log
  /// (logs/app.log) keeps every per-image drop event of every request,
  /// while the CHAT surface gets one latched, aggregated notice per
  /// meaningful drop-situation change ([chatImageNotice]; the chip + the
  /// details panel render it). Armed from every constructor (public,
  /// `withEnv`, relay base delegates here).
  void _wireImageDropNotice() {
    // The global seam is process-wide; the closure self-identifies so
    // dispose can disarm it ONLY when it is still ours — a later
    // service's arming never gets clobbered by an earlier dispose, and
    // a disposed service never keeps reporting into a dead notifier
    // (review round 1, PR #1891).
    armedImageDropReporter = (report) {
      for (final drop in report.drops) {
        AppLog.i(
          'images',
          'dropping [Image ${drop.index}] (${drop.keyPreview}…) '
              '${drop.fromCurrentMessage ? '(current message) ' : ''}'
              '— per-request cap reached',
        );
      }
      final view = imageDropUx.observe(report);
      // Silence (same situation) keeps the previous notice displayed;
      // null never clears the chip — only the user's dismiss does.
      if (view != null) chatImageNotice.value = view;
    };
    imageDropReportNotice = armedImageDropReporter;
  }

  /// Relay-mode base construction (issue #34 item 1): builds the shell the
  /// [RelayAgentService] extends — an idle local agent that never runs (its
  /// stream function throws if it ever were), a memory env, and no external
  /// session watching. Every chat surface member is overridden by the
  /// subclass; the local loop below stays untouched.
  AgentService.relayBase()
    : this(
        agent: Agent(
          streamFunction: _idleRelayStreamFunction,
          toolRegistry: ToolRegistry(const []),
        ),
        env: MemoryExecutionEnv(),
        sessionsRoot: 'memory://relay',
        watchExternalSessions: false,
      );

  /// The idle loop behind [relayBase]: proof it never runs.
  static AssistantMessageEventStream _idleRelayStreamFunction(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    throw UnsupportedError('relay mode: the local agent loop never runs');
  }

  /// Convenience factory that creates the right [ExecutionEnv] for the
  /// platform and wires up the agent.
  ///
  /// [env] overrides the platform env — the app passes its shared instance
  /// so the provider registry and the agent (and, on web, the IndexedDB
  /// snapshot persistence) all operate on one filesystem.
  ///
  /// [sessionKeys] / [providerRegistry] widen the named-secret resolution
  /// (media slot `apiKeyName` references) beyond the `.env` secrets store:
  /// user-saved keys (Keychain / `session_keys.json`) and custom-provider
  /// session keys resolve too.
  /// The `web_search`/`web_fetch` configuration for this host (gh-2391
  /// addendum 9 item 3): a product profile declaring `tools.webSearch.url`
  /// / `tools.webFetch.url` routes both tools through the host gateway
  /// with the live bridged session key as Bearer (the registry's named-key
  /// seam, so sign-in/sign-out rotates it); stock profiles keep the
  /// keyless DuckDuckGo-first chain and the client-side fetch.
  static WebSearchConfig _webSearchConfigFor(
    SecretsStore secrets,
    ProviderRegistry? registry,
  ) {
    final product = loadInjectedProductConfig();
    final tools = product.webTools;
    if (tools == null) return WebSearchConfig(secrets: secrets);
    final hostBaseUrl = product.hostConnection?.baseUrl.toString();
    if (hostBaseUrl == null) {
      // Review digest (#2469): gateway endpoints without a hostConnection
      // mean no bridged Bearer — surface the misconfiguration at boot
      // instead of silently riding the host unauthenticated.
      debugPrint(
        'fa: product profile declares tools.webSearch/webFetch urls but no '
        'hostConnection — host web tools run WITHOUT a session Bearer',
      );
    }
    return WebSearchConfig(
      secrets: secrets,
      hostSearchUrl: tools.webSearchUrl,
      hostFetchUrl: tools.webFetchUrl,
      hostBearerToken: hostBaseUrl == null
          ? null
          : () =>
                registry?.keyValueForName(
                  ProviderRegistry.keyNameFor(hostBaseUrl),
                ) ??
                '',
    );
  }

  static Future<AgentService> create({
    required AgentConfig config,
    ExecutionEnv? env,
    SessionKeysStore? sessionKeys,
    ProviderRegistry? providerRegistry,
    TaskModelsStore? taskModelsStore,
    MediaModelsStore? mediaModelsStore,
    TrajectorySettingsStore? trajectorySettingsStore,
    @visibleForTesting MediaGateway? mediaGatewayOverride,
    @visibleForTesting WebSearchConfig? webSearchConfigOverride,
    SessionWorkspacePolicy workspacePolicy = const SessionWorkspacePolicy(),
    @visibleForTesting StreamFunction? streamFunction,
    @visibleForTesting bool watchExternalSessions = true,
    String? sessionsRoot,
    OfficeApi? officeApi,

    /// Overrides the platform session-parse executor (issue #199). Tests
    /// inject a fake to keep parsing deterministic; production passes
    /// `createSessionParseExecutor()` (null on web → inline parsing).
    @visibleForTesting SessionParseExecutor? parseExecutor,

    /// Overrides the `~/.fah` home the yaml loader reads (issue #1078).
    String? configHomeDir,

    /// Overrides the `messaging:` section (issue #2226) — the wake-gating
    /// knobs. Null = the config file read inside [withEnv] (absent
    /// section = the defaults).
    @visibleForTesting MessagingConfig? messagingConfig,

    /// Overrides the `models.overrides` layer (gh-2479) — the per-model
    /// capability pins. Null = the config file read inside [withEnv].
    @visibleForTesting ModelCapabilityOverrides? capabilityOverrides,
  }) async {
    final resolvedEnv =
        env ?? await createPlatformEnv(httpClient: createPlatformHttpClient());
    final secretsStore = createSecretsStore();
    final secrets = mergeSecrets(await secretsStore.readAll(), sessionKeys);
    final approvalModeStore = ApprovalModeStore(resolvedEnv);
    final savedApprovalMode = await approvalModeStore.load();
    final skillsAccessStore = SkillsAccessStore(resolvedEnv);
    final savedSkillsAccess = await skillsAccessStore.load();
    final toolsAvailabilityStore = ToolsAvailabilityStore(resolvedEnv);
    final savedToolsConfig = await toolsAvailabilityStore.load();
    final skillTogglesStore = SkillsTogglesStore(resolvedEnv);
    final savedSkillToggles = await skillTogglesStore.load();
    final redactor = SecretRedactor.fromSecrets(secrets);
    // Agent skills + project context files (AGENTS.md & friends) ride the
    // same ExecutionEnv, so they work on every platform (web sandbox too):
    // progressive disclosure — metadata in the prompt, bodies via `read`.
    // The timeout is not decorative: rootBundle.loadString of a > ~50 KB
    // asset never completes inside flutter_test's FakeAsync zone (its
    // real-IO completion never reaches the fake zone), and the contract
    // above says seeding must NEVER block session creation.
    try {
      await seedBundledSkills(resolvedEnv).timeout(const Duration(seconds: 5));
    } on Object {
      // Best-effort seeding — continue without it.
    }
    final promptSuffixResult = await discoverPromptSuffix(
      resolvedEnv,
      savedSkillsAccess ?? SkillsAccess.granted,
      homeDir: desktopHomeDir(),
      skillToggles: savedSkillToggles,
    );
    final (promptSuffix, enabledSkills) = promptSuffixResult;
    // Always wrap: the `request_secret` tool injects user-granted keys into
    // the LIVE env at runtime (see [handleSecretRequest]), so the wrapper
    // must be in place even when the boot-time secret set is empty.
    final secretsEnv = SecretsExecutionEnv(resolvedEnv, secrets)
      // gh-1444 AC4: the presence roster is the ADVERTISED name list — the
      // boot values plus the well-known key names the app's Keys section
      // always lists even when unset — so the sandbox `env` renders
      // `NAME: ABSENT` for a not-yet-granted name instead of the variable
      // silently not existing (the C4 empty-expansion retry loop).
      ..registerSecretNames({...secrets.keys, ...knownKeyNames});
    final resolvedSessionsRoot =
        sessionsRoot ?? defaultSessionsRootForEnv(resolvedEnv);
    return AgentService.withEnv(
      env: secretsEnv,
      secretsEnv: secretsEnv,
      sessionKeys: sessionKeys,
      config: config,
      messagingConfigOverride: messagingConfig,
      // gh-1409 (review round 2, BLOCKING): publish the boot discovery's
      // enabled skills — the pin registry's source set — instead of
      // dropping them (they rode only the prompt suffix before, so the
      // app host's pin mechanism was silently inert until a settings
      // change re-published the list).
      operativeSkills: enabledSkills,
      providerRegistry: providerRegistry,
      redactor: redactor,
      bootSecrets: secrets,
      streamFunction: streamFunction,
      watchExternalSessions: watchExternalSessions,
      taskModelsStore: taskModelsStore,
      mediaModelsStore: mediaModelsStore,
      trajectorySettingsStore: trajectorySettingsStore,
      mediaGatewayOverride: mediaGatewayOverride,
      parseExecutor: parseExecutor ?? createSessionParseExecutor(),
      sessionsRoot: resolvedSessionsRoot,
      officeApi: officeApi ?? bootOfficeApi(),
      webSearchConfig:
          webSearchConfigOverride ??
          _webSearchConfigFor(secretsStore, providerRegistry),
      workspacePolicy: workspacePolicy,
      initialApprovalMode: savedApprovalMode,
      approvalModeStore: approvalModeStore,
      initialSkillsAccess: savedSkillsAccess ?? SkillsAccess.granted,
      skillsAccessStore: skillsAccessStore,
      initialSkillToggles: savedSkillToggles,
      skillTogglesStore: skillTogglesStore,
      initialToolsConfig: savedToolsConfig,
      toolsAvailabilityStore: toolsAvailabilityStore,
      // Sleep prevention (issue #325): one assertion for the app
      // session's lifetime; null on web / off / unreadable config.
      powerAssertion: createAppPowerAssertion(),
      skillsHomeDir: desktopHomeDir(),
      // Live stores FIRST: a key edited in Settings must win over the
      // boot-time snapshot (the keychain write updates the registry, not
      // this map — boot map last so edited provider keys apply
      // immediately). The boot map still covers dotenv entries and
      // request_secret grants (it is runtime-mutable for those).
      resolveSecretName: (name) async =>
          providerRegistry?.keyValueForName(name) ??
          sessionKeys?.valueOf(name) ??
          secrets[name],
      promptSuffix: promptSuffix,
      configHomeDir: configHomeDir,
      capabilityOverridesOverride: capabilityOverrides,
    );
  }

  /// Merges the named secrets the agent runs with: [dotenv] (the `.env`
  /// secrets store) first, then the user-saved [sessionKeys] entries
  /// OVERRIDE on conflict — an explicit save in the settings Keys section
  /// wins over the dev `.env`. The merged map feeds the bash environment
  /// ([SecretsExecutionEnv]), the [SecretRedactor], and the system prompt's
  /// "Available secret env vars" name list.
  @visibleForTesting
  static Map<String, String> mergeSecrets(
    Map<String, String> dotenv,
    SessionKeysStore? sessionKeys,
  ) {
    final merged = Map<String, String>.of(dotenv);
    if (sessionKeys != null) {
      for (final name in sessionKeys.names) {
        final value = sessionKeys.valueOf(name);
        if (value != null && value.isNotEmpty) merged[name] = value;
      }
    }
    return merged;
  }

  /// Internal: shared across the agent_service facade files.
  AgentService.withEnv({
    Map<String, String> bootSecrets = const {},
    required this.env,
    required AgentConfig config,
    required String sessionsRoot,

    /// The `messaging:` override (issue #2226): tests inject it so the
    /// wake-gate knobs are deterministic; production leaves it null and
    /// the config-file read inside the body wins.
    @visibleForTesting MessagingConfig? messagingConfigOverride,

    /// The override-layer test seam (gh-2479, the `messagingConfig`
    /// pattern): IT tests inject it so the boot never reads a real home's
    /// `models.overrides`. Null = the config-file read inside the body.
    ModelCapabilityOverrides? capabilityOverridesOverride,
    SecretRedactor? redactor,
    this.webSearchConfig,
    this.workspacePolicy = const SessionWorkspacePolicy(),
    StreamFunction? streamFunction,
    bool? recreateStreamFunctionOnClone,
    bool watchExternalSessions = true,
    bool includeSharedSessionRoots = true,
    MediaKeyResolver? resolveSecretName,
    this.mediaModelsStore,
    TrajectorySettingsStore? trajectorySettingsStore,
    bool trajectoryEnabled = true,
    @visibleForTesting MediaGateway? mediaGatewayOverride,
    OfficeApi? officeApi,
    // The session-parse executor (issue #199): non-null routes ALL record
    // parsing through it (background isolates in production); null keeps
    // inline parsing (tests stay deterministic).
    SessionParseExecutor? parseExecutor,
    this.secretsEnv,
    this.sessionKeys,
    this.taskModelsStore,
    ProviderRegistry? providerRegistry,
    this.promptSuffix = '',
    ApprovalMode? initialApprovalMode,
    this.approvalModeStore,
    SkillsAccess? initialSkillsAccess,
    this.skillsAccessStore,
    Map<String, bool> initialSkillToggles = const {},
    this.skillTogglesStore,
    ToolsConfig? initialToolsConfig,
    this.toolsAvailabilityStore,
    String? skillsHomeDir,
    this.powerAssertion,
    List<Skill> operativeSkills = const [],

    /// The `~/.fah` home the yaml loader reads (issue #1078).
    String? configHomeDir,

    /// gh-1745 spill policy — `withEnv` boots with the defaults (the
    /// app's yaml surface carries no trajectory section yet).
    bool trajectoryRequestBlobs = true,
    int trajectoryRequestBlobMaxMb = 50,
    int trajectoryRequestBlobTtlDays = 30,
  }) // ignore: prefer_initializing_formals — private fields, public params
    // ignore: prefer_initializing_formals
    : skillsHomeDir = skillsHomeDir,
       // ignore: prefer_initializing_formals
       officeApi = officeApi,
       // ignore: prefer_initializing_formals
       _capabilityOverrides = capabilityOverridesOverride,
       // ignore: prefer_initializing_formals
       watchExternalSessions = watchExternalSessions,
       // ignore: prefer_initializing_formals
       includeSharedSessionRoots = includeSharedSessionRoots,
       // ignore: prefer_initializing_formals
       trajectoryRequestBlobs = trajectoryRequestBlobs,
       // ignore: prefer_initializing_formals
       trajectoryRequestBlobMaxMb = trajectoryRequestBlobMaxMb,
       // ignore: prefer_initializing_formals
       trajectoryRequestBlobTtlDays = trajectoryRequestBlobTtlDays,
       config = config,
       _recreateStreamFunctionOnClone =
           recreateStreamFunctionOnClone ?? streamFunction == null,
       _trajectoryEnabled =
           trajectorySettingsStore?.enabled ?? trajectoryEnabled,
       skillsAccessValue = initialSkillsAccess ?? SkillsAccess.granted,
       skillToggles = initialSkillToggles,
       _bootOperativeSkills = operativeSkills,
       resolveSecretName = resolveSecretName,
       // ignore: prefer_initializing_formals
       bootProviderRegistry = providerRegistry,
       approval = ApprovalManager(
         mode: initialApprovalMode ?? ApprovalMode.write,
         // Outlook taskpane (issue #182): read_attachment streams
         // attacker-controlled bytes and insert_draft_body rewrites the
         // user's draft — both prompt on EVERY call in EVERY session mode
         // (the override outranks mode, turn grants and always-allow).
         overrides: officeApi == null
             ? const {}
             : officeToolApprovalOverrides(),
         overrideOrigins: officeApi == null
             ? const {}
             : {
                 for (final name in officeToolApprovalOverrides().keys)
                   name: 'Outlook always-prompt guard',
               },
       ),
       sessionsRoot = sessionsRoot {
    maybeCurrent = this;
    if (trajectorySettingsStore != null) {
      attachTrajectorySettingsStore(trajectorySettingsStore);
    }
    // Issue #522: deletions refuse sessions with a live CLI heartbeat.
    repo = JsonlSessionRepo(
      fs: env,
      sessionsRoot: sessionsRoot,
      parseExecutor: parseExecutor,
      presenceStore: FileSessionPresenceStore(env: env, root: sessionsRoot),
      persistTransform: _persistTransform,
    );
    _wireImageDropNotice();
    wireTextOnlyImageDropNotice();
    wireOperativePinNotice();
    wireDeliverySloNotice();
    providerKindValue = config.providerKind;
    activeBaseUrlValue = config.baseUrl;
    activeApiKey = config.apiKey;
    this.redactor = redactor;
    // CodeMie can be slow to start (long first-token latency); give it
    // more room than the standard 90s. On-device gets 10 min for shader
    // compilation / weight loading.
    responseTimeout = isOnDeviceKind(config.providerKind)
        ? const Duration(minutes: 10)
        : isCodeMieProvider(config.baseUrl)
        ? const Duration(minutes: 5)
        : const Duration(seconds: 90);
    // On-device backends have small context windows; keep only the core
    // coding tools so the tool-instruction block stays small.
    final isOnDevice = isOnDeviceKind(config.providerKind);
    // Media generation gateway: resolves per-modality endpoints from
    // media_models.json with the ACTIVE connection as fallback (the closure
    // reads the mutable provider fields, so `reconfigure` is picked up).
    mediaGatewayValue =
        mediaGatewayOverride ??
        MediaGateway(
          env: env,
          store: mediaModelsStore,
          fallback: () => MediaFallback(
            providerKind: providerKindValue,
            baseUrl: activeBaseUrlValue,
            modelId: agent.state.model.id,
            apiKey: activeApiKey,
          ),
          resolveKey: resolveSecretName,
        );
    // Video reading: frames via the `fah/video` channel, described by the
    // media_models.json `vision` slot (falling back to the main connection
    // when its model accepts images — the settings checkbox wins over the
    // id heuristic).
    videoReaderValue = VideoReader(
      video: createVideoService(),
      gateway: mediaGatewayValue!,
      mainSupportsImages: () =>
          this.config?.supportsImages ??
          modelIdSuggestsVision(agent.state.model.id),
    );
    // Session-correlation env vars (FAH_SESSION_ID/FILE/PROVIDER/MODEL) for
    // the bash tool, resolved live per exec; sits OUTSIDE the secrets
    // wrapper so neither layer can shadow the other (disjoint FAH_ names).
    // Issue #1079 slice 5: the LAYER is appended by the shared builder
    // (baseEnv → session vars) — no hand-built `toolEnv` anymore.
    //
    // The messaging root: sessions root + encoded session scope +
    // `/messages`. The builder computes the same path for the fabric
    // (buildAgentFabric over sessionRoot + sessionCwd); this copy feeds
    // the receipt trail and the queue closures.
    final messagesRoot =
        '$sessionsRoot/${encodeSessionCwd(env.sessionCwd)}/messages';
    // The swappable file fabric arrives from the builder below; the queue
    // closures are lazy and only dereference it on delivery.
    SwappableMessagingRepository? wiredFileFabric;
    // gh-1180 AC4: the persisted receipt trail for scheduled mail —
    // scheduled / delivered / delivery_failed / scan_failed — so a
    // post-mortem can tell "timer never fired" from "wake refused"
    // without reading source. Best-effort: a failing trail logs only.
    // Held on the service (see [scheduledReceipts]): the app host's
    // wake path appends its events to the same trail.
    scheduledReceipts = ScheduledReceiptLog(
      env: env,
      path: () => '$messagesRoot/_scheduled/receipts.jsonl',
      onError: (text) => AppLog.i('sched', text),
    );
    scheduledMessages = ScheduledMessageQueue(
      env: env,
      repo: () => wiredFileFabric!,
      root: () => messagesRoot,
      // Self-reminders must target the session's real mailbox — the legacy
      // literal 'self' leaked them into a phantom mailbox (the fired mail
      // itself is already visible in chat as a user message, so no extra
      // UI notice channel here; the CLI prints [sched] lines).
      selfMailbox: () => subagentManagerValue?.mailboxOf('main') ?? 'main',
      // Ownership tag for schedule records: a sweeper re-addresses a
      // self-addressed record only when the stored prefix matches this
      // session — another instance's record stays with its owner (#59).
      ownerPrefix: () => subagentManagerValue?.mailboxPrefix ?? '',
      // Failure isolation (issue #270): a failed delivery lands in the
      // app log, never kills the delivery heartbeat — the record stays
      // for the next sweep.
      onError: (text) => AppLog.i('sched', text),
      receipts: scheduledReceipts,
    );
    // Arm the delivery timer; best-effort (an unwritable root keeps the
    // app booting, the tools just report unavailable).
    unawaited(scheduledMessages.start());
    // Real JSONL child sessions at completion (fast register keeps the
    // steering race away; transcript lands when the child finishes).
    Future<Session> childSessionFactory(String parentId, String childId) async {
      return repo.create(
        JsonlSessionCreateOptions(
          cwd: env.sessionCwd,
          metadata: {
            'agent': 'subagent',
            'id': childId,
            'parent': parentId,
            'model': config.toModel().id,
          },
        ),
      );
    }

    final memoryConfig = loadAppMemoryConfig(env.sessionCwd);
    // The yaml sections the app honors (issue #1078): the CLI's own
    // parsers; warnings surface once here, boot never blocks (E2/AC7).
    final appConfig = loadAppFahConfig(
      projectDir: env.sessionCwd,
      homeDir: configHomeDir,
    );
    for (final warning in appConfig?.warnings ?? const <String>[]) {
      AppLog.i('config', warning);
    }
    // Issue #2226: the wake-gating knobs — the SAME `messaging:` section
    // the CLI boots with (both hosts resolve identical sections; a bad
    // section already warned above and reads as the defaults). The test
    // override wins over the file.
    inboxWakePolicy = _policyFor(
      messagingConfigOverride ??
          appConfig?.messaging ??
          const MessagingConfig(),
    );
    // AC5: the SAME global the CLI publishes — re-set every creation so
    // a config edit applies to the next session; AC4's pipeline config.
    // FA_PROVIDER_TIMEOUT_SECONDS folds in over the yaml section (issue
    // #1036, review round 1): the same env-wins precedence the CLI boot
    // applies, so both hosts resolve identical watchdog budgets.
    try {
      providerTimeoutsOverride = applyProviderTimeoutEnvOverride(
        appConfig?.providerTimeouts,
        faProviderTimeoutSecondsEnv(),
      );
    } on ConfigException catch (error) {
      // Degrade like every other config problem here (E2): warn and keep
      // the yaml section — boot never blocks on a malformed env override.
      AppLog.i('config', error.message);
      providerTimeoutsOverride = appConfig?.providerTimeouts;
    }
    yamlRedactConfig = appConfig?.redact;
    // GOAL #2394 (review round 1, host parity): the `compaction:` tuning
    // keys — the app honors them exactly like the CLI (merged scopes);
    // a bad section already warned above and reads as the defaults.
    appCompactionTuning = appConfig?.compactionTuning;
    // Session image registry (`images:` section, issue #171): process-wide
    // like in the CLI; core default is on, user config honored where the
    // config is readable.
    imageRegistryConfig =
        loadAppImageRegistryConfig() ?? const ImageRegistryConfig();
    memoryController = MemoryController(
      env: env,
      // User-scope memory root (gh-1276): without it every user-scope
      // add is a silent no-op that still reports "saved". Desktop → the
      // real home (CLI parity, ~/.fah/memory); sandboxed platforms
      // (iOS/Android/web, no OS home) → a sandbox-local root next to the
      // project store.
      userRoot: appMemoryUserRoot(
        configHomeDir: configHomeDir,
        desktopHome: desktopHomeDir(),
        envCwd: env.cwd,
      ),
      // `memory:` section of ~/.fah/config.yaml — the same git-backed
      // memory path overrides the CLI honors (null = .fah/memory default).
      projectStoragePath: memoryConfig?.projectPath,
      userStoragePath: memoryConfig?.userPath,
      // Semantic search + consolidate() need an LLM: per call the smol
      // task-model override (resolver is built below — the closure reads it
      // lazily), else the main model.
      llmProvider: HarnessLlmProvider(resolve: () => resolveMemoryLlmSlot()),
      // gh-1393: the degrade swallows (LLM search → keywords, plain-store
      // add fallback) leave a breadcrumb in the app log — the iOS
      // "Invalid core" family becomes diagnosable in the field.
      onDegrade: (message) => AppLog.i('memory', message),
    );
    // Model-roles resolver backed by the TaskModelsStore: `smol` (compaction
    // + explore) and `subagent` (delegation) overrides resolve through it;
    // the Map reads the store lazily, so settings changes apply on the next
    // spawn without rebuilding the agent. yaml `roles:` fills the gaps
    // (AC1, E1: store wins per role); the MAIN model is never re-pointed
    // from config — unlike the CLI, it stays the explicit UI choice.
    final taskModelsStore = this.taskModelsStore;
    final yamlRoles = appConfig?.roles;
    if (taskModelsStore != null || yamlRoles != null) {
      taskRolesResolver = ModelRolesResolver(
        config: ModelRolesConfig(
          // gh-1077 AC5: StoreBackedRolesMap is the public, parity-tested
          // app-stores → roles mapping; #1078 layers the yaml fallback.
          roles: StoreBackedRolesMap(
            taskModelsStore,
            fallback: yamlRoles?.roles,
          ),
          pathOverrides: yamlRoles?.pathOverrides ?? const [],
          retry: yamlRoles?.retry ?? const ModelRolesRetryPolicy(),
        ),
        secrets: secretsEnv?.secretsSnapshot() ?? const {},
        // Issue #1552: yaml `roles:` chains may name saved providers by
        // name (`provider: aiai`) — the registry leg resolves them through
        // the live provider registry exactly like the kind+baseUrl form.
        // The app registry carries no keyName (keys are session-memory);
        // entry defaults only widen NAME resolution, key provenance is
        // unchanged (issue #40 invariant).
        customProviders: [
          for (final provider in providerRegistry?.providers ?? const [])
            CustomProviderEntry(
              name: provider.name,
              apiType: provider.kind ?? 'openai',
              baseUrl: provider.baseUrl,
              modelId: provider.modelId,
            ),
        ],
      );
      // 429 rotation notices surface in the log (CLI parity).
      taskRolesResolver!.onNotice = (notice) =>
          AppLog.i('roles', notice.describe());
      taskRolesResolver!.sessionId = () => session?.cachedId;
    }
    // gh-1164 Part B: JS app render/runtime/load errors ride the shared
    // error channel — a gated notice re-enters the conversation the same
    // way (steered mid-run, a fresh system-notice turn while idle).
    jsAppErrorSub = JsAppErrorChannel.instance.onDeliver.listen(onJsAppError);
    // Interactive dynamic messages (issue #102): the host machinery behind
    // the `dynamic_message` tool — session-scoped JS widgets rendered
    // inline in the transcript with the full installed-app engine surface.
    dynamicMessages = buildDynamicMessages();
    // Issue #1079 slice 5: the core stack — env chain, capability-gated
    // core tools, messaging fabric, task/subagent complex, registry and
    // agent — is wired by the shared builder over the app host profile
    // (`flutter-app`) and this shell's typed services. The shell keeps
    // lifecycle glue: stores, prompt composition, availability, and the
    // post-construction attachments.
    final wired = wireAgentCore(
      profile: flutterAppHostProfile,
      services: appHostServices(
        webSearchConfig: webSearchConfig,
        isOnDevice: isOnDevice,
        childSessionFactory: childSessionFactory,
        rolesResolver: taskRolesResolver,
        officeApi: officeApi,
        // gh-1956 review: the app host honors `subagents.replyAutoSpill`
        // (the kill switch) through the same parsed-section handoff.
        subagentsConfig: appConfig?.subagents,
      ),
    );
    coreToolEnvValue = wired.env;
    // The env predates secrets/provider registry creation (and may already be
    // wrapped in persistence + secrets decorators). Attach the browser shell
    // relay only now, with the SAME live bridged Bearer resolver and live cube
    // gate as the host web tools. Native/stock shells reject this attachment.
    // The app host sandbox capability stays off. When the caller supplied an
    // actual SDK cube decorator, its activeSpec is the sole live source: the
    // stable gate observes updateSpec/clearSpec on every initial/hop check.
    final shellNetworkGate =
        wired.networkGate ??
        webShellNetworkGateFor(env) ??
        webSearchConfig?.networkGate;
    final shellRelay = webSearchConfig?.hostFetchUrl == null
        ? const UnavailableWebShellHttpRelay()
        : HostWebShellHttpGateway(
            webSearchConfig!.withNetworkGate(shellNetworkGate),
          );
    attachWebShellHttpRelay(
      env,
      shellRelay,
      networkGate: () => shellNetworkGate,
    );
    wiredFileFabric = wired.fileFabric;
    sessionFileFabric = wired.fileFabric;
    // Builder-owned complex (issue #1079 slice 3): the shell keeps only
    // handles + callbacks.
    subagentManagerValue = wired.subagentManager!;
    taskConfig = wired.taskConfig;
    // The app agent's opt-in hub membership (issue #402 AC3): the
    // controller owns the settings store and swaps the hub-primary
    // composite over the builder's file fabric when enabled.
    final network = AgentNetworkController(
      env: env,
      fileLayer: wired.fileLayer!,
      fileFabric: wired.fileFabric!,
    );
    agentNetworkValue = network;
    unawaited(network.start());
    // Background `task` jobs settle the same way (issue #958): the settled
    // child's async-result re-enters the conversation — steered mid-run,
    // a fresh turn while idle. Without this the orchestrator sits idle
    // until the user pings.
    taskCompletionsSub = wired.taskConfig!.jobManager.completions.listen(
      onTaskJobCompleted,
    );
    // Owner context-window cap (gh-1077): `agent.contextWindowCap`, the
    // same project < user config chain the CLI honors. Null = uncapped.
    contextWindowCap = loadAppContextWindowCap(env.sessionCwd);
    voiceContextWindowCap =
        appConfig?.voiceContextWindowCap ?? defaultVoiceContextWindowCap;
    // Per-model capability overrides (`models.overrides`, gh-2479): the
    // SAME process-wide layer the CLI installs at boot — roles chains and
    // the active model resolve the pins. A test seam wins (home-free
    // suites); null keeps every build byte-identical (REG-1).
    modelCapabilityOverrides =
        _capabilityOverrides ?? loadAppCapabilityOverrides();
    // Registry + agent: assembled by the shared builder (issue #1079
    // slice 5) — core tools, then the app-platform extension, then the
    // gated task surface, the canonical composition. The shell passes the
    // composed prompt and the live stream-function picker; the builder
    // owns every gating decision.
    final stack = wired.buildAgentStack(
      streamFunction: streamFunction ?? streamFunctionFor(config),
      spec: AgentWiringSpec(
        model: _resolveWindowModel(config),
        systemPrompt: composeSystemPrompt(config),
        // The loop's over-window guard measures against the effective
        // (capped) window, and issue #387 relief gives a hard overflow ONE
        // synchronous compaction before the turn dies — CLI parity.
        contextWindowCap: contextWindowCap,
        overWindowRelief: (overWindow) => relieveOverWindow(overWindow),
      ),
    );
    _toolRegistry = stack.registry;
    agent = stack.agent;
    // Surface provider-phase steering interrupts in the app log: a
    // mid-stream voice/agent mail steering can cancel a zero-byte request
    // (finalizeAssistant shows "Request was aborted" with 0 content blocks)
    // and resubmit with the steering message — this line names that cause.
    agent.onSteeringInterruptNotice = (line) => debugPrint('[Fa] $line');
    // GOAL #2394 (D6/E37): record tags on the wire only under the
    // structured engine; re-synced at every auto-compaction run.
    agent.recordTagsEnabled =
        appCompactionEngine == CompactionEngine.structured;
    // Boot beacon for the office pane e2e (issue #182): proves the app
    // booted WITH the mail surface when running as the Outlook taskpane.
    if (officeApi != null) {
      debugPrint('[fah] office: outlook.* tools registered (office host)');
    }
    // gh-1409: publish the boot discovery's enabled skills — the pin
    // registry's source set (re-published on consent/toggle changes).
    agent.operativeSkills = List.of(_bootOperativeSkills);
    // The main agent's inbox: children + other Fa instances (turn boundaries).
    agent.externalSteeringSource = mainInboxMessages;
    // Non-draining probe for the same inbox: mid-run mail also triggers the
    // tool phase's soft-yield so a long bash/task call does not delay it.
    agent.externalSteeringProbe = () async {
      final manager = subagentManagerValue;
      if (manager == null) return false;
      return await manager.pendingInboxCount(manager.selfId) > 0;
    };
    attachRedactor(redactor, bootSecrets);
    attachApprovalPrompt();
    // ttsr: rules (AC3) — the CLI's controller/manager pair.
    attachAppConfigTtsr(appConfig);
    // Structured compaction recall (issue #148 D3): `compact_expand`
    // resolves numeric marker ids against the LIVE session; the per-turn
    // expand budget resets on every new user message through the agent
    // subscription. Registered after agent construction (the controller
    // needs the agent), mirroring the CLI host.
    final compactExpand = CompactExpandController(
      agent: agent,
      session: () => session,
    );
    this.compactExpand = compactExpand;
    stack.registry.register(compactExpand.tool);
    agent.state.tools = stack.registry.tools;
    agent.subscribe(onAgentEvent);
    // Capability-gated tool availability (issue #19): capabilities follow
    // the actual wiring above, the gate hides/restores per config, and the
    // seeded store choices apply before the first run.
    // GOAL #28 (issue #2416 review round 2): a direct call to a deferred
    // tool routes to the deferred-mount path — mount live, call proceeds.
    agent.missingToolResolver = (name) async {
      final availability = toolsAvailability;
      final tool = await availability.resolveDeferredToolForCall(name);
      return tool;
    };
    toolsAvailability = AgentToolAvailability(
      agent: agent,
      tools: stack.registry.tools,
      onDevice: isOnDevice,
      registry: stack.registry,
      initialConfig: initialToolsConfig ?? const ToolsConfig(),
      // yaml `tools:` scopes under the runtime store (AC2/E1).
      configScopes: [
        if (appConfig case final s?) (ToolScope.global, s.userTools),
        if (appConfig case final s?) (ToolScope.project, s.projectTools),
      ],
      loadMode: appConfig?.loadMode ?? AgentLoadMode.defaultMode,
      rebuildPrompt: () {
        agent.state.systemPrompt = composeSystemPrompt(config);
      },
    );
    // The vision capability is asynchronous (slot + named key resolution).
    // Sync AFTER the gate exists, then follow the shared slot store; the
    // tool itself re-resolves its config per execution for credential rotation.
    mediaModelsStore?.addListener(syncInspectImageTool);
    unawaited(syncInspectImageTool());
    // gh-2653: shared Office readiness machine (post-availability wiring).
    attachOfficeReadiness();
    // Product host Swagger family: late-registers into this service and
    // every clone through this same withEnv path, with one shared spec cache.
    startCustomTools();
    // Durable facts from past sessions join the prompt asynchronously
    // (memory stores initialize lazily; recompose on arrival).
    unawaited(refreshMemorySection());
    // gh-1444 E3: the Keys settings section is the production revocation
    // path — a delete there revokes the live value (the roster keeps the
    // name visible as ABSENT) and a re-save re-injects it.
    final sessionKeysStore = sessionKeys;
    if (sessionKeysStore != null) {
      for (final name in sessionKeysStore.names) {
        final value = sessionKeysStore.valueOf(name);
        if (value != null && value.isNotEmpty) storeSecretNames.add(name);
      }
      sessionKeysStore.addListener(reconcileSessionKeySecrets);
      sessionKeysStore.addListener(syncInspectImageTool);
    }
    // Issue #2156 P1: provider→live-model linkage. The office add-in
    // (and every post-onboarding home) boots a placeholder session; a
    // provider added to the registry afterwards (or its key, minted by a
    // sign-in) never reached the live chat. Listen for the registry
    // change — and check once at boot, so a restart with a keyed registry
    // lands on the provider without a picker visit.
    final registry = bootProviderRegistry;
    if (registry != null) {
      registry.addListener(applyLinkedProvider);
      registry.addListener(syncInspectImageTool);
      unawaited(applyLinkedProvider());
    }
  }

  /// Whether [providerKind] is an on-device backend (WebLLM or
  /// transformers.js), which needs the relaxed response timeout.
  static bool isOnDeviceKind(String providerKind) =>
      providerKind == webLlmProviderKind ||
      providerKind == transformersJsProviderKind;

  /// The system prompt composition lives in the
  /// `agent_service_prompt.dart` part (issue #692 B): `{{commands}}` is
  /// filled from the central sandbox registry for the current platform,
  /// sandboxed hosts additionally get the host-profile section, and the
  /// desktop prompt stays byte-identical. Exposed to tests with an
  /// optional platform override (host tests otherwise always resolve the
  /// desktop profile).
  @visibleForTesting
  static String effectiveSystemPromptForTest(
    AgentConfig config,
    SecretRedactor? redactor, [
    SandboxPlatform? platformOverride,
  ]) => effectiveAgentSystemPrompt(config, redactor, platformOverride);

  /// The composed registry's tool names, in registration order (issue
  /// #692 AC1 tests): pins the per-host availability floor — surfaces the
  /// sandbox cannot run (LSP, MCP servers, DAP, checkpoints, the sqlite
  /// engine) must be ABSENT from the app registry, not merely error at
  /// call time.
  @visibleForTesting
  List<String> get registeredToolNamesForTest => [
    for (final tool in agent.state.tools) tool.name,
  ];

  /// The approval gate attached to the agent. Default mode is
  /// [ApprovalMode.write] — read-only tools run freely, mutating and shell
  /// tools prompt — switchable at runtime via [setApprovalMode] (settings
  /// dialog). Services built by [AgentService.create] seed it from the
  /// persisted choice (see [ApprovalModeStore]) and write every change
  /// through; the pre-constructed-Agent path (tests) keeps the default.
  @override
  final ApprovalManager approval;

  /// The persisted approval-mode store ([AgentService.create] path only);
  /// [setApprovalMode] writes through fire-and-forget.
  final ApprovalModeStore? approvalModeStore;

  /// The current third-party skills consent ([AgentService.create] seeds it
  /// from [SkillsAccessStore], default [SkillsAccess.granted]).
  SkillsAccess skillsAccessValue;

  /// The persisted skills-access store ([AgentService.create] path only);
  /// [setSkillsAccess] writes through fire-and-forget.
  final SkillsAccessStore? skillsAccessStore;

  /// The user's per-skill on/off wishes (issue #1151 — the app twin of the
  /// CLI `skills:` entries; persisted via [SkillsTogglesStore]). Names
  /// absent from the map are default-on.
  Map<String, bool> skillToggles = const {};

  /// Generation guard for [setSkillToggle]'s async re-discovery: a newer
  /// toggle change wins over a stale suffix.
  /// Internal: shared across the agent_service facade files.
  int skillTogglesGeneration = 0;

  /// The persisted per-skill toggles store ([AgentService.create] path
  /// only); [setSkillToggle] writes through fire-and-forget.
  final SkillsTogglesStore? skillTogglesStore;

  /// The tool-availability wiring (issue #19): capability floor + gate +
  /// live config, extracted to [AgentToolAvailability]. Built in both
  /// constructors, right after the agent exists.
  late final AgentToolAvailability toolsAvailability;

  /// The persisted tools store ([AgentService.create] path only);
  /// [setToolEnabled] writes through fire-and-forget.
  final ToolsAvailabilityStore? toolsAvailabilityStore;

  /// The Office.js bridge this service runs over — null outside the
  /// Outlook add-in host (gh-2639). Stored so [clone] re-wires the
  /// outlook.* surface into the cloned session's registry: the
  /// local-clone session open builds a fresh service that must keep the
  /// pane's SAME bridge (the memoized boot instance).
  final OfficeApi? officeApi;

  /// Home directory for user-level skill roots (desktop only; null on
  /// mobile/web). Null in tests keeps discovery deterministic.
  /// Internal: shared across the agent_service facade files.
  final String? skillsHomeDir;

  /// The enabled skills discovered at boot (`create` → `withEnv`), the
  /// pin registry's source set (gh-1409). Republished onto the agent once
  /// it is constructed; consent/toggle changes re-publish over it.
  late final List<Skill> _bootOperativeSkills;

  /// UI hook rendering the approval prompt (the chat screen installs a
  /// Material dialog). `null` → prompt-policy calls are denied.
  @override
  ApprovalPrompt? approvalPromptHandler;

  /// UI hook rendering the ask tool's questions (the chat screen installs a
  /// Material bottom sheet). `null` → ask calls resolve as cancelled, the
  /// safe headless default.
  @override
  AskCallback? askHandler;

  /// UI hook rendering the `request_secret` prompt (the chat screen installs
  /// a Material bottom sheet). `null` → the request resolves as declined,
  /// the safe headless default.
  @override
  RequestSecretCallback? secretRequestHandler;
  @override
  PasswordPromptCallback? passwordPromptHandler;

  /// Jump-to-message executor installed by the scrolling chat surface
  /// (issue #102 AC5: the ✦ sheet scrolls a widget's message into view).
  @override
  void Function(String messageId)? scrollToMessageHandler;

  /// The live secrets wrapper around [env] ([AgentService.create] path);
  /// `request_secret` grants are injected here so later bash calls see them.
  /// `null` for services built around a pre-constructed [Agent] (tests) or
  /// when [env] was not wrapped — the tool still works, the value just is
  /// not injected into the shell environment.
  final SecretsExecutionEnv? secretsEnv;

  /// The user-saved keys store ([AgentService.create] path); `request_secret`
  /// grants persist here. `null` for the pre-constructed-[Agent] path — the
  /// tool still works, the value just is not persisted (the result text
  /// reflects that via [RequestSecretResult.persisted]).
  final SessionKeysStore? sessionKeys;

  /// The secret names this service injected from [sessionKeys] (the diff
  /// base for the revocation reconcile): a name REMOVED from the store is
  /// revoked from the live env, a dotenv-only or `request_secret`-granted
  /// name is never touched by a store edit.
  /// Internal: shared across the agent_service facade files.
  final Set<String> storeSecretNames = {};

  /// The custom-provider registry ([AgentService.create] path). Backs the
  /// issue #327 connection guards: reconfigure refuses a config whose
  /// model id and endpoint/auth resolve from different registry rows, and
  /// auth-error messages name the owning entry. `null` for services built
  /// around a pre-constructed [Agent] (tests) — guards stay silent.
  final ProviderRegistry? bootProviderRegistry;

  /// Per-task-role model overrides (`task_models.json`); `null` for services
  /// built around a pre-constructed [Agent] (tests). When the `smol` role
  /// carries an override, compaction uses that model instead of the main
  /// connection.
  final TaskModelsStore? taskModelsStore;

  /// The owner context-window cap (`agent.contextWindowCap`, gh-1077):
  /// resolved from the app config chain in [withEnv] (project < user),
  /// injected on the test constructor. Feeds the compaction wiring AND the
  /// loop's over-window guard (via the [Agent] constructor). Null =
  /// uncapped.
  int? contextWindowCap;

  /// Separate context-window limit for voice child sessions
  /// (`voice.contextWindowCap`; default [defaultVoiceContextWindowCap]).
  int? voiceContextWindowCap;

  /// The config-carried window of the ACTIVE connection
  /// (endpoint-reported / picker-stored / catalog, resolved by
  /// [resolveAppContextWindow] at config build) — the base the per-model
  /// override and the owner cap adjust (gh-2479 provenance input).
  int? _activeConfigWindow;

  /// The test seam for the override layer (see the [capabilityOverrides]
  /// constructor parameter).
  final ModelCapabilityOverrides? _capabilityOverrides;

  /// How many times the loop's over-window relief fired (gh-1077 AC4) —
  /// observability seam for the IT suite ("exactly ONE relief attempt").
  int overWindowReliefCountForTest = 0;

  /// The registry built in [withEnv]; `null` for services constructed
  /// around a pre-constructed [Agent] (tests), where the registry is owned
  /// by the caller.
  ToolRegistry? _toolRegistry;

  /// The `compact_expand` controller (issue #148): per-turn expand budget
  /// + the tool bound to the live session. Built in [withEnv] after the
  /// agent exists; null on the pre-constructed-agent (test) path.
  /// Internal: shared across the agent_service facade files.
  CompactExpandController? compactExpand;

  /// Subagent manager (Phase 3a): tracks spawned children for the task tool.
  SubagentManager? subagentManagerValue;

  /// Builder-owned file fabric; re-pointed to the opened session's mailbox.
  SwappableMessagingRepository? sessionFileFabric;

  /// The app agent's opt-in hub membership (issue #402); owns its own
  /// settings store and lifecycle, disposed with the service. Null until
  /// [initialize] builds it — a service disposed without initializing
  /// (tests) has nothing to tear down.
  /// Internal: shared across the agent_service facade files.
  AgentNetworkController? agentNetworkValue;

  /// The session's retained-subagent registry (null before the agent is
  /// built). The settings Agents section renders the live tree from it.
  SubagentManager? get subagentManager => subagentManagerValue;

  /// Test-only injection: the lightweight constructor (pre-built agent)
  /// never builds the messaging fabric, so widget tests that exercise
  /// subagent surfaces (badge, task list) install a bare manager here.
  @visibleForTesting
  set subagentManager(SubagentManager? manager) =>
      subagentManagerValue = manager;

  /// Task tool config (child surface set after registry is built).
  /// Internal: shared across the agent_service facade files.
  TaskToolConfig? taskConfig;

  /// Model-roles resolver over the [TaskModelsStore] (`smol` + `subagent`
  /// overrides), lazily reflecting settings edits (Phase 3d).
  ModelRolesResolver? taskRolesResolver;

  /// Memory controller (Phase 1): durable cross-session memory.
  /// Internal: shared across the agent_service facade files.
  MemoryController? memoryController;

  /// UI hook that opens a JS app for the user — the chat screen installs it
  /// and pushes the app's `JsAppView`. Setting a non-null launcher registers
  /// the `open_app` tool (see `open_app_tool.dart`); setting `null`
  /// unregisters it, the safe headless default.
  AppLauncher? get appLauncher => _appLauncher;
  AppLauncher? _appLauncher;
  set appLauncher(AppLauncher? launcher) {
    if (launcher == _appLauncher) return;
    _appLauncher = launcher;
    Future<AppPreflightOutcome?> gate(String appId) =>
        runAppPreflight(appId, env);
    final registry = _toolRegistry;
    if (registry != null) {
      if (launcher == null) {
        registry.unregister(openAppToolName);
      } else {
        registry.register(
          openAppTool(env, launcher: launcher, preflight: gate),
        );
      }
      agent.state.tools = registry.tools;
    } else {
      // Pre-constructed agent (tests): mirror the registration on the
      // advertised tool list — the tool's execute callback is self-contained.
      final tools = agent.state.tools
          .where((tool) => tool.name != openAppToolName)
          .toList();
      if (launcher != null) {
        tools.add(openAppTool(env, launcher: launcher, preflight: gate));
      }
      agent.state.tools = tools;
    }
  }

  /// The merged host secrets the agent runs with (dotenv + saved keys +
  /// `request_secret` grants) — the read surface behind the JS apps'
  /// `jsr.fa.keys.list/get` bridge. Empty for services built around a
  /// pre-constructed [Agent].
  Map<String, String> hostSecrets() =>
      secretsEnv?.secretsSnapshot() ?? const {};

  /// Persists and activates a credential the user granted through a
  /// host-rendered prompt: saved into the Keys store, injected into the
  /// running shell environment, and registered with the redactor — the
  /// post-grant half of the `request_secret` flow, reused by the JS apps'
  /// `jsr.fa.keys.request` bridge (the app view renders the same prompt
  /// sheet itself).
  Future<RequestSecretResult> acceptSecretGrant(
    RequestSecretResult result,
  ) async {
    // Services built around a pre-constructed Agent (tests) may have none of
    // these; the grant still applies for the caller, it just is not
    // persisted or injected — [RequestSecretResult.persisted] reflects that.
    await sessionKeys?.set(result.name, result.value);
    secretsEnv?.addSecrets({result.name: result.value});
    registerRedactionSecret(result.name, result.value);
    return RequestSecretResult(
      name: result.name,
      value: result.value,
      persisted: sessionKeys != null,
    );
  }

  /// Exposes the agent's registered tools to tests (ask-tool wiring checks).
  @visibleForTesting
  List<Tool> get toolsForTest => agent.state.tools;

  /// Exposes the live system prompt to tests (memory-section checks).
  @visibleForTesting
  String get systemPromptForTest => agent.state.systemPrompt;

  /// Exposes the live secrets env to tests (`request_secret` grant checks).
  @visibleForTesting
  SecretsExecutionEnv? get secretsEnvForTest => secretsEnv;

  /// Exposes the redactor to tests (runtime secret registration checks).
  @visibleForTesting
  SecretRedactor? get redactorForTest => redactor;

  /// Switches the approval mode (settings dialog's mode selector) and
  /// persists the choice when a store is wired (fire-and-forget — the UI
  /// never blocks on the write).
  @override
  void setApprovalMode(ApprovalMode mode) {
    if (approval.mode == mode) return;
    approval.mode = mode;
    notifyListeners();
    final store = approvalModeStore;
    if (store != null) unawaited(store.save(mode));
  }

  /// The current consent for third-party skill discovery (`.claude`,
  /// `.github/skills`, `.codex`). Default: [SkillsAccess.granted].
  SkillsAccess get skillsAccess => skillsAccessValue;

  /// Switches the third-party skills consent (the settings "Skills access"
  /// section, the boot dialog), persists it when a
  /// store is wired (fire-and-forget), then re-discovers skills under the
  /// new consent and recomposes the system prompt — like
  /// [refreshMemorySection], no [reconfigure] needed. Services built from
  /// a pre-constructed [Agent] (tests) have no config: they record the
  /// choice but skip the re-discovery.
  Future<void> setSkillsAccess(SkillsAccess access) async {
    if (access == skillsAccessValue) return;
    skillsAccessValue = access;
    notifyListeners();
    final store = skillsAccessStore;
    if (store != null) unawaited(store.save(access));
    final config = this.config;
    if (config == null) return;
    final (suffix, enabled) = await discoverPromptSuffix(
      env,
      access,
      homeDir: skillsHomeDir ?? desktopHomeDir(),
    );
    // A newer choice made while discovery ran wins — don't clobber it.
    if (access != skillsAccessValue) return;
    promptSuffix = suffix;
    // gh-1409: republish the operative-pin source set (derived state, P2).
    agent.operativeSkills = enabled;
    agent.state.systemPrompt = composeSystemPrompt(config);
  }

  /// The user's per-tool availability choices (the app twin of the CLI
  /// `tools:` section; persisted via [ToolsAvailabilityStore]).
  ToolsConfig get toolsConfig => toolsAvailability.config;

  /// The availability decision per known tool id (capabilities + config).
  Map<String, ResolvedToolAvailability> get toolAvailability =>
      toolsAvailability.availability;

  /// Switches one tool's availability (the settings Tools section): the
  /// helper re-applies the resolution to the live registry (tool list and
  /// prompt update without a restart; an absent capability stays off),
  /// then this persists the choice when a store is wired (fire-and-forget).
  Future<void> setToolEnabled(String id, bool enabled) async {
    if (!toolsAvailability.setEnabled(id, enabled)) return;
    notifyListeners();
    final store = toolsAvailabilityStore;
    if (store != null) unawaited(store.save(toolsAvailability.config));
  }

  /// Internal: shared across the agent_service facade files.
  late final Agent agent;

  /// Persisted scheduled messages (`schedule_message` tool): delivered as
  /// idle mail by a timer; survives restarts (JSON under the messages
  /// root). Started best-effort after the service wires up.
  /// Internal: shared across the agent_service facade files.
  late final ScheduledMessageQueue scheduledMessages;

  /// The receipt trail behind [scheduledMessages] — and, since the
  /// review round, the app host's wake path (gh-1180 AC4): refused wake
  /// attempts are receipted here too, so a post-mortem on the app host
  /// can tell "timer never fired" from "wake refused" (a silent,
  /// unreceipted drop was the ticket's blind-window shape on the second
  /// host). The trail is the app's surfacing for a refusal: the only
  /// user-visible channels (the [error] banner, the Live Activity
  /// failure state) would misreport a healthy-but-held gate as a failed
  /// run. Test seam below.
  /// Internal: shared across the agent_service facade files.
  late final ScheduledReceiptLog scheduledReceipts;

  /// Response deadline for one agent run; 10 minutes for the on-device
  /// providers (their first run compiles WebGPU shaders and streams
  /// multi-GB weights), 90 s otherwise.
  /// Reassigned by [reconfigure] when the backend kind changes.
  late Duration responseTimeout;

  /// gh-1952 review: the record-write mask over every appended message —
  /// tool-call arguments carry masked secrets, never raw bytes (the live
  /// message and the provider context stay untouched). The pipeline
  /// resolves at CALL time: it is built after the boot config loads
  /// (`_reloadRedactionPipeline`), so sessions created before the
  /// pipeline exists still mask once it appears.
  Message Function(Message message) get _persistTransform => (message) {
    final pipeline = redactionPipeline;
    return pipeline == null ? message : persistRedactMessage(pipeline, message);
  };

  /// Assigned in the constructor bodies (the persist-transform closure
  /// needs `this`), see [_persistTransform].
  late final JsonlSessionRepo repo;
  final String sessionsRoot;

  /// Provider adapter kind of the active backend (`openai-completions`,
  /// `webllm`, ...). Updated by [reconfigure].
  @override
  String get providerKind => providerKindValue;

  /// Internal: shared across the agent_service facade files.
  late String providerKindValue;

  /// Base URL of the active backend, tracked alongside [providerKindValue] and
  /// updated by [reconfigure]; empty for the on-device providers. The
  /// settings Media models section uses it as the editor's
  /// placeholder/default.
  @override
  String get activeBaseUrl => activeBaseUrlValue;

  /// API key resolved into the active backend by [reconfigure] (test-only:
  /// no production reader — the key never surfaces in the UI). Exposes the
  /// preset-apply seam so widget tests can pin the bridged-key wiring.
  String get activeApiKeyForTest => activeApiKey;

  /// Model id of the active backend, read live from the agent's model state;
  /// the settings Task models section uses it as the editor's placeholder.
  String get agentModelId => agent.state.model.id;

  /// The ACTIVE model — its resolved window and caps ride on it (gh-2479
  /// provenance source); the context-window settings section summarizes
  /// against it.
  Model get agentModel => agent.state.model;

  /// The ACTIVE model's context window resolved through the chain
  /// (gh-2479): a `models.overrides` pin wins over the config-carried
  /// value (endpoint-reported / picker-stored / catalog), then the owner
  /// cap replaces the number LAST (#729 semantics). No pin keeps
  /// [AgentConfig.toModel]'s model byte-identical.
  Model _resolveWindowModel(AgentConfig config) {
    final model = config.toModel();
    _activeConfigWindow = config.contextWindow;
    final pinned = modelCapabilityOverrides
        ?.lookup(config.providerKind, config.modelId)
        ?.contextWindow;
    if (pinned == null) return model;
    return model.copyWith(
      contextWindow: effectiveContextWindow(pinned, contextWindowCap),
    );
  }

  /// The ACTIVE model's context-window provenance (gh-2479): the
  /// effective (cap-applied) window, the layer it came from, the pre-cap
  /// value and the owner cap. The resolution rides the SDK resolver
  /// ([resolveModelCapabilities]) — the same precedence the request
  /// build and the compaction math use, never a re-derived copy. Null
  /// when no connection has been resolved yet.
  WindowSourceUncappedCap? get modelContextWindow {
    final base = _activeConfigWindow;
    if (base == null) return null;
    final model = agent.state.model;
    final spec = catalogProvider(model.provider);
    // The endpoint layer contributes only when the carried value carries
    // NEW information: equal to the spec default (or the documented
    // fallback when no spec resolves) it stays on the layer that named it.
    // The resolver's `remoteCatalog` rung is deliberately left unfed
    // here: this app never merges `RemoteCatalogEnrichment` windows into
    // `AgentConfig.contextWindow` (the picker's `EndpointModelsController`
    // fetch reads the endpoint's `/v1/models` report directly — ain
    // included, normalized per family since gh-246), so every value this
    // getter sees is endpoint/preset-shaped and "endpoint report" is the
    // honest caption. Passing catalog values without that merge would
    // fabricate provenance, not fix it; the rung stays resolver API for
    // hosts that merge the catalog.
    final namedByFallback = spec == null && base == fallbackContextWindow;
    final endpoint = (base == spec?.contextWindow || namedByFallback)
        ? null
        : base;
    final caps = resolveModelCapabilities(
      provider: model.provider,
      modelId: model.id,
      override: modelCapabilityOverrides?.lookup(model.provider, model.id),
      endpointContextWindow: endpoint,
      spec: spec,
      api: spec?.api,
      reasoning: spec?.reasoning ?? true,
      contextWindowCap: contextWindowCap,
    );
    return (
      window: caps.contextWindow,
      source: caps.contextWindowSource,
      uncapped: caps.contextWindowUncapped ?? base,
      cap: contextWindowCap,
    );
  }

  /// Applies the owner cap live (gh-2479): the compaction wiring re-reads
  /// the field on the next build and the loop's over-window guard picks
  /// the new cap up on the next run ([Agent.contextWindowCap] is a
  /// late-wirable knob). The caller persists the value through
  /// [writeAppContextWindowCap] first — this seam is the in-memory apply.
  void applyContextWindowCap(int? cap) {
    contextWindowCap = cap;
    agent.contextWindowCap = cap;
    notify();
  }

  /// Re-applies the per-model override layer after a config write
  /// (gh-2479): reinstalls the process-wide layer from the user config
  /// and rebuilds the ACTIVE model's window when its identity is the
  /// edited one — the same reload-after-write semantics as the CLI's
  /// model-caps flow (last writer wins; no stale resolved capabilities).
  /// [layer] overrides the re-read (tests inject the persisted layer; the
  /// production caller omits it — the fresh config read wins).
  void applyModelWindowOverride(
    String provider,
    String modelId, {
    ModelCapabilityOverrides? layer,
  }) {
    modelCapabilityOverrides =
        layer ?? _capabilityOverrides ?? loadAppCapabilityOverrides();
    final model = agent.state.model;
    final pinned = modelCapabilityOverrides
        ?.lookup(provider, modelId)
        ?.contextWindow;
    if (model.provider == provider && model.id == modelId) {
      final base = pinned ?? _activeConfigWindow ?? model.contextWindow;
      final window = effectiveContextWindow(base, contextWindowCap);
      if (window != model.contextWindow) {
        agent.state.model = model.copyWith(contextWindow: window);
      }
    }
    notify();
  }

  /// Reads the last [tail] messages of subagent [id]'s session as
  /// `(role, text)` pairs (settings Agents section → observe). Empty when
  /// the child session is unavailable or the id is unknown.
  Future<List<StringStringPair>> observeSubagent(
    String id, {
    int tail = 20,
  }) async {
    final handle = subagentManagerValue?[id];
    if (handle == null) return const [];
    try {
      return await _observeSubagentSessionTail(handle, tail);
    } on Object {
      return const [];
    }
  }

  /// The try-body of [observeSubagent]: verify the child session file
  /// still exists, open it, and return its tail pairs. Throws on any
  /// backend failure — the caller degrades to empty.
  Future<List<StringStringPair>> _observeSubagentSessionTail(
    SubagentHandle handle,
    int tail,
  ) async {
    final exists = await env.fileInfo(handle.sessionId);
    if (exists.valueOrNull == null) return const [];
    final session = await repo.open(subagentSessionMetadata(handle));
    return tailMessagePairs(await session.buildContextMessages(), tail);
  }

  /// Sends a follow-up message to subagent [id] (settings Agents section →
  /// send): appends to the child session and marks it resumed. Falls back to
  /// the sibling pending-queue when the session is unavailable.
  Future<void> sendToSubagent(String id, String message) async {
    final handle = subagentManagerValue?[id];
    if (handle == null) {
      throw StateError('no subagent "$id"');
    }
    ensureSendableSubagent(handle, id);
    try {
      final session = await repo.open(subagentSessionMetadata(handle));
      await session.appendMessage(UserMessage.text(message));
    } on Object {
      // Fall back to the sibling pending queue when the session is gone.
      await subagentManagerValue!.enqueueMessage(
        id,
        SubagentMessage(
          fromId: 'parent',
          text: message,
          sentAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
      return;
    }
    await subagentManagerValue!.update(id, status: SubagentStatus.running);
  }

  /// A follow-up message needs a live-or-idle child; failed/aborted
  /// children have no session to append to.
  static void ensureSendableSubagent(SubagentHandle handle, String id) {
    if (handle.status == SubagentStatus.failed ||
        handle.status == SubagentStatus.aborted) {
      throw StateError('cannot send to ${handle.status.name} subagent "$id"');
    }
  }

  /// The last [tail] messages as `(role, text)` pairs — the observe
  /// payload. Public for tests.
  static List<StringStringPair> tailMessagePairs(
    List<Message> messages,
    int tail,
  ) {
    final last = messages.length > tail
        ? messages.sublist(messages.length - tail)
        : messages;
    return [
      for (final message in last) (message.role, _previewMessageText(message)),
    ];
  }

  static String _previewMessageText(Message message) {
    final Object raw = switch (message) {
      UserMessage(:final content) => content,
      AssistantMessage(:final content) =>
        content.whereType<TextContent>().map((b) => b.text).join('\n'),
      _ => '',
    };
    return raw is String ? raw.trim() : '$raw';
  }

  /// Fa does not track provider ids in the connection — the provider UI
  /// falls back to base-URL matching for the "current" mark.
  @override
  String? get activeProviderId => null;

  /// Base URL and API key of the active backend, tracked alongside
  /// [providerKindValue] so the media gateway's fallback follows [reconfigure].
  late String activeBaseUrlValue;

  /// Internal: shared across the agent_service facade files.
  late String activeApiKey;

  /// Resolver for named secrets (media slot `apiKeyName` references);
  /// `AgentService.create` wires it to the `.env` secrets store, the
  /// saved-keys store, and the provider registry's session keys.
  final MediaKeyResolver? resolveSecretName;

  /// Shared media-slot store. Listening to the SAME instance as Settings
  /// makes inspect_image's capability follow slot edits immediately; null
  /// keeps MediaGateway's load-per-call behavior for lightweight hosts.
  final MediaModelsStore? mediaModelsStore;

  /// Decorated builder env for late media tools (base → sandbox/session
  /// layers), plus the token-free live inspect tool and sync race guard.
  ExecutionEnv? coreToolEnvValue;
  AgentTool? inspectImageToolValue;
  int inspectImageToolGeneration = 0;

  /// Media generation gateway shared by the `generate_image` / `speak` /
  /// `generate_music` / `generate_video` tools and exposed for the
  /// `jsr.fa.media.*` bridge.
  /// `null` for services constructed around a pre-constructed [Agent]
  /// (tests).
  MediaGateway? get mediaGateway => mediaGatewayValue;

  /// Internal: shared across the agent_service facade files.
  MediaGateway? mediaGatewayValue;

  /// Video reader behind the `read_video` tool, exposed for the
  /// `jsr.fa.media.readVideo` bridge. `null` for services constructed
  /// around a pre-constructed [Agent] (tests).
  VideoReader? get videoReader => videoReaderValue;

  /// Internal: shared across the agent_service facade files.
  VideoReader? videoReaderValue;

  /// Derives the ASR transcriber for jsr bridges (the media_models.json
  /// `transcription` slot, falling back to the active provider); null when
  /// no ASR-capable (OpenAI-compatible) endpoint is configured — the bridge
  /// then answers with an actionable error. Shared by the app view and the
  /// dynamic-message widgets (issue #102 AC6).
  Future<AsrTranscriber?> resolveAsrTranscriber() async {
    final gateway = mediaGatewayValue;
    if (gateway != null) return whisperTranscriberForGateway(gateway);
    final config = this.config;
    return whisperTranscriberFor(
      providerKind: providerKindValue,
      baseUrl: config?.baseUrl ?? '',
      apiKey: config?.apiKey ?? '',
    );
  }

  /// Model id of the active backend (shorthand for the agent's current
  /// model; updated by [reconfigure]).
  @override
  String get modelId => agent.state.model.id;

  /// Redactor captured at construction so [reconfigure] can rebuild the
  /// system prompt's secret-name hint.
  SecretRedactor? redactor;

  /// The layered redaction pipeline (issue #24), default config; built
  /// lazily on first attach from the redactor's registered values.
  RedactionPipeline? redactionPipeline;

  /// The yaml `redact:` section (AC4); null = the mask-mode default.
  /// Internal: shared across the agent_service facade files.
  RedactionConfig? yamlRedactConfig;

  /// The `compaction:` tuning keys of the booted config (GOAL #2394);
  /// [compactionTuningOverride] wins (tests).
  CompactionTuning? appCompactionTuning;

  /// Test seam for the `compaction:` tuning keys (GOAL #2394): set
  /// before [initialize]; null in production.
  CompactionTuning? compactionTuningOverride;

  /// Boot secrets snapshot ([attachRedactor]): the live re-enable seed.
  /// Internal: shared across the agent_service facade files.
  Map<String, String> bootSecrets = const {};

  /// Rendered skills + project-context sections appended to the composed
  /// system prompt (discovered in [AgentService.create]; re-discovered by
  /// [setSkillsAccess] when the third-party consent changes).
  /// Internal: shared across the agent_service facade files.
  String promptSuffix;

  /// The cached `<memory>` prompt section (durable facts from past
  /// sessions), refreshed asynchronously after create and on every
  /// `memory_add` — the prompt composition itself stays synchronous.
  /// Internal: shared across the agent_service facade files.
  String memorySection = '';

  /// Recomposes the system prompt after the project-folder mount changes
  /// (the file browser's open/unmount flow).
  void refreshProjectMountPrompt() {
    final config = this.config;
    if (config != null) {
      agent.state.systemPrompt = composeSystemPrompt(config);
    }
  }

  /// The config this service was created with, kept so a new session can be
  /// cloned from it (see [clone]). `null` when the service was built from a
  /// pre-constructed [Agent] (tests).
  AgentConfig? get configForClone => config;

  /// New-session support for services whose session does NOT live in this
  /// process (the relay's session is owned by the extension SW; cloning a
  /// local config is impossible there). When non-null, the UI's
  /// new-session flow calls this instead of manager.createSession(clone).
  Future<void> Function()? get newSessionAction => null;

  /// Open-past-session for relayed services (`null` locally): the UI asks
  /// the SW to restore the archive; the attach trio rebuilds the view.
  Future<void> Function(String sessionId)? get openSessionAction => null;

  /// The relayed session id currently attached to (the manager's entry
  /// key can lag it). `null` on local services.
  String? get liveSessionId => null;

  /// Internal: shared across the agent_service facade files.
  final AgentConfig? config;

  /// The execution environment the agent's tools (and session storage) run
  /// against. Exposed so UI affordances — the file browser — show the exact
  /// filesystem the agent works in. Typed as the [ExecutionEnv] abstraction,
  /// never a concrete env, so alternative backends (in-memory web FS, cloud
  /// drives) drop in without UI changes.
  final ExecutionEnv env;
  @override
  ExecutionEnv get sandboxEnv => env;
  @override
  final List<FahChatMessage> messages = [];

  /// Internal transcript-delivery state, kept outside this God library.
  final deltaController = AgentServiceDeltaController();
  @override
  int get revision => deltaController.revision;
  @override
  Stream<FaChatDelta> get deltas => deltaController.deltas;

  /// User messages typed while the agent is still streaming. They are queued
  /// via [Agent.steer] and injected at the next turn boundary; the UI shows
  /// them above the composer as "pending" until the run picks them up.
  @override
  final List<String> pendingSteerTexts = [];

  /// Tracks [TurnStartEvent]s within the current run so pending steering
  /// messages can be cleared right when a continuation turn begins.
  int turnStartCount = 0;

  /// True while a run is streaming. Flipping it also manages the iOS
  /// extended-background-execution task (see [BackgroundExecution]) and the
  /// Live Activity (see [LiveActivity]): a run asks the OS for extra time
  /// and shows its status on the Dynamic Island / lock screen when the app
  /// is backgrounded mid-stream.
  @override
  bool get isStreaming => isStreamingValue;
  set isStreaming(bool value) {
    if (value == isStreamingValue) return;
    isStreamingValue = value;
    if (value) {
      // A new run supersedes the previous run's pending Live Activity end.
      liveActivityEndTimer?.cancel();
      liveActivityEndTimer = null;
      unawaited(beginBackgroundTask());
      // Keep the screen awake for the whole run — the OS must not lock the
      // phone mid-stream.
      unawaited(BackgroundExecution.setScreenAwake(true));
      // Per-run sleep prevention (#326): the default hold acquires with
      // the run going in flight (the session-held opt-in acquired at
      // session open instead); fire-and-forget, never delays the turn.
      powerAssertion?.onRunStarted();
      unawaited(
        LiveActivity.start(
          sessionTitle: 'Fa agent run',
          statusText: liveActivityStatusText(),
        ),
      );
    } else {
      unawaited(BackgroundExecution.setScreenAwake(false));
      // The run settled: drop the per-run sleep assertion so an idle
      // agent lets the machine sleep (#326). Idempotent/no-op for the
      // session-held mode's controller policy.
      unawaited(powerAssertion?.onRunSettled());
      final id = backgroundTaskId;
      backgroundTaskId = null;
      unawaited(BackgroundExecution.end(id));
      unawaited(finishLiveActivity());
    }
  }

  /// Internal: shared across the agent_service facade files.
  bool isStreamingValue = false;

  /// Internal: shared across the agent_service facade files.
  int? backgroundTaskId;

  /// Internal: shared across the agent_service facade files.
  Timer? liveActivityEndTimer;

  /// Whether a compaction run is in flight (gh-2554 AC4): the gate flag
  /// the prompt path already queues behind. Notified on entry/exit by the
  /// compaction paths so the status row appears/disappears the frame the
  /// run state flips.
  @override
  bool get isCompacting => handOverTrigger.gate.isCompacting;

  /// The browsable-history resolver (gh-2554 AC3): see
  /// [expandCompactionRangeResolver] in the history part.
  @override
  Future<List<FaChatMessage>?> Function(FaChatExpandControl control)?
  get expandCompactionRange => expandCompactionRangeResolver;

  /// The revealed history rows per expand control (gh-2554 AC3), keyed
  /// by the control's stable payload. Re-spliced on every transcript
  /// rebuild so paging or a compaction never silently un-reveals what
  /// the user opened — the underlying records live in the session file.
  final Map<String, List<FaChatMessage>> revealedHistoryRows = {};

  /// True under `flutter test` (binding class name; web-safe). False when
  /// no binding exists (plain dart tests — there the real event loop just
  /// runs the end timer out).
  static bool get inWidgetTest {
    try {
      return WidgetsBinding.instance.runtimeType.toString().contains(
        'TestWidgetsFlutterBinding',
      );
    } on Object {
      return false;
    }
  }

  @override
  String? error;

  /// The agent's operative-skill source set (gh-1409): published at boot
  /// from `create`'s discovery and re-published on consent/toggle
  /// changes — visible so the boot-publication regression test can assert
  /// the app host is not silently inert (review round 2, BLOCKING).
  @visibleForTesting
  List<Skill> get operativeSkills => agent.operativeSkills;

  /// Builtin tools whose completion may mean the sandbox filesystem changed
  /// (the actual tool names in `builtinTools`: `write`, `edit`, `bash`).
  /// `bash` is included because a shell command can touch arbitrary files;
  /// failed results still bump — a partially-run command may have mutated
  /// files before failing.
  static const kMutatingToolNames = {'write', 'edit', 'bash'};

  /// Filesystem revision: bumped whenever a mutating tool
  /// ([kMutatingToolNames]) finishes, so UI watching the sandbox (the file
  /// browser) can auto-refresh instead of polling. Listeners must tolerate
  /// false positives — a bump does not prove a specific file changed.
  final ValueNotifier<int> fsRevision = ValueNotifier<int>(0);

  /// Fires when the OPEN session's JSONL changed from OUTSIDE this
  /// service (a running `fa` CLI appending to the same session): the
  /// transcript view reloads and shows the new rows. Not the same as
  /// [fsRevision] (sandbox files touched by OUR tools).
  final ValueNotifier<int> externalSessionRevision = ValueNotifier<int>(0);

  /// The external-append watcher (poll: the env abstraction has no file
  /// events). Null while idle or on platforms without file info. Disabled
  /// in widget tests (a pending periodic timer fails the test binding).
  Timer? sessionWatchTimer;

  /// Internal: shared across the agent_service facade files.
  int sessionWatchBytes = -1;

  /// Last observed mtime: a same-size repair/rewrite is still a session
  /// change and must reproject just like an append.
  /// Internal: shared across the agent_service facade files.
  int sessionWatchMtimeMs = -1;

  /// Internal: shared across the agent_service facade files.
  final bool watchExternalSessions;

  /// Test-only escape hatch: on macOS dev machines [listSessions] merges the
  /// shared App Group / `~/.fah/sessions` roots (host sessions leak into
  /// hermetic tests); tests pass `includeSharedSessionRoots: false`.
  final bool includeSharedSessionRoots;

  /// The windowed storage when the open session was opened windowed
  /// (issue #135); null for full-open sessions — no paging surface.
  WindowedSessionStorage? get _windowed {
    final storage = session?.getStorage();
    return storage is WindowedSessionStorage ? storage : null;
  }

  /// Transcript records sitting above the loaded window
  /// ([FaChatService.historyAboveCount]): `null` until an explicit
  /// history action requests the count (or right after a jump), `0` once
  /// the whole transcript is loaded, `N` — what the "Load earlier"
  /// banner shows. A full-open session has no pages above anything —
  /// it reports the contract's complete-transcript `0`, so the banner
  /// never renders on it (issue #974: the first-message sticker). Ordinary
  /// paging deliberately leaves an unknown count unknown until the edge;
  /// [loadHistoryCount] is the explicit whole-file scan.
  @override
  int? get historyAboveCount => _windowed == null ? 0 : historyAboveCountValue;

  /// Internal: shared across the agent_service facade files.
  int? historyAboveCountValue;

  /// Hidden-range drill-in (issue #385 F4): resolves a compacted row's
  /// covered records straight from the session file via the windowed
  /// chunk reader — bounded previews, missing ids render as explicit
  /// "not captured" placeholders. Full-open sessions have no hidden
  /// range, so they expose no resolver (the tab stays hidden).
  @override
  Future<List<TrajectoryHiddenRecordPreview>> Function(
    TrajectoryCompactedRecord record,
  )?
  get resolveHiddenRecords {
    final reader = _windowed?.reader;
    if (reader == null) return null;
    return (record) => hiddenRecordsResolver(reader, record);
  }

  /// Internal: shared across the agent_service facade files.
  bool loadingHistory = false;

  /// Whether a history page ([FaChatService.loadOlderHistory] or
  /// [loadNewerHistory]) is in flight — the banners' spinner state.
  @override
  bool get historyLoading => loadingHistory;

  /// The exact total record count once the on-demand count landed —
  /// the N of the terminal "Beginning of session (1 of N)" banner
  /// (issue #135 E6); `null` until then and for full-open sessions.
  @override
  int? get historyTotalCount => _windowed?.cachedTotalRecords;

  /// Transcript records BELOW the loaded window (deep paging evicted
  /// the newest side): what the "Load newer" banner shows. `0` for
  /// full-open sessions and at the live tail.
  @override
  bool get historyHasNewer => _windowed?.hasNewer ?? false;

  /// Transcript records below the loaded window; `null` while unknown
  /// (the UI keys banner visibility on [historyHasNewer]).
  @override
  int? get historyBelowCount => _windowed?.countBelow;

  /// The last history-page failure, shown by the history banner
  /// ([FaChatService.historyLoadError]); cleared by a successful retry.
  /// Kept separate from [error] so a failed history page never touches
  /// the live transcript's error line.
  @override
  String? get historyLoadError => historyLoadErrorValue;

  /// Internal: shared across the agent_service facade files.
  String? historyLoadErrorValue;

  /// The VIEW branch (issue #135 round 2): every loaded branch record,
  /// root-first — what the transcript renders. Paging in either
  /// direction only grows/sets this list; the provider context
  /// ([agent.state.messages]) is NEVER touched by paging (windowing
  /// is a view concern, not a context concern). `null` for full-open
  /// sessions (rows come straight from the loaded context).
  List<SessionRecord>? viewBranch;

  /// Pages one chunk of records above the window into the transcript
  /// ([FaChatService.loadOlderHistory]). Re-entrant requests are ignored,
  /// as is any request mid-run. No exact whole-file count is required.
  @override
  Future<void> loadOlderHistory() async {
    if (loadingHistory || isStreaming) return;
    final windowed = _windowed;
    if (windowed == null) return;
    final gen = loadGeneration;
    loadingHistory = true;
    notify();
    try {
      final joined = await windowed.loadOlder();
      if (gen != loadGeneration) return;
      if (joined.isNotEmpty) {
        await syncViewToWindow(windowed);
        await applyViewBranch();
      }
      await refreshHistoryAboveAfterWindowMove(windowed, gen);
      if (gen != loadGeneration) return;
      if (historyLoadErrorValue != null) {
        historyLoadErrorValue = null;
        notify();
      }
    } on Object catch (e) {
      historyLoadErrorValue = e is StateError ? e.message : e.toString();
      notify();
    } finally {
      loadingHistory = false;
      notify();
    }
  }

  /// Pages the transcript back to the live tail
  /// ([FaChatService.loadNewerHistory]) — the page-down path after deep
  /// paging slid the newest side out. NEVER gated on [isStreaming]: the
  /// page-down is a VIEW operation, and mid-run is exactly when the banner
  /// must work — the run keeps appending below a deep-paged window while
  /// the tap was a no-op (issue #1159). One bounded tail read re-centers
  /// the window (jump-to-tail, no chunk crawl); the only guards are a
  /// concurrent page load and a stale load generation.
  @override
  Future<void> loadNewerHistory() async {
    final windowed = _windowed;
    if (loadingHistory || windowed == null || !windowed.hasNewer) return;
    final gen = loadGeneration;
    loadingHistory = true;
    notify();
    try {
      await jumpNewerHistory(windowed, gen);
    } finally {
      loadingHistory = false;
      notify();
    }
  }

  /// Jump-to-message (issue #135 AC6, [FaChatService.jumpToMessage]): a
  /// record id seeks by byte offset through the storage's sparse offset map,
  /// a positional `msg-<index>` pages older history in until the row loads,
  /// and a loaded row id (`chat-<n>` from the delta publisher) is a row jump.
  @override
  Future<bool> jumpToMessage(String messageId) async {
    final windowed = _windowed;
    if (windowed == null) return jumpLoadedTranscript(messageId);
    if (!messageId.startsWith('msg-')) {
      return jumpRecordOrRow(windowed, messageId);
    }
    return jumpPositional(windowed, messageId);
  }

  /// Internal: shared across the agent_service facade files.
  Session? session;

  /// A live owner elsewhere drives this same ordinary chat. The normal
  /// transcript loader/watch remains the only message projection; sends
  /// go to that owner's inbox and never start a local writer.
  SessionInputChannel? runningAgentInput;
  SessionLease? runningAgentOwner;
  Future<void> Function(SessionMetadata)? onSessionMaterialised;
  bool get isRunningAgentAttached => runningAgentInput != null;
  void attachToRunningAgent({
    required SessionInputChannel input,
    required SessionLease owner,
  }) {
    runningAgentInput = input;
    runningAgentOwner = owner;
    // Only the writer consumes its inbox. A second client forwards input
    // and follows JSONL; it must never wake on, register, or drain mail.
    inboxWatchTimer?.cancel();
    inboxWatchTimer = null;
  }

  /// Internal: shared across the agent_service facade files.
  String? sessionId;

  /// Internal: shared across the agent_service facade files.
  String? sessionFile;

  /// Internal: shared across the agent_service facade files.
  int persistedCount = 0;

  /// GOAL #2394 (D8/D9): the post-run soft trigger's hysteresis and
  /// the `compacting` gate — the per-run compaction wiring sets the turn
  /// window, the send path counts the turns and waits on the gate.
  final handOverTrigger = HandOverTriggerState();

  /// Monotonic load-generation counter (issue #199 AC5/E3): bumped by
  /// every path that swaps or clears the session ([loadSession], [reset],
  /// [initialize], [deleteSession]); page loads, external refreshes, and
  /// ledger folds capture it and bail when it moved — stale work must
  /// never land in the new session's state.
  int loadGeneration = 0;

  /// Outbound-request capture records (issue #385: unseen prompt/manifest
  /// blobs, wire dumps, then the request summary) buffered by
  /// [AgentServiceEvents._persistModelRequest] until the next persist pass.
  /// Internal: shared across the agent_service facade files.
  final List<({String customType, Map<String, dynamic> data})>
  pendingRequestRecords = [];

  /// Live product/user capture gate shared with Settings and chat chrome.
  TrajectorySettingsStore? _trajectorySettingsStore;
  bool _trajectoryEnabled;
  bool get trajectoryEnabled => _trajectoryEnabled;
  TrajectorySettingsStore? get trajectorySettingsStore =>
      _trajectorySettingsStore;

  /// Attaches the app-wide preference. Services created by the boot factories
  /// attach at construction; clones inherit the same store.
  void attachTrajectorySettingsStore(TrajectorySettingsStore store) {
    if (identical(_trajectorySettingsStore, store)) return;
    _trajectorySettingsStore?.removeListener(_onTrajectorySettingsChanged);
    _trajectorySettingsStore = store;
    store.addListener(_onTrajectorySettingsChanged);
    _applyTrajectoryEnabled(store.enabled);
  }

  void detachTrajectorySettingsStore() {
    _trajectorySettingsStore?.removeListener(_onTrajectorySettingsChanged);
    _trajectorySettingsStore = null;
  }

  void _onTrajectorySettingsChanged() {
    final store = _trajectorySettingsStore;
    if (store != null) _applyTrajectoryEnabled(store.enabled);
  }

  void _applyTrajectoryEnabled(bool enabled) {
    if (_trajectoryEnabled == enabled) return;
    _trajectoryEnabled = enabled;
    if (enabled) {
      // Rebuild from retained session records; enabling never fabricates or
      // deletes data. Disabling drops only buffered/in-memory capture state.
      unawaited(rebuildTrajectory());
    } else {
      pendingRequestRecords.clear();
      trajectoryFeed.reset();
    }
    notify();
  }

  /// Per-session blob persister (dedup sets); recreated when the session
  /// changes. Redaction uses the service's active pipeline — each wire
  /// dump is redacted under the config active at capture time (E1).
  /// Internal: shared across the agent_service facade files.
  TrajectoryBlobPersister? trajectoryBlobPersister;

  /// Internal: shared across the agent_service facade files.
  Session? trajectoryBlobPersisterSession;

  /// gh-1745 request-blob store (the session's spill dir + rotation
  /// policy); built lazily on the first spilled capture. The service's
  /// env resolves `.fah/trajectories/<sid>/requests/` next to the same
  /// project `.fah` the session lives in.
  /// Internal: shared across the agent_service facade files.
  TrajectoryRequestBlobStore? requestBlobStore;

  /// gh-1745 spill policy (ctor seams — the app host carries the CLI's
  /// `trajectory.requestBlobs` config with the same defaults).
  final bool trajectoryRequestBlobs;
  final int trajectoryRequestBlobMaxMb;
  final int trajectoryRequestBlobTtlDays;

  /// The per-session blob-dir byte budget ([TrajectorySection]
  /// `.requestBlobMaxBytes` shape — the canonical MB→bytes derivation,
  /// consumed by the store instead of a call-site shift).
  int get trajectoryRequestBlobMaxBytes => trajectoryRequestBlobMaxMb << 20;

  /// The producer behind [trajectory]: rebuilt from the active branch on
  /// session open/switch, mirrored live from agent events, and fed the
  /// finalized records on every persist.
  final TrajectoryServiceFeed trajectoryFeed = TrajectoryServiceFeed();

  /// Internal: shared across the agent_service facade files.
  FahChatMessage? currentAssistantMessage;

  /// Internal: shared across the agent_service facade files.
  FahChatMessage? currentThinkingMessage;

  /// gh-2472: the streaming echo-hygiene filter — the model-facing `m<N>`
  /// record tags a reply echoes are classified at LINE boundaries and
  /// never accumulate into the live chat bubble, even when the tag's
  /// bytes split across deltas. Flushed at message finalize.
  final RecordTagEchoStreamFilter recordTagEcho = RecordTagEchoStreamFilter();

  /// Id of the session new messages persist to (`null` until [initialize]).
  String? get currentSessionId => sessionId;

  /// The runtime cwd of the OPEN session. Stock Fa uses its on-disk metadata;
  /// a shared-workspace product uses the current mount-aware env root instead.
  /// Null until a session materializes.
  String? get currentSessionCwd => sessionCwd;

  /// Internal: shared across the agent_service facade files.
  String? sessionCwd;

  /// Ownership hook installed by the session manager: called before a local
  /// prompt when this tab may not hold the drive lease (released after the
  /// previous turn ended). Returning false means another owner drives the
  /// session and [runningAgentInput] has been armed to forward the input.
  FutureOr<bool> Function()? ensureWriteOwnership;
  FutureOr<bool> _confirmWriterForSend() {
    final ensure = ensureWriteOwnership;
    if (ensure == null) {
      debugPrint('[fah][send] no ownership hook wired — local writer');
      return true;
    }
    final result = ensure();
    if (result is bool) {
      _recordOwnershipResult(result);
      return result;
    }
    return result.then((ok) {
      _recordOwnershipResult(ok);
      return ok;
    });
  }

  void _recordOwnershipResult(bool ok) {
    debugPrint(
      '[fah][send] ensure ownership -> writer=$ok '
      'runningAgentInput=${runningAgentInput != null} '
      'session=$currentSessionId',
    );
    if (!ok && runningAgentInput == null) {
      error = 'Could not take ownership of this session — try again.';
      notifyListeners();
    }
  }

  /// The inbox watcher: incoming inter-agent mail while IDLE wakes the
  /// agent into a turn (mid-run mail is already delivered by the steering
  /// poll). This is what makes two Fa instances chat live.
  /// Internal: shared across the agent_service facade files.
  Timer? inboxWatchTimer;

  /// Internal: shared across the agent_service facade files.
  var inboxWakeRunning = false;

  /// Internal: shared across the agent_service facade files.
  var disposed = false;

  /// Background `task` job settlements (issue #958): each one re-enters the
  /// conversation as an async-result notice (see `onTaskJobCompleted`).
  /// Internal: shared across the agent_service facade files.
  StreamSubscription<TaskJob>? taskCompletionsSub;

  /// JS app error-channel deliveries (gh-1164 Part B): gated render/
  /// runtime/load notices re-enter the conversation (see `onJsAppError`).
  /// Internal: shared across the agent_service facade files.
  StreamSubscription<JsAppErrorNotice>? jsAppErrorSub;

  /// Opt-in for the real app bootstrap (main.dart): the periodic watcher
  /// never starts in tests (a pending periodic Timer fails flutter_test's
  /// invariants), so it is off by default.
  static bool enableInboxWatcher = false;

  /// The idle inbox-wake lane policy (gh-1180, issue #2226): user-kind
  /// mail always wakes; delivered scheduled self-mail is exempt from
  /// every bound; and foreign agent-to-agent chatter is bounded by the
  /// smart chain guard (loop detection + the autonomous-chain budget,
  /// ON by default) and — only when `messaging.wakeChatterCap` says so —
  /// the LEGACY streak cap. Both constructors reassign this from the
  /// resolved config (the app reads the `messaging:` section like the
  /// CLI; tests inject [messagingConfig]).
  /// Internal: shared across the agent_service facade files.
  InboxWakePolicy inboxWakePolicy = AgentService._policyFor(
    const MessagingConfig(),
  );

  /// The one policy construction (issue #2226): cap + chain guard from
  /// the messaging section.
  static InboxWakePolicy _policyFor(MessagingConfig config) => InboxWakePolicy(
    maxStreak: config.wakeChatterCap,
    chainGuard: ChainLoopGuard(
      similarityThreshold: config.loopDetection.similarityThreshold,
      stuckRounds: config.loopDetection.stuckRounds,
      budgetTokens: config.chainBudgetTokens,
      enabled: config.loopDetection.enabled,
    ),
  );

  /// Test seam: observe/reset the inbox-wake streak without driving ten
  /// real runs — the same seam name the CLI keeps; the streak lives in
  /// [inboxWakePolicy] (one source of truth).
  @visibleForTesting
  int get inboxWakeStreakForTest => inboxWakePolicy.streak;
  @visibleForTesting
  set inboxWakeStreakForTest(int value) => inboxWakePolicy.streak = value;

  /// Test seam: the persisted receipt trail (queue-side AND wake-path
  /// events, gh-1180 AC4).
  @visibleForTesting
  ScheduledReceiptLog get scheduledReceiptsForTest => scheduledReceipts;

  /// Internal: shared across the agent_service facade files.
  var fabricHeartbeatTick = 0;

  /// Whether the over-window guard's one-shot auto-continuation was used
  /// for the current user text (reset on every real [sendText] entry).
  var overWindowAutoResumed = false;

  /// The gh-2391-addendum first-turn latch: `agent_chat_message_sent
  /// {model}` fires ONCE per session (this service instance), on the run
  /// that actually starts — steering into a streaming turn never counts.
  bool _productFirstTurnTracked = false;

  /// Delivered to the model when the over-window guard stopped a run and
  /// the post-run compaction freed the window: names what happened and
  /// how to avoid re-filling the context.
  static const String overWindowContinuationNotice =
      '<system-notice>\n'
      'The previous run was stopped by the context-window guard: the '
      'outgoing request exceeded the model window and was NOT sent. The '
      'transcript was auto-compacted just now (most of it is preserved as '
      'a summary; the session file keeps the full history). Continue the '
      'interrupted task from where it stopped. Avoid re-reading whatever '
      'filled the window (huge tool outputs, whole files) — use targeted '
      'reads (offset/limit or :A-B selectors) instead.\n'
      '</system-notice>';

  /// Optional owner-routing hook installed by an active live voice
  /// subagent: a background shell job tagged with [ownerSubagentId] asks it
  /// to consume the settle notice (returns true) instead of waking the main
  /// chat. Cleared by the voice call's dispose.
  Future<bool> Function(ShellJobEntry job)? shellJobOwnerSettleHandler;

  /// Interactive dynamic messages of this session (issue #102): the host
  /// machinery behind the `dynamic_message` tool. UI reads it for the
  /// ✦ list, the inline widget tiles, and save-as-app.
  late final DynamicMessagesService dynamicMessages;

  /// The aggregated image-drop latch (issue #1889) — the same shared
  /// core the CLI uses; the details panel renders its projection.
  final ImageDropUx imageDropUx = ImageDropUx();

  /// The latest aggregated image-drop notice for the chat chip (R5):
  /// a new meaningful change replaces it; an all-clear updates it;
  /// the user dismisses it. Null = nothing to show.
  final ValueNotifier<ImageDropNoticeView?> chatImageNotice = ValueNotifier(
    null,
  );

  /// The closure this service armed on the process-wide
  /// [imageDropReportNotice] seam — dispose disarms the global ONLY when
  /// it still points at ours (a newer service's arming wins).
  /// Internal: shared across the agent_service facade files.
  void Function(ImageDropReport report)? armedImageDropReporter;

  /// Fires the product analytics bridge's first-turn event once (gh-2391
  /// addendum): the model id only — no text, no PII. No-op when the host
  /// hook is absent (stock, VM).
  void _trackProductFirstTurn() {
    if (_productFirstTurnTracked) return;
    _productFirstTurnTracked = true;
    ProductAnalyticsBridge.instance.track('agent_chat_message_sent', {
      'model': agent.state.model.id,
    });
  }

  /// Sends a plain-text user message. While the agent is already running the
  /// message is queued as a steering message and the UI shows it as pending
  /// until the next turn picks it up.
  @override
  Future<void> sendText(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final ownership = _ownershipAllowsSend();
    if (ownership is bool ? !ownership : !await ownership) {
      final ownerInput = runningAgentInput;
      debugPrint(
        '[fah][send] not writer — forwarding=${ownerInput != null} session=$currentSessionId text=${trimmed.length} chars',
      );
      await _forwardToRunningOwner(ownerInput, trimmed);
      return;
    }
    final ownerInput = runningAgentInput;
    if (ownerInput != null) {
      await _forwardToRunningOwner(ownerInput, trimmed);
      return;
    }
    await _sendFreshPrompt(trimmed);
  }

  FutureOr<bool> _ownershipAllowsSend() {
    if (ensureWriteOwnership == null) return true;
    return _confirmWriterForSend();
  }

  Future<void> _forwardToRunningOwner(
    SessionInputChannel? ownerInput,
    String text,
  ) async {
    if (ownerInput == null) return;
    clearError();
    try {
      final id = currentSessionId;
      if (id == null) throw StateError('attached session has no id');
      await ownerInput.send(id, text);
      debugPrint('[fah][send] forwarded to owner session=$id');
    } on Object catch (sendError) {
      debugPrint('[fah][send] forward failed: $sendError');
      error = 'Could not send to the running agent: $sendError';
      notifyListeners();
    }
  }

  Future<void> _sendFreshPrompt(String trimmed) async {
    // GOAL #2394 (D8/D9): a user turn advanced the hysteresis clock; a
    // post-run hand-over still in flight is AWAITED here, before the
    // streaming check and the prompt — its records land before the run's
    // pre-flight measures the transcript. Awaited ONLY while a compaction
    // is in flight: an idle gate must not open an async gap before the
    // prompt (hosts observe `unawaited(sendText())` through
    // `waitForIdle()`, which must see the run as started).
    //
    // The post-run call runs INSIDE the ending run's lifecycle (the agent
    // end event), so after the wait the agent may still be settling:
    // the text is a fresh PROMPT, never a steer into a finished turn —
    // it waits for the settlement, then prompts (review round 1, D9).
    handOverTrigger.onTurn();
    if (handOverTrigger.gate.isCompacting) {
      await handOverTrigger.gate.wait();
      if (agent.state.isStreaming) await agent.waitForIdle();
    }
    // Real user input resets the inbox wake streak (the ping-pong guard);
    // the watcher itself calls sendText with the flag set.
    if (!inboxWakeRunning) inboxWakePolicy.resetStreak();
    // A fresh user text gets a fresh over-window auto-continuation budget.
    overWindowAutoResumed = false;
    clearError();
    if (agent.state.isStreaming) {
      agent.steer(UserMessage.text(trimmed));
      pendingSteerTexts.add(trimmed);
      notifyListeners();
      return;
    }
    final rowProblem = liveConnectionRowProblem();
    if (rowProblem != null) {
      error = rowProblem;
      notifyListeners();
      return;
    }
    if (subagentManagerValue != null) {
      try {
        // Awaited so the fresh turn really does see the fired reminder
        // (issue #270); the queue isolates per-record send failures.
        await scheduledMessages.deliverDue();
      } on Object {
        // A sweep failure must never block the user's turn.
      }
    }
    _trackProductFirstTurn();
    runWithTimeout(() => agent.prompt(trimmed));
  }

  /// Directory (relative to [env]'s working directory) where chat
  /// attachments are staged before the outgoing message references them.
  static const String uploadsDir = uploadsDirName;

  /// Whether the active provider accepts inline image content: hosted
  /// providers do; the on-device text-only backends (WebLLM,
  /// transformers.js) get file paths only, never [ImageContent].
  bool get inlinesImageAttachments => !isOnDeviceKind(providerKind);

  /// Stages a chat attachment into [uploadsDir] inside the sandbox,
  /// creating the directory and de-duplicating the file name on collision
  /// (`report.pdf` → `report-1.pdf` → …). Returns the env-relative path
  /// (`uploads/report.pdf`) the outgoing message should reference.
  ///
  /// Throws [StateError] with a readable message when nothing was written —
  /// callers must surface it (a snackbar), never fail silently.
  @override
  Future<String> stageAttachment({
    required String name,
    required Uint8List bytes,
  }) => stageUpload(env, name: name, bytes: bytes);

  /// Best-effort delete of a file staged via [stageAttachment] — used when
  /// a pending attachment chip is removed before sending. Only paths inside
  /// [uploadsDir] qualify; failures are ignored (the file is small and the
  /// sandbox is ephemeral).
  @override
  Future<void> discardStagedAttachment(String path) async {
    if (!path.startsWith('$uploadsDir/')) return;
    try {
      await env.remove(path);
    } on Object {
      // Best effort: a leftover file in uploads/ is harmless.
    }
  }

  /// Sends a user message referencing files staged via [stageAttachment]:
  /// the text names each sandbox path so the agent reads the file with its
  /// tools, followed by the user's typed text. Raster image attachments
  /// ([isInlineImageMimeType]) are additionally inlined as [ImageContent]
  /// when the active provider is a hosted one ([inlinesImageAttachments]);
  /// SVG and other non-decodable types always travel as path references
  /// only, and on-device text-only backends receive the paths only.
  @override
  Future<void> sendAttachments({
    required List<StagedAttachment> attachments,
    String text = '',
  }) async {
    if (attachments.isEmpty) return sendText(text);
    final fullText = _attachmentsFullText(attachments, text);
    final images = _inlineAttachmentImages(attachments);
    final inline = images.isNotEmpty && inlinesImageAttachments;
    clearError();
    final rowProblem = liveConnectionRowProblem();
    if (rowProblem != null) {
      error = rowProblem;
      notifyListeners();
      return;
    }
    // Gemini's inlineData limit is ~4 MB of raw image bytes — base64
    // inflates by ~4/3, so a 3 MB PNG becomes a 4 MB payload. Cap at
    // 3 MB so the backend never sees an oversized inlineData (its
    // 'Unable to process input image' 400 is unhelpful).
    final ownership = _ownershipAllowsSend();
    if (ownership is bool ? !ownership : !await ownership) {
      await _forwardAttachmentsToOwner(fullText);
      return;
    }
    if (_hasOversizedInlineImage(images)) {
      error =
          'Image is too large to send inline (max ~3 MB). '
          'Resize it or attach as a file instead.';
      notifyListeners();
      return;
    }
    final message = _attachmentMessage(fullText, images, inline);
    if (agent.state.isStreaming) {
      agent.steer(message);
      pendingSteerTexts.add(fullText);
      notifyListeners();
      return;
    }
    _trackProductFirstTurn();
    runWithTimeout(() => agent.promptMessage(message));
  }

  static String _attachmentsFullText(
    List<StagedAttachment> attachments,
    String text,
  ) => [
    for (final attachment in attachments)
      '[attached file: ${attachment.path} — read it with your tools]',
    if (text.trim().isNotEmpty) text.trim(),
  ].join('\n');
  static List<StagedAttachment> _inlineAttachmentImages(
    List<StagedAttachment> attachments,
  ) => [
    for (final attachment in attachments)
      if (isInlineImageMimeType(attachment.mimeType)) attachment,
  ];
  Future<void> _forwardAttachmentsToOwner(String fullText) async {
    final forward = runningAgentInput;
    if (forward == null) return;
    clearError();
    try {
      await forward.send(currentSessionId!, fullText);
    } on Object catch (sendError) {
      error = 'Could not send to the running agent: $sendError';
      notifyListeners();
    }
  }

  UserMessage _attachmentMessage(
    String fullText,
    List<StagedAttachment> images,
    bool inline,
  ) => inline
      ? UserMessage(
          content: [
            TextContent(text: fullText),
            for (final image in images)
              ImageContent(
                data: base64Encode(image.bytes),
                mimeType: image.mimeType,
              ),
          ],
          timestamp: DateTime.now(),
        )
      : UserMessage.text(fullText);
  static bool _hasOversizedInlineImage(List<StagedAttachment> images) {
    const maxInlineBytes = 3 * 1024 * 1024;
    return images.any((a) => a.bytes.length > maxInlineBytes);
  }

  /// Sends a user message with an attached image.
  Future<void> sendImage({
    required Uint8List bytes,
    required String mimeType,
    String text = '',
  }) async {
    clearError();
    final rowProblem = liveConnectionRowProblem();
    if (rowProblem != null) {
      error = rowProblem;
      notifyListeners();
      return;
    }
    if (ensureWriteOwnership != null) {
      final ownership = _confirmWriterForSend();
      if (ownership is bool ? !ownership : !await ownership) {
        final forward = runningAgentInput;
        if (forward != null) {
          try {
            await forward.send(
              currentSessionId!,
              text.isEmpty ? '[image]' : '<image attached> $text',
            );
          } on Object catch (sendError) {
            error = 'Could not send to the running agent: $sendError';
            notifyListeners();
          }
        }
        return;
      }
    }
    final content = <ContentBlock>[
      if (text.isNotEmpty) TextContent(text: text),
      ImageContent(data: base64Encode(bytes), mimeType: mimeType),
    ];
    final message = UserMessage(content: content, timestamp: DateTime.now());
    if (agent.state.isStreaming) {
      agent.steer(message);
      pendingSteerTexts.add(text.isEmpty ? '[image]' : text);
      notifyListeners();
      return;
    }
    _trackProductFirstTurn();
    runWithTimeout(() => agent.promptMessage(message));
  }

  /// Idle watchdog: the run aborts only when NOTHING comes back for
  /// [responseTimeout] — any event (tokens, tool calls) proves the model is
  /// alive and rearms it. Replaces the previous whole-run timeout, which
  /// killed long coding tasks ("Request was aborted" after 90 s of healthy
  /// streaming). Long tool calls suppress it via [activeToolCalls].
  Timer? idleWatchdog;

  /// Internal: shared across the agent_service facade files.
  int activeToolCalls = 0;

  /// In-flight tool activity tiles (unpersisted live rows): start adds,
  /// end untracks, agent start clears. A mid-run view rebuild re-appends
  /// them so the jump-to-tail never drops a running tool from the
  /// transcript (issue #1159 review -Fl1).
  final List<({String toolName, FahChatMessage row})> inFlightToolRows = [];

  /// Aborts the current run, if any.
  @override
  void abort() => agent.abort();

  /// The in-flight `persist` drain, or `null` when idle. While one pass
  /// sweeps the transcript, late triggers mark `persistDirty` and await
  /// this drain instead of dropping their payload (issue #1102) — and a
  /// stored future from another zone can't stall a stored-null guard, so
  /// no cross-zone future capture is possible here.
  Future<void>? persistPass;

  /// Set when a `persist` trigger landed while a pass was in flight; the
  /// running drain re-runs the full-state sweep once more before it ends.
  /// Internal: shared across the agent_service facade files.
  bool persistDirty = false;
  @override
  void dispose() {
    unawaited(disposeCustomTools());
    disposeService();
    disposeDeltas();
    super.dispose();
  }

  /// Switches the backend (provider/model/key) for subsequent messages while
  /// keeping the visible transcript and the current session.
  ///
  /// Any in-flight run is aborted first and awaited, so no zombie stream
  /// survives the switch; the deliberate abort's error banner is cleared.
  /// The [Agent] itself is reused — only its model, system prompt, and
  /// stream function are swapped — so tool wiring and the transcript live
  /// on. For WebLLM the settings form has already run `loadModel` (the
  /// engine is a singleton), so the new stream function reuses the warm
  /// instance. The switch is recorded as a `model_change` session record.
  ///
  /// [fromProviderAddFlow] marks the switch an add-provider flow itself
  /// performs (gh-1044 I1): it bypasses the [beginProviderAddFlow] latch
  /// below. Every other call is refused while the latch is held — boot
  /// and session restores never reconfigure the active connection in the
  /// middle of a provider add (the F4 hijack: a codemie restore binding
  /// the connection while the AIIN flow runs).
  Future<void> reconfigure(
    AgentConfig config, {
    bool fromProviderAddFlow = false,
  }) async {
    if (reconfigureRefusedByAddFlow(fromProviderAddFlow)) {
      debugPrint(
        '[Fa] reconfigure refused: a provider add flow is in progress — '
        'the active connection stays untouched until it finishes',
      );
      return;
    }
    // Issue #327: refuse a connection whose model and auth resolve from
    // DIFFERENT registry rows, or a hosted/CodeMie endpoint with no
    // credential on this surface — before any state changes (fail fast,
    // no side effects; pickers surface the message verbatim).
    final problem = providerConnectionProblem(
      bootProviderRegistry,
      config,
      extensionHost: isExtensionHost(),
    );
    if (problem != null) {
      debugPrint('[Fa] reconfigure refused: $problem');
      throw ProviderConnectionException(problem);
    }
    abort();
    await waitForIdle();
    final newModel = _resolveWindowModel(config);
    debugPrint(
      '[Fa] reconfigure: baseUrl=${config.baseUrl}, '
      'apiKey.len=${config.apiKey.length}, '
      'isCodeMie=${isCodeMieProvider(config.baseUrl)}, '
      'thinkingLevel=${config.thinkingLevel ?? 'off'} '
      'model.reasoning=${newModel.reasoning} '
      'model.thinkingLevel=${newModel.thinkingLevel ?? 'off'} '
      'model.headers=${newModel.headers?.keys.toList()}, '
      'streamApiKey.len=${isCodeMieProvider(config.baseUrl) ? 0 : config.apiKey.length}',
    );
    agent.state.model = newModel;
    agent.state.systemPrompt = composeSystemPrompt(config);
    agent.streamFunction = streamFunctionFor(config);
    providerKindValue = config.providerKind;
    activeBaseUrlValue = config.baseUrl;
    activeApiKey = config.apiKey;
    unawaited(syncInspectImageTool());
    responseTimeout = isOnDeviceKind(config.providerKind)
        ? const Duration(minutes: 10)
        : isCodeMieProvider(config.baseUrl)
        ? const Duration(minutes: 5)
        : const Duration(seconds: 90);
    error = null;
    // Post-await notify: a dispose landing inside the waitForIdle() drain
    // (the abort of the in-flight run) otherwise fires on the dead
    // notifier — the #1319 race class, same bridge as the paging methods.
    notify();
    // Best effort: a failed marker write must not break the switch.
    try {
      await session?.appendModelChange(
        provider: config.providerKind,
        modelId: config.modelId,
      );
    } on Object {
      // Session persistence is best effort here.
    }
  }

  /// Lists persisted sessions, newest first (across all provider dirs
  /// under [sessionsRoot]). Cheap: reads only the JSONL headers.
  Future<List<SessionMetadata>> listSessions() async {
    try {
      final roots = includeSharedSessionRoots
          ? allSessionRootsForEnv(env, sessionsRoot)
          : <String>[sessionsRoot];
      if (roots.length <= 1) {
        return await repo.list();
      }
      return await mergeSessionsAcrossRoots(
        roots: roots,
        listRoot: (root) async => root == sessionsRoot
            ? repo.list()
            : JsonlSessionRepo(fs: env, sessionsRoot: root).list(),
      );
    } on Object {
      return repo.list();
    }
  }

  /// Add-provider-flow latch, shared across facade files (gh-1044).
  int providerAddFlowDepth = 0;

  /// Re-entrant provider→live-model linkage guard (issue #2156).
  bool providerLinkageBusy = false;

  /// Bridge for facade extensions. Late notifications after dispose drop;
  /// only known text-streaming sites arm the O(1) tail fast path.
  void notify({bool tailUpdate = false}) {
    if (disposed) return;
    if (tailUpdate) deltaController.armTailUpdate();
    notifyListeners();
  }

  /// Publishes on every legacy/relay notification before listener delivery.
  @override
  void notifyListeners() {
    deltaController.publish(
      messages,
      sessionIdentity: liveSessionId ?? sessionId,
      loadGeneration: loadGeneration,
    );
    super.notifyListeners();
  }

  /// The visible transcript as Markdown (`## You` / `## Fa` / `## tool`
  /// sections) — shared by the chat screen's and the sheet's "Copy session"
  /// actions so both copy the exact same text.
  @override
  String transcriptMarkdown() {
    final buffer = StringBuffer();
    for (final m in messages) {
      final header = switch (m.role) {
        'user' => '## You',
        'assistant' => '## Fa',
        'tool' => '## tool (${m.toolName ?? 'call'})',
        _ => '## ${m.role}',
      };
      buffer.writeln(header);
      final images = m.attachments.where((a) => a.bytes != null).length;
      if (images > 0) buffer.writeln('[image attached ×$images]');
      for (final attachment in m.attachments) {
        if (attachment.path != null && attachment.bytes == null) {
          buffer.writeln('[attached file: ${attachment.path}]');
        }
      }
      if (m.content.isNotEmpty) buffer.writeln(m.content);
      buffer.writeln();
    }
    return buffer.toString();
  }

  @override
  Stream<TrajectorySnapshot> get trajectory => trajectoryFeed.stream;
}

/// Resolves the user-scope memory root for the app (gh-1276).
///
/// Precedence: the `~/.fah` home override (tests/issue #1078), then the
/// desktop home (CLI parity — the user store lands at `~/.fah/memory`
/// exactly where the CLI keeps it), then — on platforms with no OS home
/// (iOS/Android sandbox, web) — a sandbox-local root inside the env cwd so
/// user-scope notes persist next to the project store instead of being
/// silently dropped. The desktop home is a parameter (not read here) so
/// the precedence is table-testable on any host.
String appMemoryUserRoot({
  required String? configHomeDir,
  required String? desktopHome,
  required String envCwd,
}) => configHomeDir ?? desktopHome ?? '$envCwd/home';
