/// The terminal CLI core: a REPL that wires an [Agent] with the built-in
/// tools, streams events to the user, persists sessions, and compacts
/// context — all behind the injectable [CliIO] abstraction so it is fully
/// testable without a real terminal.
///
/// Shaped after pi-mono's coding-agent REPL (`packages/coding-agent/src/
/// cli` + `modes`), reduced to a plain line-based interface: assistant text
/// streams live, tool executions render as one-liners, and slash commands
/// (`/exit`, `/reset`, `/compact`, `/stats`, `/model`, `/help`) manage the
/// session. While a run is streaming, typed input is steered into the agent
/// (pi's first-class steering), and [CliIO.interrupts] abort it.
///
/// The real terminal wiring (stdin/stdout, SIGINT) lives in `bin/fah.dart`;
/// this library stays pure Dart.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../hashline/hashline.dart';
import '../import/foreign_session.dart';

import '../agent/agent.dart';
import '../agent/misuse_breaker.dart';
import '../dap/dap_hub_snapshot.dart';
import 'ansi_markdown.dart';
import 'live_token_rate_meter.dart';
import '../browser/browser_tools.dart';
import 'network_presence.dart';
import 'hep.dart';
import 'resumed_context_cache.dart';
import 'key_status.dart';
import 'sigint_action.dart';
import '../agent/agent_loop.dart';
import '../trajectory/trajectory_blobs.dart';
import '../trajectory/trajectory_request_blobs.dart';
import '../agent/agent_tool.dart';
import '../agent/message_cap.dart';
import '../agent/foreground_call_budget.dart';
import '../agent/tool_registry.dart';
import '../a2a/a2a_manager.dart';
import '../task/task.dart';
import 'agent_hub_panel.dart';
import 'shell_job_board.dart';
import 'subagent_board.dart';
import 'agent_hub_projection.dart';
import 'log_fidelity.dart';
import '../logging/log_settings.dart';
import '../task/agent_discovery.dart';
import '../task/child_session_io.dart';
import '../task/subagent_manager.dart';
import '../task/subagent_heartbeat.dart';
import '../skills/skill_availability.dart';
import '../skills/skills.dart';
import '../skills/skills_freshness.dart';
import '../prompts/project_context.dart';
import '../approval/approval.dart';
import '../approval/approval_hook.dart';
import '../cancel_token.dart';
import '../compaction/compaction.dart';
import '../compaction/hand_over_trigger.dart';
import '../compaction/record_tag.dart' show RecordTagEchoStreamFilter;
import '../compaction/soft_window.dart' show SoftWindowNotice;
import '../compaction/token_estimation.dart';
import '../cube/cube.dart';
import '../env/cwd_override_env.dart';
import '../env/execution_env.dart';
import '../hosts/host_agent_wiring.dart';
import '../compaction/context_window_registry.dart';
import '../hosts/host_capability_profile.dart';
import '../hosts/host_extension_api.dart';
import '../hosts/host_wiring_builder.dart';
import '../model_roles/model_roles.dart';
import '../session_deadline.dart';
import 'tool_phase_labels.dart';
import '../providers/dial.dart';
import '../providers/models_endpoint.dart';
import '../agent/image_drop_ux.dart';
import '../providers/provider_common.dart' show providerPayloadRedactor;
import '../providers/transient_retry_stream.dart';
import '../providers/quota_service.dart';
import '../session/session_repo.dart';
import '../session_io_retry.dart';
import '../session/attach/session_presence.dart';
import '../session/attach/session_lease.dart';
import '../config/config_service.dart';
import 'custom_providers.dart';
import '../session/session_storage.dart';
import '../session/ledger_caps.dart';
import '../session/obligations_ledger.dart';
import '../session/session_tree.dart';
import 'session_tree.dart';
import '../tools/availability_gate.dart';
import '../tools/load_modes.dart';
import '../tools/session_search_tool.dart';
import '../tools/checkpoint_tool.dart';
import '../tools/shell_jobs.dart';
import '../memory/harness_llm_provider.dart';
import '../memory/memory_controller.dart';
import '../memory/sync/memory_sync_endpoint.dart';
import '../memory_config.dart';
import '../power_runner.dart';
import '../messaging/chain_loop_guard.dart';
import '../messaging/chain_state_store.dart';
import '../messaging/file_messaging_repository.dart';
import '../messaging/inbox_wake_policy.dart';
import '../messaging/messaging_repository.dart';
import '../messaging/scheduled_messages.dart';
import '../messaging/scheduled_receipts.dart';
import '../plugins/plugin.dart';
import '../redact/redaction_hooks.dart';
import '../redact/redaction_pipeline.dart';
import '../ttsr/ttsr.dart';
import '../types.dart';
import '../usage/run_usage_line.dart';
import '../usage_summary.dart';

// The interactive dart_tui REPL is VM-only (raw terminal + FFI); web builds
// of the root library get a no-op stub with the same host-facing API.
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';
import 'prompt_templates.dart';
// The one-provider transfer container codec (issue #2090) and its `.fahx`
// envelope crypto — pure, shared with the headless export.
import 'herdr_reporter.dart';
import 'scripted_test_stream.dart';
import 'tui_repl.dart';
import 'tui_theme.dart';
import 'termios_guard.dart';

export '../model_roles/provider_catalog.dart' show providerStreamFunction;
export 'model_presets.dart' show bundledCatalogModelIds, knownModelPresets;

// W4-1 shared kernel: the 10 former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) kernel members visible to the
// remaining still-part sections.
import 'agent_cli_run_orchestration.dart';
import 'agent_cli_waiting.dart';
import 'agent_cli_lifecycle.dart';
import 'agent_cli_repl_boot.dart';
import 'agent_cli_run.dart';
import 'agent_cli_diag_log.dart';
export 'agent_cli_run_orchestration.dart'
    show AgentCliRunOrchestration, headlessIncompleteMarker;
export 'agent_cli_waiting.dart'
    show
        adoptedJobSettleDimText,
        AgentCliShellJobSettle,
        AgentCliWaitingSeams,
        ManifestLockTimeout,
        nextWakeDelay,
        waitingBeatDue,
        waitingDescribe,
        waitingDetachSummary,
        WaiterSnapshot,
        waitingMinutesElapsed;
export 'agent_cli_lifecycle.dart' show AgentCliLifecycle;
export 'agent_cli_repl_boot.dart' show AgentCliReplBoot;
export 'agent_cli_composer.dart'
    show ComposerChipsSubmit, runContainedSubmit, submitErrorPanelLine;
export 'agent_cli_run.dart' show AgentCliRun;
export 'agent_cli_diag_log.dart';
export 'agent_cli_logging.dart';
import 'agent_cli_io.dart';
export 'agent_cli_io.dart'
    show CliIO, defaultAgentCliSystemPrompt, AgentCliRunNotices;
export 'agent_cli_usage_ledger.dart' show AgentCliUsageLedger;
import 'agent_cli_theme.dart';
export 'agent_cli_theme.dart' show ThemeCommands;
import 'agent_cli_banner.dart';
export 'agent_cli_banner.dart' show AgentCliBanner;
import 'agent_cli_persist.dart';
export 'agent_cli_persist.dart' show AgentCliPersist;
export 'agent_cli_accessors.dart' show AgentCliAccessors;
import 'agent_cli_ext.dart';
export 'agent_cli_ext.dart' show AgentCliExtState, AgentCliExt;
export 'agent_cli_test_seams.dart' show AgentCliTestSeams;

// W4-3 repl-core-b: the 7 former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the remaining
// still-part sections.
export 'agent_cli_budget.dart' show AgentCliBudget;
import 'agent_cli_chain_gate.dart';
export 'agent_cli_chain_gate.dart' show AgentCliChainGate;
import 'agent_cli_spill.dart';
export 'agent_cli_spill.dart' show AgentCliSpillWiring;
export 'agent_cli_context_notices.dart' show AgentCliContextNotices;
import 'agent_cli_prompt.dart';
export 'agent_cli_prompt.dart' show AgentCliPromptComposition;
import 'agent_cli_input.dart';
export 'agent_cli_input.dart' show AgentCliInput;
import 'agent_cli_steering.dart';
export 'agent_cli_voice.dart';
export 'agent_cli_steering.dart'
    show
        AgentCliSteering,
        PendingSteering,
        steeringAttributionPrefix,
        steeringConsumedType,
        steeringRecordType;

// W4-4 slash-commands: the 4 former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the remaining
// still-part sections.
import 'agent_commands.dart';
export 'agent_commands.dart' show AgentCliAgentExt;
import 'agent_cli_commands.dart';
export 'agent_cli_commands.dart'
    show
        ProviderQueueEditor,
        SlashCommandDispatch,
        commandWhitespace,
        sessionPowerAssertions;
import 'skill_commands.dart';
export 'skill_commands.dart' show AgentCliSkillsExt;
import 'approval_commands.dart';
export 'approval_commands.dart' show ApprovalCommands;

// W4-5 session/trajectory: the 5 former parts below are real libraries
// now. Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the remaining
// still-part sections.
export 'agent_cli_session.dart' show AgentCliSessionLifecycle;
export 'agent_cli_handoff.dart' show handoffEditorCommand, HandoffSlashCommand;
export 'trajectory_commands.dart' show AgentCliTrajectoryCommands;
import 'agent_cli_viewer.dart';
export 'agent_cli_viewer.dart'
    show
        ViewerAttachment,
        HeadlessLeaseClaim,
        HeadlessLeaseClaimAcquired,
        HeadlessLeaseClaimBlocked,
        HeadlessLeaseClaimRefused,
        AgentCliLease,
        viewerRowText,
        viewerBacklogSlice,
        viewerStaleNotice,
        viewerSendRefusal,
        ViewerCommandVerdict,
        viewerCommandPolicy,
        viewerCommandRefusal;
export 'session_commands.dart' show AgentCliSessionCommands;

// W4-6 providers-a: the former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the remaining
// still-part sections.
export 'provider_proxy_gate.dart' show ProviderProxyGate;
export 'provider_keys.dart' show AgentCliProviderKeys;
export 'provider_key_persist.dart' show AgentCliKeyPersist, SetupKeyResult;
export 'provider_model_coherence.dart' show AgentCliModelCoherence;
import 'provider_flow_helpers.dart';
export 'provider_flow_helpers.dart' show AgentCliFlowPrompts;
import 'provider_models.dart';
export 'provider_models.dart'
    show
        AgentCliModelPickers,
        extractDefaultValue,
        formatTokenPreset,
        interactiveKeySet,
        parseTokenPreset,
        promptTextTui;
import 'provider_commands.dart';
export 'provider_commands.dart' show AgentCliProviderCommands;

export 'aiin_provider_commands.dart' show AgentCliAinCommands;
export 'chatgpt_import_command.dart' show ChatGptImportCommand;
export 'provider_commands_copilot.dart' show ProviderCopilotAuth;
export 'provider_codemie_sso.dart' show ProviderCodeMieSso;
export 'provider_commands_openrouter.dart' show ProviderOpenRouterAuth;
export 'provider_commands_chatgpt.dart' show ProviderChatGptAuth;
import 'agent_cli_provider_presets.dart';
export 'agent_cli_provider_presets.dart' show AgentCliProviderPresets;
import 'codemie_provider_commands.dart';
export 'codemie_provider_commands.dart' show AgentCliCodeMieCommands;
export 'provider_export_command.dart' show AgentCliProviderExport;

// W4-8 settings-a: the former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the remaining
// still-part sections.
export 'settings_flow_mcp_servers.dart' show McpServersFlow;
export 'settings_flow_model_caps.dart' show ModelCapabilityCapsSettings;
import 'settings_flow.dart';
export 'settings_flow.dart' show ProviderModelChoice, SettingsFlow;

// W4-9 settings-b: the former parts below are real libraries now.
// These `export`s keep the pre-change public API on the facade; the
// converted consumers import the files they consume directly (every
// W4-9 import on this facade became unused as its still-part consumers
// converted, and was pruned).
export 'settings_flow_consts.dart';
export 'settings_flow_config_sync.dart' show SettingsConfigSyncFlow;
export 'settings_flow_harness_mode.dart' show HarnessModeSettings;
export 'settings_flow_auto_update.dart' show SettingsAutoUpdateFlow;
export 'settings_flow_media_slots.dart' show MediaSlotFlow;
export 'settings_flow_context_cap.dart' show SettingsContextCapFlow;
export 'settings_flow_images.dart' show ImagesFlow;
export 'settings_flow_power.dart' show PowerFlow;
export 'settings_flow_redaction.dart' show RedactionFlow;

// W4-10 compaction/exit: the former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the
// remaining still-part sections.
import 'agent_cli_model_caps.dart';
import 'agent_cli_config.dart';
import 'agent_cli_compaction.dart';
export 'agent_cli_config.dart' show AgentCliConfig;
export 'agent_cli_compaction.dart'
    show
        AgentCliBusyPhase,
        AgentCliCompactionDoneForTest,
        AgentCliCompactionRun,
        AgentCliMessageCapRelief,
        compactionPassesLabel,
        ContextStopOutcome,
        EffectiveCompactionSettings,
        EffectiveContextWindow,
        formatCompactionReport,
        isNoOpCompactionPass,
        MemoryLlmSlotResolution,
        OverWindowContinuation,
        OverWindowGuardRelief,
        OverWindowReliefVerdict,
        overWindowReliefVerdict;
export 'agent_cli_headless_exit.dart' show AgentCliHeadlessExit;
export 'agent_cli_exit_compaction.dart' show AgentCliExitCompaction;
export 'agent_cli_run_usage.dart' show AgentCliRunUsage;

// W4-11 hub/subagents: the former parts below are real libraries now.
// Their `export`s keep the pre-change public API on the facade; the
// imports make the promoted (@internal) members visible to the
// remaining still-part sections.
import 'agent_cli_working_set.dart';
export 'agent_cli_working_set.dart' show AgentCliWorkingSet;
export 'agent_cli_herdr.dart' show AgentCliHerdr;
export 'agent_cli_network.dart'
    show startNetworkPresenceFor, stopNetworkPresenceFor;
import 'agent_cli_subagent_board.dart';
export 'agent_cli_subagent_board.dart'
    show SubagentBoardCoordinator, AgentCliSubagentBoardSeams;
import 'agent_hub_cli.dart';
export 'agent_hub_cli.dart' show AgentCliHubDriver;
import 'agent_cli_inbox.dart';
export 'agent_cli_inbox.dart'
    show
        AgentCliMessagingFlow,
        launchMailboxWake,
        mailboxWakeCommand,
        wakePromptText;

// W4-12 tools/integrations: the LAST nine former parts are real
// libraries now — zero `part` directives remain in this family. Their
// `export`s keep the pre-change public API on the facade; the imports
// made the promoted (@internal) members visible to the then-still-part
// sections during the conversion.
export 'agent_cli_jsr.dart' show AgentCliJsr;
export 'agent_cli_mcp_print.dart' show AgentCliMcpStatusPrint;
export 'agent_cli_hep_io.dart' show AgentCliHeadlessEvents, HepEventsIO;
import 'agent_cli_plugin_records.dart';
export 'agent_cli_plugin_records.dart' show AgentCliPluginRecords;
import 'agent_cli_mcp.dart';
export 'agent_cli_mcp.dart' show AgentCliMcpWiring, reloadMcpConfig;
export 'agent_cli_cube.dart' show CubeCommands, cubePickCustom;
import 'agent_cli_tools.dart';
export 'agent_cli_tools.dart'
    show AgentCliTools, readToolsScopeFile, replaceTopLevelYamlBlock;
import 'agent_cli_pickers.dart';
export 'agent_cli_pickers.dart' show AgentCliPickers;
export 'agent_cli_wire_serve.dart' show WireServeBoot;
export 'fa_tui_controller_io_stub.dart'
    if (dart.library.io) 'fa_tui_controller_io.dart'; // FaTuiController io extension members (openPicker et al) used by facade files; the stub keeps dart_tui/dart:ffi off the web graph.

/// The CLI harness: agent + built-in tools + session persistence +
/// compaction, driven by a [CliIO].
class AgentCli {
  /// The shared per-model context-window registry (gh-1742 invariant 2):
  /// live endpoint detections and `/model-edit` pins publish here, and
  /// every `task` child spawned afterwards resolves its compaction
  /// window from the SAME entry — the 131,072-advertised-vs-478k-served
  /// asymmetry can no longer fork main from its children.
  final ContextWindowRegistry contextWindowRegistry = ContextWindowRegistry();

  /// Creates an [AgentCli]. [streamFunction] overrides the provider adapter
  /// (used in tests); otherwise one is built from
  /// [AgentCliConfig.providerKind] and [AgentCliConfig.apiKey].
  AgentCli({
    required this.config,
    required CliIO io,
    StreamFunction? streamFunction,
    this.prompt = 'fa> ',
    bool useColor = false,
    bool useTui = false,
    this.version = '0.0.0',
    this.environment = const {},
    MarkdownSurface? markdownSurface,
    DateTime Function()? waitingClock,
    Future<void> Function(Duration)? waitingSleep,
    this.ledgerClock,
    SigintPolicy? sigintPolicy,
  }) : io = useTui && io.supportsRawMode ? TuiCliIO(io) : io,
       style = Style(enabled: useColor),
       markdownSurface = markdownSurface ?? const MarkdownSurface(),
       waitingClock = waitingClock ?? DateTime.now,
       waitingSleep = waitingSleep ?? ((Duration d) => Future<void>.delayed(d)),
       useTui = useTui && io.supportsRawMode,
       sigintPolicy = sigintPolicy ?? SigintPolicy(),
       deadline = config.deadline ?? SessionDeadline(),
       herdr = HerdrReporter(
         envLookup: config.herdrEnvLookup,
         runProcess: config.herdrSpawn,
         clock: waitingClock,
       ) {
    // Mid-run session-rotation warnings join the CLI's notice channel
    // (issue #2069): a rotation fires DURING a run (appendEntry), and the
    // stderr default prints over the TUI's live region — the frame
    // renderer never sees those bytes. `writeln` keeps headless on stderr
    // (byte-identical pipes) and routes TUI/line surfaces through the one
    // output arbiter; the bin boot default still covers the
    // pre-construction window. `this.io` — the param still shadows here,
    // and the field may be the TuiCliIO wrapper.
    JsonlSessionStorage.onRotationWarning = this.io.writeln;
    wireQuarantineNotice(this.io.writeln);
    // Sleep prevention (issue #325): null runner (tests, web) → none.
    powerAssertions = sessionPowerAssertions(config, this.io.writeln);
    env = CwdOverrideEnv(config.env);
    modes = builtInAgentModes(env.cwd, overrides: config.promptOverrides);
    currentMode = modes[config.initialMode] ?? modes['code']!;
    providerKind = config.providerKind;
    apiKey = config.apiKey;
    liveLoadMode = config.loadMode;
    // The boot-restored saved provider entry (the folder state's name pin,
    // gh-1000): the CLI starts with that entry active — its key slot
    // serves the restored model and its name shows in the status bar.
    activeCustomName = config.activeCustomName;
    // The theme emitters' color profile: the surface's pinned palette
    // (the host's single resolution, issue #774) wins; otherwise styled
    // iff this session styles at all (TUI or colored line mode), with
    // NO_COLOR / TERM=dumb degrading to plain output (issue #279 AC7).
    FaThemeController.instance.profile =
        this.markdownSurface.profile ??
        detectThemeProfile(
          ansiSupported: useTui || useColor,
          environment: environment,
        );
    // Boot theme: async — user themes load through the FileSystem seam
    // before the persisted name resolves (issue #279 AC4); fire-and-forget
    // keeps the constructor sync.
    unawaited(applyBootTheme());
    final pluginTools = <AgentTool>[];
    for (final plugin in config.plugins) {
      final context = PluginContext(
        env: env,
        // this.io — the TUI-wrapped field, NOT the raw constructor
        // parameter: plugin output must route through the TUI transcript
        // (raw writes race the frame renderer and leave stray text on
        // screen).
        io: CliPluginIO(this.io),
        config: pluginConfig(plugin.name),
        pickOption: pickOption,
        askLine: askLine,
        appendSessionRecord: appendPluginSessionRecord,
        readSessionRecords: readPluginSessionRecords,
      );
      plugin.register(context);
      pluginTools.addAll(context.tools);
      pluginInboxes.addAll(context.externalInboxes);
      pluginSessionReadyListeners.addAll(context.sessionReadyListeners);
      pluginSlashCommands.addAll(context.slashCommands);
      pluginSlashDescriptions.addAll(context.slashCommandDescriptions);
    }

    this.streamFunction =
        streamFunction ??
        scriptedTestStreamFunction() ??
        catalogStreamFunction(
          config.providerKind,
          config.apiKey,
          providerName:
              config.activeCustomName ??
              resolveCliProviderSpec(config.providerKind)?.name,
        );
    // MCP servers connect lazily in the background; their tools land in
    // the registry via onMcpChanged (registered after the agent exists).
    mcp = AgentCliMcpWiring(config: config.mcpConfig, cwd: env.cwd);
    // Long-term memory: controller owns project + user scope stores,
    // lazily initialized. Null when disabled (no LLM provider for search).
    // gh-2607: a `memory.sync:` section turns on hosted sync — the io
    // host resolves the token env var by NAME (no secret values here)
    // and the replica rides the factory's identity headers; without the
    // section the controller stays plain local memory.
    final syncConfig = config.memoryConfig?.sync;
    memory = MemoryController(
      env: env,
      projectRoot: env.cwd,
      userRoot: config.homeDir,
      // `memory:` config section — git-backed memory points projectPath
      // inside the repo; null keeps the .fah/memory default.
      projectStoragePath: config.memoryConfig?.projectPath,
      userStoragePath: config.memoryConfig?.userPath,
      // Runtime config freshness: every memory op re-reads the `memory:`
      // section (project .fah/config.yaml wins over the user one — the
      // same merge as boot), so deciding to save memory in the project
      // takes effect without a restart.
      configSource: () async => liveMemoryConfig(),
      onConfigChanged: () => unawaited(refreshMemorySection()),
      // Semantic search + consolidate() need an LLM: memory → smol → main.
      llmProvider: HarnessLlmProvider(resolve: () => resolveMemoryLlmSlot()),
      // gh-2607: sync degradations (offline boot note, queued-after-failure
      // warnings) are visible in the diagnostic log, never silent.
      onDegrade: (message) => logDiagnostic('[memory] $message'),
      // gh-2607 review: the fallback identity carries a per-process nonce
      // — a bare `fa-<cwd>` collides across legs that checked out the
      // same absolute path and silently dropped offline-queued notes.
      syncReplica: MemorySyncEndpoint.replicaFor(
        syncConfig,
        environment: environment,
        fallbackRunnerId: MemorySyncEndpoint.defaultRunnerId('fa-${env.cwd}'),
      ),
      syncRunnerId: MemorySyncEndpoint.resolveHeaders(
        syncConfig ?? const MemorySyncConfig(),
        environment: environment,
        fallbackRunnerId: MemorySyncEndpoint.defaultRunnerId('fa-${env.cwd}'),
      )['x-fa-runner'],
      // gh-2607 revision v1.1: the git file layer rides the boot seam too
      // (AC8) — a fresh checkout imports the committed `.fah/memory/`
      // tree before the first memory use, and every project mutation +
      // sync round projects the store back. The io host binds the
      // Directory-based mirror; independent of `memory.sync` (the notes
      // land as files even when the hosted backend is absent).
      gitMirror: config.memoryGitMirror,
      // gh-1510: the memory package logs via print(); in TUI mode that
      // writes raw bytes into the CellRenderer's frame stream and desyncs
      // the screen (visibly eaten characters). Route those lines to the
      // diagnostic log instead.
      printSink: (line) => logDiagnostic('[memory] $line'),
    );
    // gh-2607: one connect round at boot — drains any queued ops, pulls
    // remote deltas, and (when the backend is unreachable) fires the
    // visible «memory: offline» note through onDegrade.
    unawaited(memory.connectSync());

    // Issue #1079 slice 2: the core stack — env chain, capability-gated
    // core tools, registry, agent — is wired by the shared builder over
    // the CLI profile and this host's typed services. The shell keeps
    // process glue + callbacks only.
    snapshotStore = HashlineSnapshotStore();
    final wired = wireAgentCore(
      profile: cliProfile,
      services: AgentCoreServices(
        baseEnv: env,
        sessionEnvVars: sessionEnvVars,
        sandbox: SandboxServices(
          spec: config.cubeSpec,
          homeDir: config.homeDir,
          os: config.osName,
          pathProbe: config.fsProbe,
          onWarning: (message) => io.writeln(tuiWarning(message)),
          protectedPaths: [
            CubeMount(path: config.sessionRoot, access: CubePathAccess.deny),
            const CubeMount(
              path: '.fah/cubes',
              access: CubePathAccess.readOnly,
            ),
          ],
        ),
        snapshots: snapshotStore,
        webSearch: config.webSearchConfig,
        sqlite: config.sqliteEngine,
        lsp: config.lspConfig,
        mcp: mcp.manager,
        shellJobsFactory: (coreEnv) => ShellJobRegistry(
          env: coreEnv,
          onSettled: AgentCliShellJobSettle(this).onShellJobSettled,
          onStart: onShellJobStarted,
          onStaleJobLog: onStaleJobLog,
          jobLogMaxBytes: config.jobs.maxLogBytes,
          onJobLogWarning: onJobLogWarning,
          // Issue #2201: adopted detached processes ride the same settle
          // path; the cadence knob (default 0) gates still-running
          // reminders only.
          adoptedLivenessNoticeMinutes:
              config.jobs.adopted.livenessNoticeMinutes,
          onAdopt: AgentCliShellJobSettle(this).onSurvivorsAdopted,
          onAdoptedLiveness: AgentCliShellJobSettle(this).onAdoptedLiveness,
          // Issue #1408 AC1: the bench boot relocates the job-log dir via
          // FAH_JOB_LOG_DIR so nothing harness-owned lands in the graded
          // task workspace.
          jobLogDir: config.jobLogDir,
          // Issue #1408 AC2: job logs are secret-redacted at rest with the
          // same pipeline that masks tool results.
          jobLogRedactor: config.redactionPipeline == null
              ? null
              : (String text) => config.redactionPipeline!.redact(text),
        ),
        onPasswordPrompt: io.isInteractive ? answerPasswordPrompt : null,
        // Issue #1408 AC3 (review 5456649624): the same `redact:` section
        // steers the bash shape interceptor — the boot-resolved pipeline
        // config when redaction is on, a disabled config when it is off
        // (job logs raw ⇒ commands untouched). Registered secrets are
        // exempt from command rewriting so approved values materialize.
        redactionConfig:
            config.redactionPipeline?.config ??
            const RedactionConfig(enabled: false),
        approvedSecretLiterals: () =>
            config.redactionPipeline?.registeredSecrets.toSet() ?? const {},
        // gh-1835: the auto-background liveness threshold — the config key
        // (0 = kill switch) rides `waiting:` next to the other liveness
        // knobs; the bash tool converts (never restarts) at it.
        shellAutoBackgroundAfter: Duration(
          seconds: config.waiting.autoBackgroundSeconds,
        ),
        configServiceFactory: (coreEnv) =>
            ConfigService(env: coreEnv, homeDir: config.homeDir),
        memory: memory,
        onMemoryChanged: () => unawaited(refreshMemorySection()),
        scheduledMessages: scheduledMessages,
        scheduleSenderMailbox: childSenderMailbox,
        onAsk: io.isInteractive ? answerAskQuestions : null,
        onRequestSecret: io.isInteractive ? answerSecretRequest : null,
        // gh-1412: the request_secret decline path keys its credential-hunt
        // nudge on the LIVE approval mode (a runtime `/approval` switch
        // flips it without a restart).
        isUnattended: () => approval.mode == ApprovalMode.unattended,
        vision: config.visionConfig,
        transcribe: config.transcribeConfig,
        visionResolver: config.visionResolver,
        // gh-1984 AC2: the auto-route's side-call spend joins the CLI's
        // /cost meter (tokens + cost, no turn-count bump) unless the host
        // brought its own sink. Same getter the sqlite swap site rides —
        // both read-tool construction sites must share ONE default.
        onImageInspectUsage: AgentCliTools(this).readOnImageUsage,
        mediaFileReadNotes: config.mediaFileReadNotes,
        transcribeAvailable: readTranscribeAvailable,
        transcribeSessionId: () => session?.cachedId,
        media: MediaToolServices(
          modelsConfig: config.modelsConfig,
          mainApiKey: () => apiKey,
          resolveKey: resolveMediaKey,
        ),
        // gh-1844 (review): `decide` rides its own facility bundle — it
        // only needs the live main-connection accessors, not the media
        // config. GOAL #28: the mainProviderKind accessor is the BIRTH
        // capability source (the boot kind's catalog provider name); the
        // live availability rebuild re-decides from the agent's model
        // provider (the same source as the tool's call-time gate).
        decisions: DecisionsServices(
          mainApiKey: () => apiKey,
          mainProviderKind: () =>
              resolveCliProviderSpec(providerKind)?.name ?? providerKind,
        ),
        browserController: config.browserController,
        // Builder hands the decorated env (review #1230) — screenshot
        // saves clamp like every other fs-touching tool.
        saveBrowserScreenshot: saveBrowserScreenshot,
        // The CLI's plugin tools ride the declared extension surface
        // (issue #1079 slice 4): on for this shell's profile, off with a
        // named reason everywhere else — a host adopting another profile
        // declares its own extensions.
        extensions: [
          HostExtension(
            name: 'cli-plugins',
            tools: pluginTools,
            profileStates: {
              for (final profile in builtInProfiles.keys)
                profile: profile == cliProfile.name
                    ? const CapabilityOnState()
                    : const CapabilityOffState(
                        'plugin registration is a CLI-shell surface '
                        '(.fah/packages.yaml / --plugin); declare your own '
                        'extension for this host',
                      ),
            },
          ),
        ],
        obligationsClose: (id, status) => closeObligation(id, status),
        // gh-2423 C1: the MAIN agent's working-set store (the live
        // session + the session redactor); children bind their own.
        workingSet: SessionWorkingSetStore(
          openSession: () async => session,
          session: () async => session ?? (throw StateError('no session')),
          redaction: config.redactionPipeline,
          onSaved: onWorkingSetSaved,
        ),
        hubFabric: config.hubFabric,
        // Hub mail merges into the MAIN inbox — lazily, so the manager
        // (constructed inside the builder) may not exist yet.
        mainMailbox: () => subagentManager.mailboxOf('main'),
        subagents: SubagentServices(
          // gh-1742: children resolve the same registered windows the
          // CLI publishes on detection/pin (invariant 2), under the
          // same owner cap.
          contextWindowRegistry: contextWindowRegistry,
          // Issue #1829: deliverable artifacts redact through the same
          // assembled pipeline tool results pass (I3) — no new secrets
          // surface.
          deliverableRedactor: config.redactionPipeline == null
              ? null
              : (String text) => config.redactionPipeline!.redact(text),
          // gh-1956: reply auto-spill is the default delivery; the
          // kill-switch getter consults the config live, and spilled
          // artifacts persist as `deliverable_artifact` custom records so
          // a resumed session re-seeds them (AC6 — pointer survives
          // restart). The source rides the same RAW file scan as the
          // registry (side-leaf custom records are invisible to the
          // windowed boot open).
          replyAutoSpill: () => config.subagents.replyAutoSpill,
          deliverableArtifactSink: (artifact) async {
            final session = this.session;
            if (session == null) {
              // Best-effort (AC3) — but never silent (gh-1956 review): a
              // dropped row is discoverable after the fact.
              deliverableDurabilityLog?.call(
                '[deliverables] artifact row dropped: '
                'no open parent session',
              );
              return;
            }
            await session.appendCustomEntry(
              customType: deliverableArtifactRecordType,
              data: artifact,
            );
          },
          deliverableArtifactSource: () async {
            final session = this.session;
            final repo = this.repo;
            if (session == null || repo is! JsonlSessionRepo) {
              return const [];
            }
            return deliverableArtifactRows(
              repo: repo,
              parent: await session.getMetadata(),
            );
          },
          // gh-2855: oversized reports spill to a REAL file under
          // `.fah/deliverables/<sessionId>/` and the parent notice names
          // the absolute path — the same decorated env every fs-touching
          // tool rides, so a cube sandbox clamps the write like any other.
          // Null session id (pre-open spill) degrades truthfully to the
          // agent:// artifact fallback (AC4).
          deliverableFileWriter: (content, outputId) => writeDeliverableFile(
            coreToolEnv,
            session?.cachedId,
            outputId,
            content,
          ),
          // gh-2632 rework: every task child's assistant turn folds into
          // the leg's `token usage:` meter — the exit line aggregates the
          // WHOLE run (children included), not just the parent loop.
          onChildTurnUsage: runUsage.addTurn,
          homeDir: config.homeDir,
          machineName: config.machineName,
          a2a: config.a2aConfig,
          wakeProcess: _launchMailboxWake,
          // The registry persists into the parent session as
          // `subagent_registry` custom records, so a resumed session
          // rehydrates its agents. Issue #488 AC2: the snapshot is read
          // by RAW file scan (the windowed boot open drops side-leaf
          // custom records out of getEntries — the registry used to come
          // back EMPTY on every restart) and transcript-only children
          // are adopted, so task_send/task_resume address pre-restart
          // children.
          registrySink: (registry) async {
            final session = this.session;
            if (session == null) return;
            await session.appendCustomEntry(
              customType: subagentRegistryRecordType,
              data: registry,
            );
          },
          registrySource: () async {
            final session = this.session;
            final repo = this.repo;
            // Foreign repo implementations (test seams, alternate stores)
            // have no raw-scan API — degrade to an empty registry rather
            // than crash the boot cast (gh-1555 W1 tests drive exactly
            // such a repo through the picker/resume paths).
            if (session == null || repo is! JsonlSessionRepo) {
              return const [];
            }
            return subagentRegistryRows(
              repo: repo,
              parent: await session.getMetadata(),
            );
          },
          // gh-1948: task_observe resolves a RUNNING child's real session
          // file from the sessions tree — the registry handle still carries
          // the `<parentSessionId>/<id>` placeholder until the first
          // transcript flush. Same foreign-repo degradation as above.
          resolveChildSessionPath: (childId) async {
            final session = this.session;
            final repo = this.repo;
            if (session == null || repo is! JsonlSessionRepo) return null;
            return resolveChildSessionPath(
              repo: repo,
              parent: await session.getMetadata(),
              childId: childId,
            );
          },
          // Issue #383: the heartbeat rides the steering channel — the
          // getters consult the config EVERY tick, so a config rewrite
          // applies at the next digest without a restart (E6).
          notifyHeartbeat: deliverHeartbeatDigest,
          heartbeatMinutes: () => config.subagents.heartbeatMinutes,
          stallMinutes: () => config.subagents.stallMinutes,
          rolesResolver: config.modelRolesResolver,
          // Issue #439: children compact on the host's engine choice
          // (live settings override, else config, else default).
          compactionEngine:
              config.liveCompactionEngine ?? config.compactionEngine,
          // gh-2098: children ride the same `compaction:` trigger tuning
          // the main agent's gate applies. Deliberate snapshot (gh-2582
          // review r2): the effective tuning is evaluated ONCE here —
          // children spawned after a mid-session queue failover keep the
          // entry active at construction. Children are short-lived and
          // [TaskExecutor.compactionTuning] is a plain value field (not
          // the closure seam `heartbeatMinutes` is), so liveness here
          // would be a cross-executor refactor; the main session's
          // consumers read `effectiveCompactionTuning` live.
          compactionTuning: config.effectiveCompactionTuning,
          // Issue #862: the `agent.misuseBreaker` switch covers children.
          misuseBreaker: config.misuseBreaker,
          // gh-2461: the identical-call opt-out covers children too — a
          // child running a watch command needs the same escape hatch.
          identicalCallExemptTools: config.identicalCallExemptTools,
          // Real JSONL child sessions, created at child completion (fast
          // register keeps the steering race away; the transcript lands
          // when the child finishes).
          childSessionFactory: (parentId, childId) async {
            final session = await repo.create(
              JsonlSessionCreateOptions(
                cwd: env.cwd,
                metadata: {
                  'agent': 'subagent',
                  'id': childId,
                  'parent': parentId,
                  'model': agent.state.model.id,
                },
              ),
            );
            return session;
          },
          // Issue #427: the task-resume reopen of a child's session file
          // rides the same transient-ENOENT retry, logged to fa.log.
          sessionIoRetry: SessionIoRetryConfig(
            logger: logDiagnostic,
            ioTimeout: config.sessionIoTimeout,
          ),
        ),
        extRuntimeFactory: config.extRuntimeFactory,
        sessionRoot: config.sessionRoot,
      ),
    );
    cubeEnv = wired.sandboxEnv!;
    webNetworkGate = wired.networkGate;
    coreToolEnv = wired.env;
    shellJobs = wired.shellJobs!;
    cubeSource = config.cubeSource;
    // Issue #1079 slice 3: the messaging fabric, subagent manager,
    // heartbeat and the task/monitoring surface are assembled by the
    // shared builder, gated by the messagingFabric/subagents
    // capabilities. The shell keeps only its callbacks — session
    // persistence, the wake launcher, heartbeat delivery, child-session
    // minting (passed as services above).
    fabricRepository = wired.fabric!;
    fileFabric = wired.fileFabric!;
    messagesRoot = wired.messagesRoot!;
    subagentManager = wired.subagentManager!;
    a2aManager = wired.a2aManager!;
    subagentHeartbeat = wired.subagentHeartbeat!;
    taskConfig = wired.taskConfig!;
    // Issue #2226: the persisted chain state (budget spend + windows)
    // restores once the messages root exists — a restart never grants a
    // fresh budget mid-chain.
    startChainStateRestore();
    // Discover agent types from the agent roots (.fah/.agents/.claude/.github/
    // .codex) — fire-and-forget; the registry starts with built-ins and merges
    // discovered types when they arrive. Third-party roots ride the same
    // consent gate as skills.
    final agentRoots = defaultAgentRoots(cwd: env.cwd, homeDir: config.homeDir);
    unawaited(
      discoverAgentsFromRoots(agentRoots, allowedSources: skillsAllowedSources),
    );
    // Registry + agent: assembled by the shared builder (issue #1079
    // slices 2+3) — core tools, then the gated task/monitoring surface,
    // exactly the pre-conversion registration order.
    final stack = wired.buildAgentStack(
      onDuplicate: (note) {
        // Issue #862 review: a duplicate registration (e.g. a host passing
        // child-injected tools through the parent surface) must be loud.
        io.writeln(style.dim('[fah] warning: $note'));
      },
      streamFunction: this.streamFunction,
      spec: AgentWiringSpec(
        model: config.model,
        systemPrompt: config.systemPrompt ?? currentMode.systemPrompt,
        // The CLI handles empty-response retries itself with a 'continue'
        // nudge so the transcript reflects the retry explicitly.
        maxEmptyRetries: 0,
        // gh-1577: the bounded hiccup budget rides the config so hosts and
        // tests can tune N and pin the backoff.
        emptyHiccupRetries: config.emptyHiccupRetries,
        emptyHiccupBaseDelay: config.emptyHiccupBaseDelay,
        emptyHiccupMaxBackoff: config.emptyHiccupMaxBackoff,
        // Post-mortem "who held the busy row": the run idle watchdog's fire
        // lands in fa.log with the session id.
        onRunIdleTimeout: (error) =>
            logDiagnostic('RUN IDLE WATCHDOG fired sid=$logSid error=$error'),
        // Issue #1085 M3: the watchdog PAUSE (mid-run relief compaction) is
        // a visible dim note, not only a fa.log line — a quiet stretch the
        // user can now attribute.
        onRunWatchdogPaused: () => io.writeln(
          style.dim('watchdog paused — over-window compaction in progress'),
        ),
        contextWindowCap: config.contextWindowCap,
        stuckTool: config.effectiveStuckTool(),
        foregroundCall: config.foregroundCall,
        wireDump: config.wireDump,
        // Issue #387: the loop's over-window guard hands the transcript to
        // this relief before refusing — one synchronous compaction pass.
        overWindowRelief: (overWindow) => relieveOverWindow(overWindow),
        // gh-1680: adaptive per-model message-cap handling — the learned
        // cap store (persisted per (provider, modelId)) classifies a
        // provider cap-400, and the relief compacts the transcript before
        // the single retry; later runs compact pre-emptively at
        // `cap − margin` (the auto-compactor's additive message trigger).
        messageCapPolicy: messageCapPolicy,
        messageCapRelief: (overCap) => relieveMessageCap(overCap),
        // Issue #862: tool-misuse circuit breaker (off switch:
        // `agent.misuseBreaker: false`).
        toolMisuseBreaker: config.misuseBreaker ? ToolMisuseBreaker() : null,
        // gh-2461: the identical-call loop guard's per-call-site opt-out
        // (`agent.identicalCallExemptTools`).
        identicalCallExemptTools: config.identicalCallExemptTools,
      ),
    );
    toolRegistry = stack.registry;
    agent = stack.agent;
    final seededCalibration = config.initialOverheadCalibration;
    if (seededCalibration != null) {
      agent.state.overheadCalibration = seededCalibration;
    }
    // Issue #1786: the one-key accept + the watchdog's escalate rung call
    // into the loop's budget ladder through these controls.
    agent.foregroundBudgetControls = foregroundBudgetControls;
    // gh-1556: the session deadline's per-turn budget line rides every
    // LLM request payload while armed (`time-left: 5min`); unarmed keeps
    // the request byte-for-byte (the provider returns null).
    agent.budgetLineProvider = deadline.budgetLine;
    // gh-1602: the provider ladder's rate-limit retries are bounded by
    // the SAME one session deadline — a retry sleep never crosses the
    // deadline minus its wrap-up margin, so a quota blip cannot eat the
    // window reserved for the wrap-up answer. Unarmed keeps the ladder
    // bounded only by its attempt budget.
    transientRetryDeadlineLeft = () =>
        deadline.isArmed ? Duration(milliseconds: deadline.remainingMs) : null;
    // The FinalizeGate (gh-1412, attendance-corrected gh-1516): headless
    // sessions only — `fa -p`, the bench — the run being actually
    // UNATTENDED. The approval mode is a permission policy, never an
    // attendance signal: an interactive TUI in autopilot has a human
    // watching every turn and stays gate-free. The loop parses the final
    // answer's `task-ledger` block and the CLI persists it as a hidden
    // `task_ledger` session record.
    //
    // gh-1516 review: `fa wire-serve` also runs unattended but
    // DELIBERATELY stays gate-free — its wire clients drive their own
    // supervision/verification loop, and keying `headlessRun` on for the
    // serve would flip every other headless-only behavior with it
    // (prompt contract, aborted-partial persistence, …). If wire runs
    // should grow near-miss telemetry, thread a dedicated signal rather
    // than reusing `headlessRun`.
    agent.finalizeGate = config.headlessRun;
    // The main agent's inbox in the messaging fabric: messages from
    // children (agent_message to "main") and from other Fa instances
    // sharing the messaging root arrive at turn boundaries.
    agent.externalSteeringSource = mainInboxMessages;
    // Non-draining probe for the same inbox: mid-run mail also triggers the
    // tool phase's soft-yield so a long bash/task call does not delay it.
    agent.externalSteeringProbe = mainInboxProbe;
    // Issue #1923 AC4: the loop's steering-interrupt notices (queued /
    // delivered) surface as visible transcript lines, same warning styling
    // as the stall lines in agent_cli_steering.dart. The loop pins the
    // wording — print verbatim.
    agent.onSteeringInterruptNotice = (line) {
      io.writeln(tuiWarning(line));
    };
    // Model roles: when the default role resolves, the agent runs through
    // the resolver's fallback stream (rotation/failover per provider call).
    // A resolver without a default role leaves the legacy wiring in place
    // and only serves auxiliary roles (e.g. smol for compaction).
    final rolesResolver = config.modelRolesResolver;
    if (rolesResolver != null) {
      rolesResolver.onNotice = onRolesNotice;
      rolesResolver.sessionId = () => session?.cachedId;
      if (rolesResolver.resolveRole(defaultModelRole) != null) {
        rolesResolver.applyToAgent(agent);
        this.streamFunction = agent.streamFunction;
        rolesDriven = true;
      }
    }
    // Provider queue (issue #418): when set, it REPLACES the main-model
    // resolution — the default role runs through the queue's sticky-cursor
    // failover stream. Auxiliary roles (smol/slow/plan) keep their own
    // chains; /model and /provider stay functional for everything else.
    final queueRuntime = config.providersQueueRuntime;
    if (queueRuntime != null) {
      agent.streamFunction = queueRuntime.streamFunction.call;
      agent.state.model = queueRuntime.streamFunction.currentModel;
      // gh-2584 AC5: the active entry's explicit contextWindow pins the
      // window — publish at wiring so children spawned before any
      // `/models` refresh (and the ctx meter) ride the pinned window.
      publishQueueWindowPin(queueRuntime);
      // gh-1617 review r2: a mid-run queue failover (sticky-cursor /
      // cooldown move) must re-sync the display model exactly like the
      // roles lane's `onRolesNotice` does — the watchdog's arm-time
      // window reads `agent.state.model`, so a stale entry would keep
      // the OLD entry's streamIdleTimeoutMs patience while the new entry
      // streams (gh-1398 lets queue entries carry per-entry windows).
      queueRuntime.addNoticeListener((notice) {
        agent.state.model = queueRuntime.streamFunction.currentModel;
        // The NEW entry's pin rides the same way (gh-2584 AC5): a
        // failover onto a pinned entry keeps children on the pin. The
        // republish is unconditional, but the LINE is a switch marker
        // (gh-2598 review r2) — it names the window only on a genuine
        // failover, never on retry/rotation notices.
        publishQueueWindowPin(
          queueRuntime,
          announce: notice.kind == FallbackNoticeKind.modelFallback,
        );
      });
      this.streamFunction = agent.streamFunction;
      rolesDriven = true;
    }
    approval = ApprovalManager(
      mode: config.approvalMode,
      alwaysAllow: config.alwaysAllowTools,
      // Non-interactive input (piped) gets no prompt callback: prompt-policy
      // calls are then denied with a "no approval UI" reason (safe default).
      prompt: io.isInteractive ? promptForApproval : null,
    );
    attachApproval(agent, approval);
    // Layered redaction (issue #24): the host assembles the pipeline from
    // the `redact:` config + this process's secrets; hooks mask tool
    // results before they reach the transcript/session and deny
    // credential-file reads in blockMode. The legacy SecretRedactor exact
    // masking keeps running alongside (attached lazily on runtime tokens).
    if (config.redactionPipeline != null) {
      attachRedactionPipeline(agent, config.redactionPipeline!);
      // gh-2476 review: the provider payload capture surfaces (non-200
      // bodies, finish-reason / SSE error detail) honor the session
      // pipeline too — registered exact-value secrets mask in provider
      // error payloads, not only on tool I/O. The tear-off reads the
      // pipeline's live state (`config` swaps + `registerSecret` on the
      // SAME instance the settings flow reloads), so the seam stays in
      // sync with no further bookkeeping.
      providerPayloadRedactor = config.redactionPipeline!.redact;
    }
    attachSpillWiring();
    // Busy-row honesty: name the executing tool ('Running bash…') instead
    // of leaving a stale 'Compacting context…' label over long tool calls.
    attachToolPhaseLabels(agent, (phase) => pushBusyPhase(phase));
    // Issue #735: tool children share the session tty and can silently
    // re-enable IXON — Ctrl+S then freezes output as XOFF and never
    // reaches the agent as steering. Re-assert the raw-mode input flags
    // after every foreground tool phase; a drift note names the child.
    // OWNERSHIP GATE: only the TUI owns raw mode on the session tty. The
    // interactive line REPL and `fa -p` run cooked — icrnl/ixon are
    // SUPPOSED to be on there, and clearing them kills Enter (no CR→NL
    // in canonical mode) with nothing restoring them (PR review
    // PRRT_kwDOTXdlLc6kMBZH). The gate also covers injected-runner
    // seams: line-mode tests must observe zero probes.
    termiosGuard = TermiosGuard(
      runner: config.sttyRunner,
      hasTerminal: () => this.useTui,
    );
    attachTermiosGuard(agent, termiosGuard, onDrift: noteTermiosDrift);
    checkpoints = CheckpointRewindController(
      agent: agent,
      sink: CheckpointSessionSink(
        session: () => session,
        persistedMessageCount: () => persistedCount,
        persistMessage: persistOneMessage,
      ),
      // The rewind prunes the transcript after persisting the detour itself;
      // realign the batch-persistence cursor with the pruned count.
      onRewindApplied: (messageCount) => persistedCount = messageCount,
      // gh-1425 AC4: a user turn that auto-closes a checkpoint restores the
      // full detour history live — the budget guard caps it (same window −
      // reserve budget as the boot cap) before the next request.
      onAutoClose: guardCheckpointRestoreBudget,
    );
    // Register after agent construction (the controller needs the agent);
    // the registry's executor consults the live registry, while the agent's
    // tool list was seeded at construction and needs the explicit update.
    toolRegistry.registerAll(checkpoints.tools);
    _compactExpand = CompactExpandController(
      agent: agent,
      session: () => session,
    );
    toolRegistry.register(_compactExpand.tool);
    // Session-wide archive search (issue #1380 A2): registered under the
    // same always-registered graceful contract as ask/request_secret —
    // the search degrades to an honest cannot-search result when no
    // session file backs the host.
    toolRegistry.register(sessionSearchTool(search: searchSessionArchive));
    // Pending-wait obligations (issue #1380 AC5): a successful
    // schedule_message arms a timer — the ledger learns why it exists.
    attachObligationPendingWaits();
    agent.state.tools = toolRegistry.tools;
    // Capability-gated availability (issue #19): the gate hides/restores
    // tools per the tools: scope stack and tombstones disabled calls; the
    // rebuild (async config reads) applies the startup resolution.
    toolGroupsById = AgentCliTools(this).toolGroups();
    toolGate = ToolAvailabilityGate(toolsById: toolGroupsById);
    agent.toolExecutor = toolGate.wrapExecutor(agent.toolExecutor);
    // GOAL #28 (review round 2): a direct call to a deferred tool routes
    // to the deferred-mount path — mount live, call proceeds natively.
    agent.missingToolResolver = (name) =>
        AgentCliTools(this).resolveDeferredToolForCall(name);
    unawaited(AgentCliTools(this).rebuildToolAvailability());
    agent.subscribe(onAgentEvent);
    // MCP: late tool (re)registration and prompt updates flow through the
    // manager's change callback; servers connect in the background.
    final mcpManager = mcp.manager;
    if (mcpManager != null) {
      mcpManager.onChanged = onMcpChanged;
      mcpManager.start();
    }
    // JS extensions (issue #32): connect in the background like MCP. The
    // microtask keeps hook-attach order correct: approval + redaction are
    // wrapped above, so the JS hooks land OUTERMOST and run last.
    scheduleMicrotask(() => unawaited(initJsExtensions()));
    // Browser bridge liveness: an extension pairing or dropping flips the
    // browser capability floor, so rebuild availability (same path as
    // /tools reload — re-resolves scopes, re-applies, rebuilds the prompt).
    config.browserController?.onAvailabilityChanged = (_) {
      unawaited(AgentCliTools(this).rebuildToolAvailability());
    };
    final ttsrConfig = config.ttsr;
    if (ttsrConfig != null && ttsrConfig.settings.enabled) {
      final manager = TtsrManager(settings: ttsrConfig.settings);
      for (final rule in ttsrConfig.rules) {
        manager.addRule(rule);
      }
      for (final warning in manager.warnings) {
        io.writeln('[ttsr] $warning');
      }
      if (manager.hasRules()) {
        ttsr = TtsrController(
          agent: agent,
          manager: manager,
          sink: TtsrSessionSink(
            session: () => session,
            persistedMessageCount: () => persistedCount,
            persistMessage: persistOneMessage,
            persistInjection: persistTtsrInjection,
          ),
          onRewindApplied: (messageCount) => persistedCount = messageCount,
          onTriggered: (rules) => io.writeln(
            '[ttsr] rule violation: '
            '${rules.map((rule) => rule.name).join(', ')} — retrying',
          ),
          onWarning: (message) => io.writeln('[ttsr] $message'),
        );
      }
    }
    // If the startup provider/model/baseUrl triple points to a saved CodeMie
    // SSO custom provider, wire cookie-header auth instead of sending the
    // stored cookie as an Authorization: Bearer token.
    restoreCodeMieCookieAuthIfNeeded();
  }

  /// The static configuration.
  final AgentCliConfig config;

  /// Mutable wrapper around [env]. Its cwd is updated when the user
  /// switches to a session that was created in another project folder, so
  /// tools (read/edit/bash) operate in the session's directory without
  /// restarting the process.
  @internal
  late final CwdOverrideEnv env;

  /// Terminal IO.
  final CliIO io;

  /// The input prompt written when the agent is idle.
  final String prompt;

  /// The host environment (bin/fah passes `Platform.environment`), read
  /// for NO_COLOR / TERM / COLORTERM theme-profile detection (issue #279).
  final Map<String, String> environment;

  /// Built-in agent modes. Rebuilt when the effective cwd changes so the
  /// system prompt's project context follows the active session.
  @internal
  late Map<String, AgentMode> modes;

  /// The provider stream backing runs and (legacy) compaction. Mutable:
  /// model-roles wiring and `/model`/`/provider` switches replace it.
  @internal
  late StreamFunction streamFunction;

  /// The live provider adapter kind and API key. Initialized from
  /// [AgentCliConfig.providerKind]/[AgentCliConfig.apiKey]; a `/provider`
  /// switch replaces them (the `/models` fetch and the banner key-status
  /// line read the live values, the executable persists [providerKind]).
  @internal
  late String providerKind;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late String apiKey;

  /// Whether the live key came from an explicit `/provider` token (the key
  /// status line then reads "provided" instead of naming an env var).
  @internal
  var explicitToken = false;

  /// Removes a saved custom provider from the registry (the `/provider`
  /// picker's Delete action). Clears the active-entry marker when needed and
  /// notifies [AgentCliConfig.onProviderChanged] so the host persists the
  /// registry — deletion never switches the active model, so without the
  /// notification the deletion silently vanished on restart.
  Future<void> removeProvider(CustomProviderEntry entry) async {
    final registry = config.customProviders;
    if (registry == null) return;
    registry.entries.removeWhere((e) => e.name == entry.name);
    if (activeCustomName == entry.name) activeCustomName = null;
    io.writeln('deleted provider ${entry.name}');
    await config.onProviderChanged?.call(providerKind, apiKey);
  }

  /// The `task` tool's session config: child tool surface, stream wiring,
  /// and the background [TaskJobManager] whose completions are injected
  /// back into the parent conversation (omp's async-result flow).
  @internal
  late final TaskToolConfig taskConfig;

  /// The session's background shell jobs (`bash background: true` and
  /// steer-yielded foreground commands); settle notifications are injected
  /// like task-job completions.
  @internal
  late final ShellJobRegistry shellJobs;

  /// Issue #735: re-asserts the raw-mode tty input flags after every
  /// foreground tool phase (children sharing the tty can re-enable IXON,
  /// which eats Ctrl+S as XOFF and freezes output). Never throws; no-ops
  /// without a terminal. Exposed for the hidden `/termios` command.
  @internal
  late final TermiosGuard termiosGuard;

  /// The sandboxed view over [env]: clamps filesystem and shell operations
  /// to the active cube (`null` = passthrough). `/cube` manages it live.
  @internal
  late final SandboxedExecutionEnv cubeEnv;

  /// Web-egress gate for the web tools (issue #682), derived by the host
  /// wiring builder from the live sandbox spec: `/cube use` / `/cube off`
  /// are honored by the next web tool call; null spec (no cube) is
  /// allow-all. Null only when the profile wires no sandbox.
  @internal
  late final CubeNetworkGate? webNetworkGate;

  /// Where the active cube came from — a manifest path or a cube name;
  /// `/cube reload` re-resolves it. Set at boot (config) and by
  /// `/cube use`; never cleared by `/cube off` (a reload re-applies it).
  @internal
  String? cubeSource;

  /// Whether the remembered source was activated with `--allow-degrade`
  /// via an explicit `/cube use` (SEC-05: policy-degrade opt-in for
  /// kernel specs); `/cube reload` re-applies it to the re-resolved
  /// spec. Only `/cube use` sets it — a settings-hub selection resets
  /// it, so a degrade can never leak into another source.
  @internal
  bool cubeUseAllowDegrade = false;

  /// The last fetched [DapHubSnapshot] — rendered by the settings hub's
  /// DAP / Hub row and the `/settings` summary, refreshed before each
  /// render and at the top of the DAP flow. Null until fetched or when no
  /// hub wiring exists ([AgentCliConfig.dapHubState]).
  @internal
  DapHubSnapshot? dapHubSnapshot;

  /// Retained-subagent registry (Phase 3a): tracks every spawned child so
  /// `task_status`/`task_observe`/`task_send` work after completion.

  /// [MailboxWakeLauncher] wiring: spawns a detached headless run of the
  /// target session (`nohup <exe> --session <name> "<prompt>" &`) in the
  /// target's cwd. The headless turn drains the inbox fabric as user
  /// messages; the session JSONL is shared, so a later interactive
  /// `fa --session <name>` resumes that transcript. Returns an error text
  /// or null on success. Delegates to [launchMailboxWake], which verifies
  /// the cwd exists first (gh-1744 — a lossy decoded slug must not become
  /// a ProcessException).
  Future<String?> _launchMailboxWake({
    required String cwd,
    required String sessionId,
    String? sessionName,
  }) => launchMailboxWake(
    env: env,
    wakeExecutable: config.wakeExecutable,
    cwd: cwd,
    sessionId: sessionId,
    sessionName: sessionName,
  );

  /// Internal: shared across the agent_cli facade files. Tear-off of the
  /// private wrapper above (the public top-level [launchMailboxWake] owns
  /// the plain name, so the slot-style alias avoids shadowing it).
  @internal
  CliNetworkSessionWakeLauncher get mailboxWakeLauncher => _launchMailboxWake;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final SubagentManager subagentManager;

  /// The background-subagent heartbeat (issue #383): periodic status
  /// digests + loud stall flags, delivered through the same steer/wake
  /// path as completion notices.
  @internal
  late final SubagentHeartbeat subagentHeartbeat;

  /// The FILE fabric layer — re-pointed when session storage falls back to
  /// a different root so the mailboxes follow the sessions.
  @internal
  late final SwappableMessagingRepository fileFabric;

  /// The shared fabric: the file inboxes, or the hub-primary composite
  /// when a hub fabric is injected (issue #27).
  @internal
  late final MessagingRepository fabricRepository;

  /// The launch-cwd messaging root (also backs scheduled messages).
  @internal
  late final String messagesRoot;

  /// The ownership lease held for the current session (its sidecar path),
  /// or null when driving unleased (no store / unenforced backend).
  @internal
  String? heldLeasePath;

  /// The viewer attachment when this instance opened a leased session.
  @internal
  ViewerAttachment? viewer;

  /// The live presence row for the session this instance is DRIVING —
  /// re-registered when [/session] switches (a viewer keeps no row).
  @internal
  ({SessionPresenceStore store, String sessionId})? livePresence;

  /// Per-process lease identity (E3): pid recycling across restarts
  /// cannot impersonate a dead owner because this differs.
  @internal
  late final String leaseBootId = FileSessionLeaseStore.newBootId();

  /// The two-phase open (gh-2764 AC1): the resumed session loaded with
  /// its resume-cap DEFERRED — the cap (an owner effect: LM pass, trim
  /// receipt, compaction records) runs only after the lease claim, and
  /// never for a viewer. [capResumedContextIfOwner] consumes this.
  @internal
  bool resumeCapPending = false;

  /// The two-phase open's other deferred owner effect (gh-2889): the
  /// restore model-binding record the resume WOULD append to the session.
  /// A session write may not land before the lease claim proves this boot
  /// owns the session — a viewer boot appends zero bytes (gh-2764 AC3).
  /// [commitRestoredModelChangeIfOwner] consumes it right after the claim.
  @internal
  ({String provider, String modelId, String? baseUrl, String? customProvider})?
  pendingRestoreModelChange;

  /// Consecutive lease-heartbeat IO failures (#2257): the alarm counter —
  /// a hiccup keeps ownership and retries; persistence re-alarms every
  /// [leaseBeatAlarmEvery] failed beats without demoting. Zeroed on
  /// every renewed or lost beat.
  @internal
  int leaseBeatFailures = 0;

  /// The unawaited inbox-tick heartbeat must not pile up behind a stalled
  /// sidecar read. Besides bounding IO, this serializes the lost-lease
  /// demotion so queued beats cannot replace (and leak) a live viewer.
  @internal
  bool leaseBeatInFlight = false;

  /// The persisted wake receipts for scheduled mail (gh-1180 AC4): every
  /// wake_attempted / turn_started / wake_refused lands here so a
  /// post-mortem can tell "timer never fired" from "wake refused". A
  /// non-nullable `late final` created alongside the queue (review: the
  /// production wake path is load-bearing on this log — it must never be
  /// null because a lazy initializer has not run yet); the
  /// `@visibleForTesting` getter below is the seam, mirroring the app
  /// host's shape.
  @internal
  late final ScheduledReceiptLog scheduledReceipts = newScheduledReceipts();

  /// Persisted delayed messages (`schedule_message`): pending records live
  /// under `<messagesRoot>/_scheduled/` and are delivered into the
  /// agent's own inbox when due, where the idle-wake starts a turn.
  @internal
  late final ScheduledMessageQueue scheduledMessages = newScheduledMessages();

  /// The visible-waiting layer (issue #450): waiter aggregate, TUI waiting
  /// row push, waiting heartbeat, restart honesty, headless semantics.
  @internal
  late final WaitingCoordinator waiting = WaitingCoordinator(this);

  /// The subagent status board (gh-1415): composes the retained-subagent
  /// handles into [SubagentStatusRecord]s, keeps the [TaskBoardRegion]
  /// lifecycle, and pushes the TUI's live rows (1 Hz ticker while a row is
  /// live). TUI-only — headless/line mode stay untouched.
  @internal
  late final SubagentBoardCoordinator subagentBoard = SubagentBoardCoordinator(
    this,
  );

  /// Clock seam for the waiting layer (issue #450 tests): the heartbeat
  /// cadence, the waiting-since elapsed, and the `--wait-for-jobs` loop
  /// read this instead of [DateTime.now] directly.
  @internal
  final DateTime Function() waitingClock;

  /// Sleep seam for the `--wait-for-jobs` loop — tests advance the fake
  /// waiting clock through it instead of really sleeping.
  @internal
  final Future<void> Function(Duration) waitingSleep;

  /// Clock seam for the ledger persist windows (gh-1590 tests): the
  /// `shell_job_registry` / `obligations_ledger` throttles read this
  /// instead of [DateTime.now], so a test can pin the window (frozen
  /// clock) and make record-count pins deterministic — a CI stall
  /// cannot open a second window mid-test. Null = wall clock.
  final DateTime Function()? ledgerClock;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final A2aManager a2aManager;

  /// Agent types discovered from `.fah/agents/` + `.agents/agents/`.
  @internal
  List<TaskAgentDefinition> discoveredAgents = const [];

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final Agent agent;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final ApprovalManager approval;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final ToolRegistry toolRegistry;

  /// The session deadline clock (gh-1556) — the ONE wall-clock budget
  /// source this session projects: the per-turn `time-left:` request line,
  /// the one-shot wrap-up steering notices, the TUI countdown chip, and
  /// the `FA_DEADLINE_EPOCH_MS` bash env var. Lives on the config's
  /// instance (injected by tests with a fake clock; built live otherwise)
  /// so env < flag < `/timer` all write the same value.
  @internal
  final SessionDeadline deadline;

  /// Capability-gated tool availability (issue #19) — state for the
  /// `agent_cli_tools.dart` extension: the static tool set grouped by
  /// availability id (the `read` group entry swaps in place on sqlite
  /// toggles so the gate always re-registers the current variant), the
  /// enforcing gate (one per CLI — the wrapped executor captures it), the
  /// shared read/edit hashline snapshot store, the tools' execution env,
  /// and the scope caches.
  @internal
  late final Map<String, List<AgentTool>> toolGroupsById;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final ToolAvailabilityGate toolGate;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final HashlineSnapshotStore snapshotStore;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final ExecutionEnv coreToolEnv;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final ToolsWiringState toolsWiring = ToolsWiringState();

  /// The LIVE tool-load preset (issue #680): [AgentCliConfig.loadMode] at
  /// boot; the settings hub's load-mode flow re-assigns it and rebuilds
  /// availability, so a mid-session switch recomposes the schema+prompt.
  @internal
  AgentLoadMode liveLoadMode = AgentLoadMode.defaultMode;

  /// Long-term memory controller (project + user scope stores). Always
  /// constructed; search is disabled when no LLM provider is injected.
  @internal
  late final MemoryController memory;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late final CheckpointRewindController checkpoints;

  /// The `compact_expand` controller (issue #148): per-turn expand budget
  /// reset + tool binding to the LIVE session.
  late final CompactExpandController _compactExpand;

  /// Internal: shared across the agent_cli facade files.
  @internal
  TtsrController? ttsr;

  /// The aggregated image-drop latch (issue #1889): one user-facing notice
  /// per meaningful drop-situation change; `/images` renders its last
  /// report. Fresh instance = new-session/resume re-latches once (R4);
  /// `/reset` clears it explicitly.
  final ImageDropUx imageDropUx = ImageDropUx();

  /// Internal: shared across the agent_cli facade files.
  @internal
  final Style style;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final bool useTui;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final String version;

  /// The markdown→terminal policy every non-TUI surface renders assistant
  /// text through at message end (issue #774). Defaults to raw
  /// passthrough; bin/fah resolves TTY/color/width for the real surfaces.
  @internal
  final MarkdownSurface markdownSurface;

  /// The workflow-log-fidelity face for this run (gh-1433): TUI /
  /// interactive line / headless log. Resolved once from the constructor
  /// facts — the pure module is the test seam.
  late final LogFidelityFace _logFace = resolveLogFidelityFace(
    useTui: useTui,
    headlessRun: config.headlessRun,
  );

  /// The workflow-log-fidelity render defaults for this run (gh-1433):
  /// whether thinking deltas render dimmed and live, and whether text
  /// streams live (the buffered-answer path never applies).
  @internal
  late final LogFidelity logFidelity = resolveLogFidelity(
    face: _logFace,
    streamThinkingSetting: config.streamThinking,
    noStreamThinking: config.noStreamThinking,
    envFidelity: environment[logFidelityEnvKey],
  );

  /// Whether this run drives the workflow-log face (gh-1433): a headless
  /// run — `fa -p`, CI, bench, parent-CLI capture — has no repaintable
  /// UI, so the log IS the UI. The post-hoc reader gets the full
  /// narrative (thinking, prose, tools) in positional order.
  @internal
  bool get logIsUi => _logFace == LogFidelityFace.log;

  /// The streamed answer of the current assistant message on non-TUI
  /// surfaces (issue #774): line mode and headless cannot repaint, so the
  /// message buffers here and renders once, whole, at message end.
  @internal
  final StringBuffer assistantText = StringBuffer();

  /// gh-2472: the streaming echo-hygiene filter — the model-facing `m<N>`
  /// record tags a reply echoes are classified at LINE boundaries and
  /// never reach the user-facing output, even when the tag's bytes split
  /// across deltas. Fed by `onTextDelta` (approval_commands.dart);
  /// flushed at message end.
  @internal
  final RecordTagEchoStreamFilter recordTagEcho = RecordTagEchoStreamFilter();

  /// The open THINKING window (gh-1933 AC4): on the TUI chrome face the
  /// per-delta dim stream is replaced by ONE collapsed `> Thought for Ns`
  /// row — the deltas buffer here, the window opens at the first thinking
  /// delta and closes (emitting the row, duration = the streamed window)
  /// at the first answer/tool-call delta or message end. Null = closed.
  /// `tail` is the bounded preview source (gh-2851 AC1): the last
  /// [previewTailChars] chars of the buffer, kept alongside so the live
  /// region never re-wraps a growing buffer (bounded cadence, no
  /// quadratic render).
  @internal
  ({DateTime startedAt, StringBuffer buffer, String tail})? thinkingWindow;

  /// One `Preparing <tool> [· detail]` row per in-flight model-phase tool
  /// call (tool-call id → row), pushed into the TUI live progress region
  /// (gh-2851 AC4). TUI-only: entries land at ToolCallStart / first
  /// ToolCallDelta, re-render at ToolCallEnd (args complete), and are
  /// consumed at the call's execution start (the running card takes
  /// over); message lifecycle edges clear leftovers.
  @internal
  final Map<String, String> tuiPreparingRows = {};

  /// The AC3 post-tool_use narration holds (gh-1433): once the current
  /// message streams a tool-call block, its later text deltas are
  /// post-call narration — each tool-call block opens a segment, deltas
  /// append to the newest one, and a segment flushes after ITS call's
  /// result row. A 2+ tool-call message therefore keeps positional
  /// order (text → tool line → result → narration → result → …)
  /// instead of draining every segment after the first result. Live
  /// faces only; the TUI keeps today's behavior. (State lives on the
  /// class — the render methods are an extension.)
  @internal
  final List<PostToolNarrationHold> postToolHolds = <PostToolNarrationHold>[];

  /// The E1 leading-whitespace hold (gh-1433): whitespace-only deltas
  /// before the first real text hold here so a whitespace-only narration
  /// block never paints a stray blank line into the log. Flushed (and
  /// dropped when still whitespace-only) at the first real delta or at
  /// message end.
  @internal
  StringBuffer? whitespaceHold;

  /// Whether the default role resolved and drives the agent (roles mode).
  /// The banner's key-status line reads env var names from the live model's
  /// provider then; legacy mode reads them from the provider kind.
  @internal
  var rolesDriven = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final usage = UsageAccumulator();

  /// The per-leg token-usage meter (gh-2632): every finished assistant
  /// turn and every rendered compaction marker folds here — session
  /// switches reset [usage] but NOT this leg-level meter — and the exit
  /// paths print it as the one-line `token usage:` economics record.
  /// Internal: shared across the agent_cli facade files.
  @internal
  final runUsage = RunUsageMeter();

  // GOAL #2394 (D8/D9): the post-run soft trigger's hysteresis and the
  // `compacting` gate; the compaction extension tunes and reads it.
  /// Internal: shared across the agent_cli facade files.
  @internal
  final handOverTrigger = HandOverTriggerState();

  /// gh-1762: the live token-rate meter — fed by the agent event tap
  /// (text/thinking/tool-call-arg deltas + per-response usage), read by
  /// the band snapshot and the classic footer. `ledgerClock` keeps the
  /// rate exact on a scripted clock in tests; the window comes from
  /// `tui.statusLine.rateWindowMs` (default 5000).
  @internal
  late final LiveTokenRateMeter meter = LiveTokenRateMeter(
    now: ledgerClock ?? DateTime.now,
    windowMs: config.statusLine?.rateWindowMs ?? kDefaultRateWindowMs,
  );

  // Issue #277 hub driver state (see agent_hub_cli.dart): the projection
  // accumulates running spans; the panel log keeps deferred (btw) history;
  // lazy subscriptions keep task-block rendering for hub-less sessions.
  /// Internal: shared across the agent_cli facade files.
  @internal
  final AgentHubProjection hubProjection = AgentHubProjection();

  /// Internal: shared across the agent_cli facade files.
  @internal
  final DeferredPanelLog hubPanels = DeferredPanelLog();

  /// Issue #429: per-session background-job board (truthful phases,
  /// per-turn collapse, reload records) — replaced wholesale on resume.
  @internal
  ShellJobBoard jobBoard = ShellJobBoard();

  /// gh-1073: suppresses byte-identical `shell_job_registry` snapshot
  /// appends (reset in `rehydrateJobBoard` on every session load).
  @internal
  final LedgerSnapshotDeduper jobBoardPersistDeduper = LedgerSnapshotDeduper();

  /// gh-1590: bounds WHEN `shell_job_registry` snapshots may append —
  /// mutations inside the persist window coalesce behind one snapshot
  /// plus a trailing flush, so N board state changes no longer append N
  /// full records (only the latest snapshot is ever read on resume).
  /// Reset in `rehydrateJobBoard` next to the deduper; flushed and
  /// disarmed by `flushJobBoardPersist` at run finalize / teardown.
  @internal
  late final LedgerSnapshotThrottle jobBoardPersistThrottle =
      LedgerSnapshotThrottle(
        clock: ledgerClock,
        onFlushDue: () => unawaited(persistJobBoard()),
      );

  /// gh-1622: the live ids of the last PERSISTED `shell_job_registry`
  /// snapshot. A live-set GROWTH (a background job started) bypasses the
  /// persist window in `persistJobBoard` — a crash inside the window
  /// skips both the trailing flush and the shutdown flush, and the file
  /// must never trail the board's live set or the resume-lost count
  /// undercounts (observed: "1 background task lost" for 5 live jobs).
  /// Null until the first append; reset next to the deduper in
  /// `rehydrateJobBoard`.
  @internal
  Set<String>? jobBoardPersistedLiveIds;

  /// gh-1590 (review IMPORTANT): bounds WHEN `obligations_ledger`
  /// snapshots may append — the per-message ingest coalesces inside the
  /// persist window behind the trailing flush (a classifying message
  /// used to append one full snapshot, each re-serializing every entry).
  /// Deliberate writes (`obligation_mark_done`, pending-wait records)
  /// bypass the window. Reset in `obligationsWriterFor` next to the
  /// writer swap; flushed and disarmed by `flushObligationsLedger` at
  /// run finalize / teardown.
  @internal
  late final LedgerSnapshotThrottle obligationsPersistThrottle =
      LedgerSnapshotThrottle(
        clock: ledgerClock,
        onFlushDue: () => unawaited(flushCoalescedObligations()),
      );

  /// gh-1590: suppresses byte-identical `obligations_ledger` snapshot
  /// appends — without it every no-ledger session would grow one
  /// identical snapshot per teardown flush. Reset next to the throttle.
  @internal
  final LedgerSnapshotDeduper obligationsPersistDeduper =
      LedgerSnapshotDeduper();

  /// The obligations ledger writer (issue #1380 A1) and the session it was
  /// rehydrated from: cumulative in-memory state reloaded from the
  /// session's latest `obligations_ledger` snapshot, swapped lazily when
  /// the session switches (see `obligationsWriterFor`).
  @internal
  ObligationsLedgerWriter? obligationsWriter;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Session? obligationsWriterSession;

  /// Registry-persist serialization tail (issue #539; see `persistJobBoard` in the driver).
  @internal
  Future<void> persistChain = Future.value();

  /// Internal: shared across the agent_cli facade files.
  @internal
  final DateTime hubMainStartedAt = DateTime.now();

  /// Internal: shared across the agent_cli facade files.
  @internal
  String? hubTranscriptId;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Timer? hubFollowTimer;

  /// Internal: shared across the agent_cli facade files.
  @internal
  StreamSubscription<dynamic>? hubSubagentEventsSub;

  /// Internal: shared across the agent_cli facade files.
  @internal
  StreamSubscription<dynamic>? hubTaskStartsSub;

  /// The subagent status board's registry-event subscription (gh-1415);
  /// cancelled in [teardownAfterRepl] with the ticker's dispose.
  @internal
  StreamSubscription<dynamic>? subagentBoardSub;

  /// Hub tree `mail:N` marker counts (async peek → refresh-only re-push
  /// by the driver extension, which cannot hold fields — state here).
  @internal
  final Map<String, int> hubMailCounts = <String, int>{};

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool hubMailRefreshInFlight = false;

  // Issue #437 steering delivery: a steer persists at accept and queues
  // here until the loop merges it at a step boundary (identity match) or
  // the settle leftover drops it; wake paths deliver recovered records.
  /// Internal: shared across the agent_cli facade files.
  @internal
  final List<PendingSteering> pendingSteering = [];

  /// Last agent event time — the run heartbeat. A busy run silent past
  /// `config.steeringStaleAfter` looks wedged: steering flips to `dead`.
  @internal
  DateTime? lastAgentEventAt;

  /// Set when the loop aborted an unproductive provider attempt to deliver
  /// pending steering (issue #1923): the aborted stop that follows is the
  /// loop's own resubmit trigger, not a failure — no `aborted:` line.
  @internal
  bool steeringAbortPending = false;

  /// Recovered steering from the previous session (persisted-but-
  /// unconsumed records), awaiting the idle wake; null once delivered.
  @internal
  List<({String recordId, String text, DeferredPanel panel})>?
  recoveredSteering;

  /// Guards the recovery wake against the settle-gap re-entry (mirrors
  /// `inboxWakeRunning`).
  @internal
  bool steeringWakeRunning = false;

  /// Hard bounds for the compaction-time memory extraction (see
  /// `runAutoCompact`): cancel the extraction stream after 90s, and
  /// force-skip after 120s even if the cancel didn't land.
  @internal
  static const memoryExtractionDeadline = Duration(seconds: 90);

  /// Internal: shared across the agent_cli facade files.
  @internal
  static const memoryExtractionHardCap = Duration(seconds: 120);

  /// Memoized settled-part context estimate for the status line
  /// (see `liveContextTokens` in approval_commands.dart): keyed on the
  /// transcript length + last message instance — never on stream content.
  @internal
  final SettledContextEstimate ctxEstimate = SettledContextEstimate();

  /// The warm-switch resumed-context cache (gh-1734): a session whose
  /// file is unchanged since its last open in this process reuses the
  /// built context instead of re-paying the projection walk on every
  /// switch. Keyed (path, size, mtime), LRU-bounded; invalidated from
  /// outside by any file change (the stat fingerprint misses).
  @internal
  final ResumedContextCache resumedContextCache = ResumedContextCache();

  /// Memo fields for the status line's request overhead (system prompt +
  /// tool schemas, [estimateRequestOverheadTokens] — the method lives in
  /// approval_commands.dart next to its only caller): keyed on the prompt
  /// instance and the tool ELEMENT identities — the [AgentState] getters
  /// copy their lists on every read, so list identity would miss every
  /// frame while the Tool objects themselves stay stable across copies.
  @internal
  String? overheadPromptKey;

  /// Internal: shared across the agent_cli facade files.
  @internal
  List<int>? overheadToolKey;

  /// Internal: shared across the agent_cli facade files.
  @internal
  int overheadTokens = 0;

  /// Internal: shared across the agent_cli facade files.
  @internal
  late SessionRepo repo = JsonlSessionRepo(
    fs: env,
    sessionsRoot: config.sessionRoot,
    // Issues #427/#2248: retry logging + the session-IO bound (AC2).
    ioRetry: SessionIoRetryConfig(
      logger: logDiagnostic,
      ioTimeout: config.sessionIoTimeout,
    ),
    // Resume diagnostics: session-open timings (read/parse/rebuild, bytes,
    // record counts) as `resume_timing` lines in fa.log — answers "why is
    // resume slow" without a profiler.
    timingLog: logDiagnostic,
    // Issue #522: the deletion gate reads live heartbeats — a session a
    // running process owns is undeletable from every other surface.
    presenceStore: config.presenceStore,
    processId: config.processId,
    parseExecutor: config.parseExecutor,
    // gh-1952 review: the record-write mask — appended tool-call
    // arguments carry masked secrets, never raw bytes (the live message
    // and the provider context stay untouched).
    persistTransform: config.redactionPipeline == null
        ? null
        : (message) => persistRedactMessage(config.redactionPipeline!, message),
  );

  /// Internal: shared across the agent_cli facade files.
  @internal
  Session? session;

  /// gh-2476 review: the transport replay's per-attempt facts (elapsed +
  /// pooled-connection reuse), landed by the ladder's
  /// `transientRetryAttemptFacts` seam immediately before its notice —
  /// `recordNetRetry` consumes them when it stamps the `net_retry`
  /// record. Lives on [AgentCli]: extensions can't declare fields.
  @internal
  TransientRetryAttemptFacts? netRetryAttemptFacts;

  /// The gh-1746 retention boot note, filled by `retentionBootCheck`
  /// before the session opens; printed dim through the roles-drop notice
  /// channel (line mode + the TUI re-print after the banner).
  @internal
  List<String> retentionBootLines = const [];

  /// The herdr pane reporter (issue #1481): fire-and-forget pane-state
  /// reports while this CLI runs inside a herdr pane. The gate is
  /// evaluated once in the constructor — outside herdr (and in every test
  /// that leaves [AgentCliConfig.herdrEnvLookup] unset) this stays inert
  /// for the process lifetime and the hooks in agent_cli_herdr.dart are
  /// no-ops.
  @internal
  late final HerdrReporter herdr;

  /// Issue-385 blob persistence state: one persister per session (dedup
  /// sets live in it); recreated when the session changes.
  @internal
  TrajectoryBlobPersister? trajectoryBlobPersister;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Session? trajectoryBlobPersisterSession;

  /// gh-1745 request-blob store (the session's spill dir + rotation
  /// policy); built lazily on the first spilled capture.
  @internal
  TrajectoryRequestBlobStore? requestBlobStore;

  /// Issue #1882 AC3: the heavy-scan guard prints ONCE per process — the
  /// `trajectory tail` poll re-evaluates the snapshot every interval and
  /// must not re-warn each time.
  @internal
  bool heavyScanGuardShown = false;

  /// gh-2411: the soft-window warning's once-per-session latch (the
  /// regime holds for every turn; the notice shows once). Lives on
  /// [AgentCli] — extensions can't declare fields.
  /// gh-241 follow-up #5d (D6): whether the last over-window relief
  /// hid or trimmed content (a receipt and a "cut" line need it).
  @internal
  bool reliefCutContent = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final SoftWindowNotice softWindowNotice = SoftWindowNotice();

  /// Scope-2 B: the over-window guard-stop notice's once-per-session
  /// latch (same mechanism as the soft-window warning).
  @internal
  final SoftWindowNotice guardStopNotice = SoftWindowNotice();

  /// gh-2411 (owner live test): the transcript length at which the
  /// soft window's hide-only relief last freed NOTHING — it re-runs
  /// only after the transcript changed (a bounded pass, never a
  /// per-prompt retry). `null` = no no-op remembered.
  @internal
  int? softWindowReliefNoOpAt;

  /// HEP v1 writer for backend agent mode (`--output events`, issue #155);
  /// null in the REPL. Set by [runHeadless], read by the compaction pass
  /// to bracket runs with frames.
  @internal
  HepWriter? hep;

  /// Internal: shared across the agent_cli facade files.
  @internal
  var persistedCount = 0;

  /// gh-241 follow-up #5 (F3/R3): the one-line notice of the LAST loaded
  /// session whose projection is a tail of the file (`[resume] loaded the
  /// last K message(s) …`) — re-printed by the TUI restored-session
  /// replay, because the boot load runs before the alternate screen.
  /// `null` = the whole session loaded (or nothing loaded yet).
  @internal
  String? resumeTailNotice;

  /// Internal: shared across the agent_cli facade files.
  @internal
  var streamedText = false;

  /// The session instance the gh-1241 usage segment-start marker was
  /// appended for in THIS process (null = not yet marked). Lazily set at
  /// first drive (see [runPrompt]) or eagerly by the headless/serve boot:
  /// an idle owner boot must add zero session bytes (issue #428's
  /// "no idle session bytes" invariant), and a `/sessions` switch must not
  /// mark the new session until it is actually driven. Identity-keyed: a
  /// switch replaces `session` with a fresh instance, so the next drive
  /// re-marks.
  @internal
  Session? usageSegmentMarkedFor;

  /// Whether the current assistant message already printed its `fa> ` prefix
  /// and whether any thinking deltas were streamed (TUI-only progress for
  /// reasoning models).
  @internal
  var assistantPrefixPrinted = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  var streamedThinking = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  var exited = false;

  /// gh-1589: the settle→reaction fence (I2). Set when the run enters its
  /// exit wrap-up (`finishHeadlessDrain`, the aborted branch, the catch/
  /// finally of `runHeadless`): from then on a background-shell settle —
  /// or a task-job completion — does BOOKKEEPING only. No `startRun`, no
  /// model request, no message append: a post-drain reaction run nobody
  /// waits for is exactly the 65gGW7b late-write burst this card closes.
  /// REPL-only `exited` deliberately stays untouched (different exit
  /// semantics); the fence is headless wrap-up state. The fence is
  /// per-RUN like the seal itself (I5): [runHeadless] resets it at entry
  /// so a second headless run on the same instance (a wake/continuation
  /// loop, a test harness reusing one CLI) never silently inherits a
  /// permanently raised fence — mid-drain settles would do bookkeeping
  /// only and the drain's reaction runs would never start.
  @internal
  bool reactionRunsSealed = false;

  /// Set when the user interrupts (Esc/Ctrl-C); the TUI drain loop discards
  /// queued messages instead of starting new turns after an abort.
  @internal
  var abortRequested = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> settled = Future<void>.value();

  /// Set while a settle-edge composer-queue drain chain is in flight (see
  /// `_drainComposerQueueAfterRun` in agent_cli_input.dart): the settle
  /// edge fires for EVERY turn a drain starts, and without the guard each
  /// of those settles would start a second concurrent drain loop racing
  /// the first for `controller.drainQueue()`.
  @internal
  bool drainingComposerQueue = false;

  /// The pending approval-prompt answer, if a tool call is waiting on the
  /// user. While set, [handleLine] routes typed lines here instead of
  /// steering them into the agent.
  @internal
  Completer<String>? pendingApprovalAnswer;

  /// The budget ladder's CLI→loop controls (issue #1786): the loop
  /// registers per-call closures while a budgeted call is in flight; the
  /// one-key `b` accept and the liveness watchdog's escalate rung invoke
  /// them (see agent_cli_budget.dart).
  @internal
  final ForegroundCallBudgetControls foregroundBudgetControls =
      ForegroundCallBudgetControls();

  /// The outstanding one-key budget offer's tool call id, if any — set by
  /// the `action: offer` budget record, cleared by any terminal action or
  /// the call's end. State lives HERE (extensions cannot hold fields);
  /// the affordance methods live in agent_cli_budget.dart.
  @internal
  String? outstandingBudgetOffer;

  /// The pending ask-menu input line, if an `ask` tool call is waiting on
  /// the user. Unlike the approval prompt, EMPTY lines are routed here too:
  /// empty input is the menu's free-text affordance. Completes with `null`
  /// on cancel (Ctrl-C, input shutdown).
  @internal
  Completer<String?>? pendingAskAnswer;

  /// The pending CLI-prompt input line, if a guided flow (the custom
  /// provider setup) is waiting on a free-form answer. Like the ask routing,
  /// EMPTY lines complete too (the key step's "none" affordance); `null` on
  /// cancel or input shutdown.
  @internal
  Completer<String?>? pendingPromptAnswer;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final Map<String, SlashCommand> pluginSlashCommands = {};

  /// Session sleep-prevention (#325): held on [run], freed on teardown.
  @internal
  PowerAssertionController? powerAssertions;

  /// The provider-quota service (issue #823): built lazily on first peek —
  /// no IO at rest. See `quotaFor`/`quotaSlash` in agent_cli_commands.dart.
  ProviderQuotaService? _quotaService;

  /// Internal: shared across the agent_cli facade files.
  @internal
  final Map<String, String> pluginSlashDescriptions = {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  final List<ExternalInbox> pluginInboxes = [];

  /// Internal: shared across the agent_cli facade files.
  @internal
  final List<void Function()> pluginSessionReadyListeners = [];

  /// JS-extension wiring state (extensions cannot add fields) — the live
  /// host, ext slash commands, and the prompt section. See
  /// agent_cli_ext.dart.
  @internal
  final AgentCliExtState ext = AgentCliExtState();

  /// Internal: shared across the agent_cli facade files.
  @internal
  late AgentMode currentMode;

  /// Internal: shared across the agent_cli facade files.
  @internal
  List<PromptTemplate> templates = [];

  /// Discovered agent skills (progressive disclosure into the system
  /// prompt) and project context files, loaded once per CLI run.
  @internal
  List<Skill> skills = const [];

  /// The [skills] subset that survived the `skills:` toggle scopes
  /// (issue #1151: global `~/.fah/config.yaml` < project
  /// `.fah/config.yaml`) — the invocation, completion, and prompt
  /// surface. `/skills` keeps listing the full [skills] so a disabled
  /// entry can render its off-state.
  @internal
  List<Skill> cliEnabledSkills = const [];

  /// The availability resolution behind [cliEnabledSkills] (decisions per
  /// skill name + the unknown toggle ids, warned once per reload).
  @internal
  SkillAvailabilityResolution skillResolution =
      const SkillAvailabilityResolution(byName: {}, unknownIds: {});

  /// Toggle ids already warned about — one dim line per distinct id, not
  /// one per reload.
  @internal
  Set<String> warnedSkillToggleIds = const {};

  /// The live GLOBAL per-skill toggles (issue #1151): seeded from the
  /// loaded config at first resolution, then owned by
  /// `/skills <name> global` (the host persists them through
  /// [AgentCliConfig.onSkillTogglesChanged]).
  Map<String, bool> _globalSkillToggles = const {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool globalSkillTogglesLoaded = false;

  /// The last successfully parsed project `skills:` toggles — what
  /// "keeping last good" serves when the project section turns broken
  /// (issue #1151 review; mirrors the tools scope cache).
  @internal
  Map<String, bool>? lastGoodProjectSkillToggles;

  /// Internal: shared across the agent_cli facade files.
  @internal
  LoadedProjectContext context = LoadedProjectContext.empty;

  /// Consent for third-party (Claude/Copilot/Codex) skill & agent roots.
  /// Mutable: the startup consent dialog and `/skills access` change it;
  /// the host persists it via [AgentCliConfig.onSkillsAccessChanged].
  @internal
  late SkillsAccess skillsAccess = config.skillsAccess;

  /// gh-1440 skills-freshness state (all derived — the session JSONL stays
  /// byte-identical): the stat-level root fingerprint recorded at the last
  /// discovery scan, the wall-clock stamp the prompt's skills section
  /// renders (`scanned at` — NOT per-composition time, so an unchanged
  /// fingerprint renders byte-identical sections), the lowercase skill
  /// names frozen at the boot scan (the `added mid-session` baseline),
  /// the names at the last scan (the dropped-from-disk note baseline), and
  /// the warn-once latch for freshness-check failures plus the
  /// malformed-file paths already warned about.
  @internal
  SkillRootsFingerprint? skillRootsFingerprint;

  /// Internal: shared across the agent_cli facade files.
  @internal
  DateTime? skillsScannedAt;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Set<String>? bootSkillNames;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Set<String> lastScanSkillNames = const {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool skillsFreshnessWarned = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool rescanning = false;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Set<String> warnedMalformedSkillPaths = const {};

  /// Whether any third-party skill/agent root exists on disk — drives the
  /// one-time consent dialog and the "disabled" hint. Computed by
  /// [loadAgentContext] while access is not granted.
  @internal
  bool thirdPartySkillDirsPresent = false;

  /// Paths the agent touched this session (tool call args) — path-gated
  /// skills (`paths:` frontmatter) enter the prompt once their globs match.
  @internal
  final Set<String> touchedPaths = {};

  /// Start wall-clock + rendered detail + args per in-flight tool call
  /// (keyed by toolCallId) — the end row repeats the detail and adds the
  /// elapsed zone (issue #366); gh-1933 also re-derives the row's v2
  /// content (counts, diffstat, preview) from the stashed args. Unpaired
  /// ends render neither.
  @internal
  final Map<String, (DateTime, String, Map<String, dynamic>)> toolStarts = {};

  /// The MCP wiring (manager + re-registration) — see agent_cli_mcp.dart.
  @internal
  late AgentCliMcpWiring mcp;

  /// The cached `<memory>` prompt section (durable facts from past
  /// sessions). Loaded asynchronously after startup and refreshed on
  /// every `memory_add` — the prompt composition itself stays
  /// synchronous; the composition code lives in agent_cli_prompt.dart.
  @internal
  var memorySection = '';

  /// The cached spawn-time shell-facts prompt section (gh-2691): which
  /// interpreter executes the `bash` tool on this host and its syntax
  /// contract. Probed asynchronously at boot (`refreshShellFactsSection`
  /// in agent_cli_prompt.dart) via the env's [ShellFlavorReporting]
  /// capability — hosts/envs that cannot report render nothing. The
  /// prompt composition itself stays synchronous; the refresh code lives
  /// in agent_cli_prompt.dart.
  @internal
  var shellFactsSection = '';

  /// Reference to the active TUI controller so asynchronous model-list updates
  /// can refresh the picker while it is open.
  @internal
  FaTuiController? tuiController;

  /// The process-wide double-press Ctrl+C window (issue #830): the SIGINT
  /// handler and the TUI's ctrl+c KeyMsg path resolve THIS instance, so
  /// the two input paths can never disagree (ACX.5). Injectable (gh-1014):
  /// `bin/fah.dart` passes the policy resolved from the
  /// [kSigintWindowEnvVar] test seam; null builds the contract default.
  final SigintPolicy sigintPolicy;

  /// The SIGINT-parity exit the TUI's ctrl+c press 2 triggers
  /// (issue #830): abort-if-running bounded, session resume hint,
  /// exit 130. `bin/fah.dart` installs the real routine; null leaves the
  /// legacy plain-quit fallback.
  void Function()? onCtrlCExitRequest;

  /// Whether the current run was pushed to consumers as stalled (issue
  /// #514): the edge flag keeps the banner to ONE print per stall
  /// episode instead of one per watchdog tick.
  @internal
  bool runStalledPushed = false;

  /// The last rendered provider-error dedup key (issue #2119 AC1).
  @internal
  String? lastProviderErrorKey;

  /// The `(providerIdentity, modelId)` rows of the most recent `/model`
  /// listing, so `/model N` can select by number — each row carries its
  /// provider identity (gh-178 G1: a numbered pick of a cross-provider row
  /// moves the whole triple, never reuses the current one).
  @internal
  List<(String, String)>? lastModelList;

  /// Cache of model ids fetched from an OpenAI-compatible `/models` endpoint,
  /// plus the in-flight refresh future so concurrent callers coalesce.
  @internal
  List<String> modelCache = const [];

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void>? modelCacheFuture;

  /// DIAL deployments whose `features.cache` flag the `/openai/models`
  /// payload reports on (manual `cache_breakpoint` markers honored). Empty
  /// until the first models fetch — unknown models keep the optimistic
  /// marker + fallback behavior (see [streamDial]).
  @internal
  Set<String> dialCacheModels = const {};

  /// Per-provider cached model lists: entry name → model ids. Refreshed
  /// lazily for ALL saved providers so `/model` can switch across
  /// providers in one pick.
  @internal
  final Map<String, List<String>> allProvidersModelCache = {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool allProvidersCacheRefreshed = false;

  /// Per-provider fetch notes from the last refresh cycle (gh-1990): a
  /// provider whose /models answer named something — the failed branch
  /// (exchange / HTTP / filter + hint) or the partial-filter summary.
  /// The `/models` fetch-notes section prints these instead of a bare
  /// (or missing) list. Cleared at the start of every refresh so stale
  /// notes never linger.
  @internal
  final Map<String, String> providerModelFetchReasons = {};

  /// Providers whose cached list is trusted for THIS session: fetched live
  /// here, or loaded from a disk entry younger than 24h. A trusted entry
  /// skips the live refetch; anything else revalidates in the background.
  @internal
  final Set<String> modelCacheFresh = {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  bool modelCacheDiskLoaded = false;

  /// gh-1680: the learned per-model message-cap storage — the two lazy
  /// cache fields live here; the loading/persistence logic and the
  /// loop-facing policy are in the agent_cli_model_caps.dart facade
  /// library (extension [AgentCliModelCaps], the private
  /// `_CliMessageCapPolicy`), split out to keep this file under the
  /// repo's 2800-line size gate.
  @internal
  ModelCapsStore? modelCapsStore;

  /// Internal: shared across the agent_cli facade files.
  @internal
  MessageCapPolicy? messageCapPolicyInstance;

  /// Context windows reported by the endpoint's `/models` payload (see
  /// [parseModelsResponse] in provider_commands.dart); empty when the
  /// fetcher is replaced (tests) or the endpoint reports none. Drives
  /// automatic window correction so the catalog default (200k) stops lying
  /// for custom endpoints.
  @internal
  Map<String, int> modelContextWindows = const {};

  /// Model ids the "endpoint reported no window" note already fired for
  /// (see `noteUndetectedContextWindow` in provider_models.dart) — once
  /// per id per process, never a per-refresh spam.
  @internal
  final Set<String> undetectedWindowNoteIds = <String>{};

  /// Model ids the queue pin's "endpoint reported nothing" note already
  /// fired for (gh-2598 AC2, see `_applyQueuePinnedContextWindow`) — the
  /// same once-per-id-per-process discipline as [undetectedWindowNoteIds].
  @internal
  final Set<String> queueNoReportNoteIds = <String>{};

  /// Queue entry labels the "declares no contextWindow" bind note
  /// already fired for (gh-2614, see `publishQueueWindowPin`) — once per
  /// entry label per process: the wiring prints it, a failover names the
  /// NEW unpinned entry, retry notices never echo it.
  @internal
  final Set<String> queueNoPinNoteLabels = <String>{};

  /// Max-output-token caps reported by the endpoint's `/models` payload
  /// (same source as [modelContextWindows]); drives automatic `maxTokens`
  /// correction so the conservative catalog floor stops truncating answers.
  @internal
  Map<String, int> modelMaxTokens = const {};
  // Endpoint-reported input modalities (gh-2466; see switchInputModalities).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Map<String, List<String>> modelInputModalities = const {};

  /// Whether a run is currently in flight. True from the moment a run is
  /// STARTED (pre-flight compaction runs before the first streamed byte) —
  /// not only while the provider streams.
  bool get isBusy => runStarting || agent.state.isStreaming;

  /// Set synchronously when a run starts, cleared when it fully settles
  /// (including post-run compaction): the busy gate for every isBusy reader.
  @internal
  bool runStarting = false;

  /// The line-mode REPL: banner, restored-session replay, then the
  /// read-dispatch loop.

  /// The rows shown by the most recent `/sessions` picker (issue #198), so
  /// a picker selection resolves to metadata without a second round trip.
  @internal
  List<SessionListRow>? lastSessionRows;

  /// Whether the active session was MINTED by this process (`createSession`)
  /// rather than loaded from an existing file (`loadSession`): the gh-1660
  /// litter contract deletes an untouched session on switch/exit even when
  /// it is named (the trash releases the name binding with the file), while
  /// a session this process only FOUND — the #2320 incident twin — never
  /// becomes empty-cleanup food when it carries a name anchor.
  @internal
  bool sessionIsHomegrown = false;

  /// Whether the sessions picker shows the flat single-level list instead
  /// of the tree (toggled from the picker's first item).
  @internal
  bool sessionPickerFlat = false;

  /// gh-2472 rework: the captured picker-items fields stay on the CLASS
  /// body (an extension cannot declare instance fields) while the
  /// `…ForTest` seams that drive them live in
  /// `agent_cli_test_seams.dart`.

  /// The items the most recent sessions picker opened with (see
  /// [openSessionsPickerForTest]).
  /// Cross-library since W4-12 (the pickers facade library consumes it);
  /// the @visibleForTesting pin dropped with the library split.
  List<MenuItem>? sessionPickerItemsForTest;

  /// The items the most recent /import harness picker opened with.
  /// Cross-library since W4-12; the @visibleForTesting pin dropped with
  /// the library split.
  List<MenuItem>? importHarnessItemsForTest;

  /// Picker id → the handler the typed slash command would have used.
  /// Internal: shared across the agent_cli facade files.
  @internal
  late final Map<String, Future<void> Function(String)> tuiPickerHandlers = {
    'sessions': tuiPickSession,
    'mode': switchMode,
    'approval': (key) async => handleApprovalMode(key),
    'theme': (key) async => applyThemeChoice(key, persist: true),
    'provider': tuiPickProvider,
    'addProvider': tuiPickAddProvider,
    'settings': tuiPickSetting,
    'agents': pickAgentFromTree,
    'agentAction': pickAgentAction,
    // Step 2 of the two-step model pick: rows are keyed `provider|model`,
    // the same shape the flat model menu selects.
    'modelProvider': tuiSelectModel,
    // The /import flow (issue #1562): harness choice, then the
    // session-search list. A missing entry here is a dead picker — the
    // exact-id dispatch test pins both ids.
    'import-harness': tuiPickImportHarness,
    'import-sessions': tuiPickImportSession,
  };

  /// The `/import` flow state: the chosen harness and its discovered
  /// (preview-enriched) current-folder sessions.
  @internal
  String? importHarness;

  /// Internal: shared across the agent_cli facade files.
  @internal
  List<ForeignSessionSummary> importSummaries = const [];

  /// Same-named matches pending a startup choice: set when `--session X`
  /// resolved ambiguously, consumed by [runTuiRepl] to offer the sessions
  /// picker scoped to these matches once the TUI owns the screen.
  @internal
  List<SessionMetadata>? startupAmbiguousSessions;

  /// Internal: shared across the agent_cli facade files.
  @internal
  String? startupAmbiguousName;

  /// Runs one user prompt to completion. On a CodeMie auth-session expiry,
  /// opens the browser SSO flow to refresh the token automatically. Other
  /// provider errors are printed through [KeyStatusRenderer.errorLine]. An empty assistant
  /// message (no text, no tool calls) is retried once with 'continue'.
  /// Whether the over-window guard's one-shot auto-continuation was used
  /// for the current user prompt (reset at every non-auto-continue
  /// [runPrompt] entry).
  @internal
  bool overWindowAutoResumed = false;

  /// Whether the armed context-stop continuation follows a probable-
  /// overflow refusal (gh-2470) rather than the guard's own stop: picks
  /// the continuation notice class — the refusal story, not the
  /// "request was NOT sent" story. Set by [maybeOverWindowContinue],
  /// consumed once by the notice builder.
  @internal
  bool contextStopIsProbableOverflow = false;

  /// The context-stop turn end stashed by `logEventForensics` — logged
  /// when the run settles, not when the turn ends (gh-241 #5e, E2).
  @internal
  AssistantMessage? pendingContextStop;

  /// The user-wired cancellation for the in-flight compaction, if any
  /// (issue #1085 M3): Ctrl+C during a 15-30 min pre-flight / relief /
  /// post-run compaction must stop the compaction, not wait it out. Set
  /// in [runAutoCompact], cancelled by [abortRunOrCompaction].
  @internal
  CancelTokenSource? activeCompactionAbort;

  /// Sticky user-abort marker for the compaction windows (issue #1085
  /// round-1): the compaction engines convert a cancelled summarizer
  /// into a failed pass (`ok: false`) instead of throwing, so the
  /// over-window funnel cannot tell "compaction failed" from "the user
  /// just stopped the task" off the return value alone.
  /// [abortRunOrCompaction] sets this; the funnel checks it before every
  /// attempt and before the exhaustion verdict; [beginUserPrompt] resets
  /// it with the fresh turn.
  @internal
  bool runAbortRequested = false;

  /// gh-2763: the settled turn failed with a catalogued non-replayable
  /// repetition-loop verdict (`finish_reason: repeat`). Set in
  /// [runPrompt] when the last assistant message carries the structured
  /// verdict, read by [afterRun] for the failed-turn recovery framing
  /// (`recovering context after a failed repetition turn` → one existing
  /// post-run pass → honest result), reset with the fresh turn in
  /// [beginUserPrompt].
  @internal
  bool repetitionLoopFailureTurn = false;

  /// gh-2763: the current real user turn's start clock — the recovery
  /// diagnostic's elapsed basis. Null while no real turn is active.
  @internal
  DateTime? repetitionFailureAt;

  /// gh-1929: a submit's pre-flight compaction was cancelled by the user
  /// (the prompt was never sent) — the TUI submit boundary consumes this
  /// to hand the typed text back to the composer
  /// ([FaTuiController.sendInputText]). Line mode and headless never
  /// read it.
  @internal
  bool submissionCancelRestorePending = false;

  /// Every compaction pass that produced a RECEIPT (issue #1085 round-1;
  /// #2273): the over-window funnel's exhaustion verdict names how many
  /// passes ran — zero is possible (disabled, nothing to summarize, or a
  /// zero-pass run) and must not read as "N attempts failed".
  @internal
  int compactionPassesStarted = 0;

  /// Empty-reply "continue" nudge budget per LOGICAL turn
  /// (issue #1085 M2b): auto-continued runs get the nudge like any run,
  /// but the nudged run cannot nudge again — a degenerate model that
  /// answers empty settles instead of nudging itself forever.
  @internal
  int emptyReplyNudgesLeft = 1;

  /// Auto-compaction folds this run (issue #438 AC3): the status badge
  /// «[auto-compacted · continuing]» shows while the run continues after
  /// a mid-run fold and clears when the turn settles.
  @internal
  int autoFoldCount = 0;

  /// gh-2423 C3: the near-limit notice fires once per compaction cycle.
  @internal
  final ContextNoticeLatch nearLimitNoticeLatch = ContextNoticeLatch();

  /// Test seam: every busy-row phase pushed, in order (issue #653 — the
  /// fold marker must never ride the busy row; see `pushBusyPhase` in
  /// agent_cli_compaction.dart, the status row carries the badge).
  final List<String> busyPhasesForTest = [];

  /// Whether this CLI instance is inside a headless (`fa "prompt"`, `-p`)
  /// run — guards the REPL-only recovery flows (browser SSO re-auth) from
  /// firing where no human can complete them. The settle path itself
  /// (issue #413) stays shared with the REPL.
  @internal
  bool headlessMode = false;

  /// The live console log level set by `/log <level>` (issue #2117 AC4):
  /// overrides the resolved [AgentCliConfig.logging] console level for
  /// SUBSEQUENT lines, no restart. Null = the resolved level governs.
  @internal
  LogLevel? liveConsoleLevel;

  /// Process boot time — the `{elapsed}` pattern placeholder's origin.
  @internal
  final DateTime loggingBoot = DateTime.now();

  /// Idle-wake guard: one inbox-triggered run at a time.
  @internal
  var inboxWakeRunning = false;

  /// Session-load in-flight counter (the goal_builder boot race): a
  /// wake run that fires while `loadSession`/`createSession` is still
  /// walking a marathon file operates on a half-loaded agent — `session`
  /// is null, the over-window guard has no relief (`maybeAutoCompact`
  /// bails at the null session), and the wake's scheduled task dies with
  /// a terminal "compaction did not run" error BEFORE the boot cap even
  /// runs. The inbox watcher defers while the counter is positive (mail
  /// stays pending; the 2s tick retries after boot).
  @internal
  var sessionLoadsInFlight = 0;

  /// The idle inbox-wake lane policy (gh-1180, issue #2226): user-kind
  /// mail always wakes; delivered scheduled self-mail is exempt; foreign
  /// chatter is bounded by the smart chain guard (ON by default) and —
  /// only when `messaging.wakeChatterCap` says so — the LEGACY cap.
  /// Built (with its persistence) in [AgentCliChainGate]; `late final`
  /// lazy so it can read [config].
  @internal
  late final InboxWakePolicy inboxWakePolicy = buildInboxWakePolicy();

  /// Whether the wake run in flight feeds the autonomous-chain budget:
  /// chatter always does; scheduled-self does only for a rapid spin while
  /// the legacy cap is off. Exempt cadence and cap-bounded spins do not.
  @internal
  bool activeChainWakeBooksSpend = false;

  /// The chain guard + its persistence (built in [AgentCliChainGate]).
  @internal
  (ChainStateStore, ChainLoopGuard)? chainState;

  /// Completes when the boot-time chain-state restore landed.
  @internal
  Future<void> chainStateRestored = Future.value();

  /// Whether a guided flow is between prompts.
  @internal
  var providerFlowActive = false;

  /// Answers buffered while no flow prompt was pending.
  @internal
  final promptLineBuffer = <String>[];

  /// Runtime secrets granted via `request_secret`.
  @internal
  final Map<String, String> runtimeSecrets = {};

  /// Internal: shared across the agent_cli facade files.
  @internal
  var diagnosticLogDirEnsured = false;

  // Issue #2248 AC4/AC6 state — see [AgentCliIoState].
  /// Internal: shared across the agent_cli facade files.
  @internal
  final AgentCliIoState ioState = AgentCliIoState();

  /// gh-2097: the serialized diagnostic-append chain — every
  /// `logDiagnostic` call links its append onto this future, so bursts
  /// land in order and never race each other on the same file. Exit
  /// paths await [flushDiagnosticLog] so the process cannot die with
  /// pending lines in the chain.
  @internal
  Future<void> diagLogChain = Future<void>.value();

  /// Size cap of the shared diagnostics log (`~/.fah/logs/fa.log`): on the
  /// first write of a process, an oversized log rotates to `fa.log.1`.
  /// The memory package's print sink (gh-1510) appends prompt-sized debug
  /// lines per memory op, so the append-only design now needs a bound —
  /// without one, an active-memory session grows fa.log far faster than
  /// the pre-existing lifecycle lines ever did.
  static const diagnosticLogMaxBytes = 4 * 1024 * 1024;

  /// Internal: shared across the agent_cli facade files.
  @internal
  String? activeCustomName;

  /// Internal: shared across the agent_cli facade files.
  @internal
  Completer<String?>? wizardPickerAnswer;

  /// Internal: shared across the agent_cli facade files. Named `…Slot`
  /// because SlashCommandDispatch's lazy public `quotaService` getter must
  /// stay the authority for implicit-this reads.
  @internal
  ProviderQuotaService? get quotaServiceSlot => _quotaService;

  /// Internal: shared across the agent_cli facade files.
  @internal
  set quotaServiceSlot(ProviderQuotaService? value) => _quotaService = value;

  /// Internal: shared across the agent_cli facade files. Named `…Slot`
  /// because AgentCliSkillsExt's lazy public `globalSkillToggles` getter
  /// must stay the authority for implicit-this reads.
  @internal
  Map<String, bool> get globalSkillTogglesSlot => _globalSkillToggles;

  /// Internal: shared across the agent_cli facade files.
  @internal
  set globalSkillTogglesSlot(Map<String, bool> value) =>
      _globalSkillToggles = value;
}
