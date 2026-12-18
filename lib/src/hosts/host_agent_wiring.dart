/// Live agent-stack wiring through the builder (issue #1079, slice 2 —
/// the CLI converts to this as the first host shell; slice 3 — the
/// fabric/subagent/task complex joins the builder-owned set; slice 4 —
/// host extensions become builder-gated, declared surface; slice 5 —
/// the flutter_app shell constructs through the same seam over its own
/// `flutter-app` profile, `app_host_profile.dart`; slice 6 —
/// the extension host's RUNTIME behavior is pinned record-identical to
/// the CLI host's, `test/hosts/extension_host_parity_test.dart`).
///
/// [wireAgentCore] consumes a [HostCapabilityProfile] plus the host's
/// typed [AgentCoreServices] and returns a [WiredAgentCore]: the
/// capability-gated environment chain, the core tool list, and the
/// surfaced/hidden plan — from which [WiredAgentCore.buildAgentStack]
/// assembles the [ToolRegistry] and the [Agent] itself. This is the
/// shared layer the thin host shells construct their stack through:
/// the host provides services and callbacks, the builder owns every
/// gating decision (what wires, over which transports, what stays
/// hidden with its reason).
///
/// **Run narrowing** (the profile-narrows invariant, applied per run):
/// before the plan is built, the profile is narrowed against the
/// services the host actually provided — a wired capability whose
/// required services are absent turns `off` with an honest reason, and
/// wired transports whose per-transport services are absent are dropped
/// (a capability narrowed to zero transports turns `off`). The E1 check
/// then stays meaningful: whatever REMAINS wired must have its services,
/// or the build fails loudly naming the gap. Today's CLI semantics are
/// exactly this: a null config section means the capability is off this
/// run — now the absence is a declared state with a reason instead of a
/// silent hand-rolled `if`.
///
/// Pure Dart: no `dart:io`.
library;

import 'dart:async';
import 'dart:typed_data';

import '../agent/agent.dart';
import '../agent/agent_loop.dart'
    show MessageCapRelief, OverWindowRelief, StreamFunction;
import '../agent/agent_tool.dart';
import '../agent/message_cap.dart' show MessageCapPolicy;
import '../agent/misuse_breaker.dart';
import '../agent/stuck_tool.dart' show StuckToolConfig;
import '../agent/foreground_call_budget.dart' show ForegroundCallBudgetConfig;
import '../agent/tool_registry.dart';
import '../a2a/a2a_config.dart' show A2aConfig;
import '../a2a/a2a_mail_gateway.dart' show A2aMailGateway;
import '../a2a/a2a_manager.dart' show A2aManager;
import '../browser/browser_tools.dart';
import '../compaction/compaction_engine.dart' show CompactionEngine;
import '../compaction/working_set_store.dart' show WorkingSetStore;
import '../compaction/tuning.dart' show CompactionTuning;
import '../compaction/context_window_registry.dart' show ContextWindowRegistry;
import '../config/config_service.dart';
import '../cube/config/cube_spec.dart';
import '../cube/config/fs_policy.dart';
import '../cube/network_gate.dart';
import '../cube/runtime/sandboxed_env.dart';
import '../env/execution_env.dart';
import '../env/session_vars_execution_env.dart';
import '../hashline/snapshots.dart';
import '../lsp/lsp_tool.dart';
import '../memory/memory_controller.dart';
import '../model.dart';
import '../memory/memory_tools.dart';
import '../model_roles/model_resolver.dart' show ModelRolesResolver;
import '../messaging/agent_fabric.dart' show buildAgentFabric;
import '../messaging/file_messaging_repository.dart'
    show FileMessagingRepository, SwappableMessagingRepository;
import '../messaging/messaging_repository.dart' show MessagingRepository;
import '../messaging/schedule_message_tool.dart';
import '../messaging/scheduled_messages.dart';
import '../mcp/mcp_manager.dart';
import '../model_roles/models_config.dart';
import '../model_roles/provider_key_resolver.dart';
import '../redact/redaction_types.dart';
import '../types.dart' show Usage;
import '../session/session_tree.dart' show Session;
import '../session_io_retry.dart' show SessionIoRetryConfig;
import '../task/child_session_io.dart'
    show jsonlChildMessageReader, jsonlChildSessionOpener;
import '../task/subagent.dart' show childInboxWakeResumeSource;
import '../task/subagent_heartbeat.dart' show SubagentHeartbeat;
import '../task/subagent_manager.dart'
    show
        MailboxWakeLauncher,
        SubagentManager,
        SubagentRegistrySink,
        SubagentRegistrySource,
        childInboxWakePrompt;
import '../task/subagent_tools.dart'
    show ChildSessionPathResolver, subagentMonitoringTools;
import '../task/task_tool.dart' show TaskToolConfig, taskTool;
import '../telemetry/agent_telemetry.dart';
import '../tools/ask_tool.dart';
import '../tools/bash_auto_background.dart';
import '../tools/builtin_tools.dart';
import '../tools/generate_image.dart';
import '../tools/generate_video.dart';
import '../tools/model_docs.dart';
import '../tools/inspect_image.dart';
import '../tools/media_slot_configs.dart';
import '../tools/obligation_tool.dart';
import '../tools/working_set_tool.dart';
import '../tools/password_prompt.dart';
import '../tools/request_secret_tool.dart';
import '../tools/session_search_tool.dart';
import '../tools/shell_jobs.dart';
import '../tools/sqlite/sqlite_reader.dart';
import '../tools/transcribe_audio.dart';
import '../tools/decide_tool.dart';
import '../web_search/web_search_tool.dart';
import 'host_capability_profile.dart';
import 'host_extension_api.dart';
import 'host_wiring_builder.dart';

typedef FabricFileFabricFileLayerMessagesRoot = ({
  MessagingRepository fabric,
  SwappableMessagingRepository? fileFabric,
  FileMessagingRepository? fileLayer,
  String? messagesRoot,
});

/// The sandbox facility a process-capable host provides: the builder
/// wraps the base env in a [SandboxedExecutionEnv] (passthrough when
/// [spec] is null — the wrapper itself is the capability wiring; the
/// spec is the live cube profile).
final class SandboxServices {
  final CubeSpec? spec;
  final String? homeDir;
  final String? os;
  final CubeFsProbe? pathProbe;
  final void Function(String message)? onWarning;

  /// Host paths every cube clamps regardless of its manifest (see
  /// [SandboxedExecutionEnv.protectedPaths]): the CLI denies its session
  /// store and pins the project cube manifests read-only.
  final List<CubeMount> protectedPaths;

  const SandboxServices({
    this.spec,
    this.homeDir,
    this.os,
    this.pathProbe,
    this.onWarning,
    this.protectedPaths = const [],
  });
}

/// The media-generation facility (generate_image / generate_video). The
/// CLI registers both unconditionally over the models config with its
/// live main-credential accessor; hosts without the facility leave this
/// null and the tools never surface.
final class MediaToolServices {
  final ModelsConfig? modelsConfig;
  final MediaKeyResolver? resolveKey;

  /// The live main API key — resolved per call so runtime `/provider`
  /// switches apply to media calls exactly as to chat calls.
  final String Function() mainApiKey;

  const MediaToolServices({
    required this.mainApiKey,
    this.modelsConfig,
    this.resolveKey,
  });
}

/// The structured-decisions facility (gh-1844, review thread): the
/// `decide` tool has nothing to do with media — it only needs the live
/// main-connection accessors and gates on the main provider kind itself
/// before any network call. Its own bundle means a host that wires no
/// [MediaToolServices] still surfaces `decide` when it provides this
/// facility. GOAL #28 (issue #2416): [mainProviderKind] is the BIRTH
/// capability source — the tool registers at boot only when the main
/// connection's provider is OpenRouter (the tool's own call-time gate
/// becomes the registration predicate); the host's live sync (its
/// availability rebuild) re-decides from the live agent model afterwards.
final class DecisionsServices {
  /// The live main API key — resolved per call so runtime `/provider`
  /// switches apply to decisions calls exactly as to chat calls.
  final String Function() mainApiKey;

  /// The main connection's provider id (`openrouter`, `openai`, …) — read
  /// once at birth for the registration predicate; live transitions are
  /// the host availability rebuild's job.
  final String Function() mainProviderKind;

  const DecisionsServices({
    required this.mainApiKey,
    required this.mainProviderKind,
  });
}

/// The subagent/task complex the builder assembles when the profile wires
/// [HostCapability.subagents] (issue #1079, slice 3): the messaging
/// fabric, the [SubagentManager], the heartbeat and the task/monitoring
/// tool surface become builder-owned, capability-gated wiring. The host
/// provides only what is genuinely shell glue: session persistence, the
/// wake launcher, heartbeat delivery, child-session minting. Absent
/// bundle = the capability run-narrows off with a named reason; the
/// complex never half-wires.
final class SubagentServices {
  /// Fabric + manager inputs: the user home (cwd-tag shortening, fabric
  /// root context) and this host's machine name (`name@machine`
  /// addressing, issue #27 phase 2/3).
  final String? homeDir;
  final String? machineName;

  /// The parsed `a2a:` config section (null = no remote agents).
  final A2aConfig? a2a;

  /// Detached wake launcher for asleep mailboxes (the CLI spawns its own
  /// binary with `--session <name>`). Null keeps the "how to start it"
  /// hint path.
  final MailboxWakeLauncher? wakeProcess;

  /// Registry persistence into the parent session + rehydration at boot
  /// (the `subagent_registry` custom records, issue #488 AC2).
  final SubagentRegistrySink? registrySink;
  final SubagentRegistrySource? registrySource;

  /// Heartbeat delivery sink — required: a heartbeat without a delivery
  /// path would silently discard digests. Threshold getters stay live so
  /// a config rewrite applies at the next tick without a restart (E6).
  final void Function(String digest) notifyHeartbeat;
  final int Function()? heartbeatMinutes;
  final int Function()? stallMinutes;

  /// Task children: role resolution (agent types with a `modelRole`) and
  /// the host's compaction choice (live settings override, else config —
  /// issue #439).
  final ModelRolesResolver? rolesResolver;
  final CompactionEngine? compactionEngine;

  /// The `compaction:` yaml trigger tuning (gh-2098), applied over the
  /// children's forWindow curve — the same trigger policy the host's
  /// main agent rides. Null keeps the children byte-identically on the
  /// gh-1742 curve.
  final CompactionTuning? compactionTuning;

  /// The shared per-model context-window registry (gh-1742 invariant 2):
  /// the host publishes detections/pins here, children resolve from it.
  final ContextWindowRegistry? contextWindowRegistry;

  /// The owner context-window cap (`agent.contextWindowCap`), honored for
  /// children too (gh-1742).
  final int? contextWindowCap;

  /// `agent.misuseBreaker` covers children too (issue #862).
  final bool misuseBreaker;

  /// gh-2461: tools exempt from the identical-call loop guard
  /// (`agent.identicalCallExemptTools`) — wired into every spawned child.
  final Set<String> identicalCallExemptTools;

  /// Pre-persistence redaction gate for subagent deliverable artifacts
  /// (issue #1829, I3): the host's redaction pipeline applied to report
  /// text before it lands in the session output store. Null = no pipeline.
  final String Function(String text)? deliverableRedactor;

  /// The reply auto-spill kill switch (gh-1956, `subagents.replyAutoSpill`):
  /// live getter consulted per delivery and per child-prompt build. Null
  /// or true = auto-spill on (the default); false = pure-chunk behavior.
  final bool Function()? replyAutoSpill;

  /// The durable-artifact sink (gh-1956, AC6): one append row per spill
  /// (the host writes it into the parent session). Best-effort.
  final Future<void> Function(Map<String, dynamic> artifact)?
  deliverableArtifactSink;

  /// The durable-artifact source backing resume-time restore (gh-1956,
  /// AC6). Null keeps artifacts session-lifetime only.
  final Future<List<Map<String, dynamic>>> Function()?
  deliverableArtifactSource;

  /// Per-turn child usage sink (gh-2632 rework): rides the task
  /// executor's billing path so the host folds every child assistant
  /// turn's raw usage into the leg's `token usage:` meter — the exit
  /// line covers the whole run. Null = no sink.
  final void Function(Usage usage)? onChildTurnUsage;

  /// Real JSONL child sessions, created at child COMPLETION (fast
  /// register keeps the steering race away; the transcript lands when the
  /// child finishes).
  final Future<Session> Function(String parentId, String childId)?
  childSessionFactory;

  /// Resolves a child's REAL session JSONL path from its id (gh-1948):
  /// the registry handle carries a `<parentSessionId>/<id>` placeholder
  /// until the first transcript flush, so `task_observe` on a live child
  /// needs the sessions-tree scan to find the file. Null keeps observe's
  /// honest "no transcript available yet" answer on hosts without the
  /// scan.
  final ChildSessionPathResolver? resolveChildSessionPath;

  /// Transient-ENOENT retry for the child-session reopen (issue #427);
  /// the builder derives the JSONL opener from it.
  final SessionIoRetryConfig? sessionIoRetry;

  const SubagentServices({
    this.homeDir,
    this.machineName,
    this.a2a,
    this.wakeProcess,
    this.registrySink,
    this.registrySource,
    required this.notifyHeartbeat,
    this.heartbeatMinutes,
    this.stallMinutes,
    this.rolesResolver,
    this.compactionEngine,
    this.compactionTuning,
    this.contextWindowRegistry,
    this.contextWindowCap,
    this.misuseBreaker = true,
    this.identicalCallExemptTools = const <String>{},
    this.deliverableRedactor,
    this.replyAutoSpill,
    this.deliverableArtifactSink,
    this.deliverableArtifactSource,
    this.onChildTurnUsage,
    this.childSessionFactory,
    this.resolveChildSessionPath,
    this.sessionIoRetry,
  });
}

/// The typed platform services a host supplies to [wireAgentCore].
///
/// Nullable fields are the config/run-conditional ones: null means the
/// facility does not exist this run, which run-narrowing declares as an
/// honest `off` — the per-tool null gates inside the assembly then agree
/// with the plan by construction.
final class AgentCoreServices {
  /// The host's base environment (the CLI's `CwdOverrideEnv`). Decorated
  /// by the builder: sandbox (when wired) → session vars (when provided).
  final ExecutionEnv baseEnv;

  /// The live session-var source for [SessionVarsExecutionEnv]. Null on
  /// hosts without session variables.
  final FutureOr<Map<String, String>> Function()? sessionEnvVars;

  final SandboxServices? sandbox;
  final HashlineSnapshotStore? snapshots;
  final WebSearchConfig? webSearch;
  final SqliteEngine? sqlite;
  final LspToolConfig? lsp;
  final McpManager? mcp;

  /// Shell job board factory — receives the FINAL decorated env (the
  /// jobs' processes must run through the same env the tools use).
  final ShellJobRegistry? Function(ExecutionEnv coreEnv)? shellJobsFactory;

  /// Config tool service factory — same final-env shape.
  final ConfigService? Function(ExecutionEnv coreEnv)? configServiceFactory;

  final PasswordPromptCallback? onPasswordPrompt;

  /// Host-side tool families (the CLI's memory/fabric/ask surface). They
  /// move INTO the builder's gated set in later slices; the builder
  /// already places them in the canonical order.
  final MemoryController? memory;
  final void Function()? onMemoryChanged;
  final ScheduledMessageQueue? scheduledMessages;
  final String? Function()? scheduleSenderMailbox;

  /// The `ask` host prompt. Null = headless host: the tool still
  /// registers and fails gracefully in-tool (its documented null mode) —
  /// it is never dropped from the registry.
  final AskCallback? onAsk;

  /// The `request_secret` host prompt. Null = headless host: same
  /// always-registered graceful-failure contract as [onAsk].
  final RequestSecretCallback? onRequestSecret;

  /// Whether the session runs UNATTENDED (approval mode
  /// `unattended`/autopilot — no user present). Consumed by the
  /// `request_secret` decline path (gh-1412): an unattended decline
  /// carries the credential-hunt nudge instead of reading as a dead end.
  /// Null = interactive (the default, unchanged decline text).
  final bool Function()? isUnattended;

  /// The obligations-ledger close callback (`obligation_mark_done`,
  /// issue #1380 lifecycle). Null = the host does not maintain the
  /// ledger: the tool still registers and answers gracefully in-tool —
  /// the same always-registered contract as [onAsk].
  final ObligationClose? obligationsClose;

  /// The working-set store of the host's MAIN agent session (issue #2423
  /// C1 — replaces gh-210's `goalRecite`). The `working_set` tool
  /// registers UNCONDITIONALLY on every host; this is its fallback for an
  /// agent running outside a task-child scope. Null = the host binds no
  /// session: the tool still registers and answers gracefully in-tool —
  /// the same always-registered contract as [obligationsClose]. Task
  /// children never use it: the executor binds each child's own session
  /// through `Agent.workingSetStore` (the zone-scoped store wins).
  final WorkingSetStore? workingSet;

  /// Full-archive search over the host's CURRENT session. The callback is
  /// resolved per call so session switches never leave a stale archive
  /// bound. Null keeps `session_search` absent on hosts without a session
  /// repository; a host with a repository but no open session should return
  /// its graceful unavailable outcome from the callback.
  final SessionSearchCallback? sessionSearch;

  final InspectImageConfig? vision;
  final TranscribeAudioConfig? transcribe;

  /// The live vision-slot resolver for the read auto-route (gh-1984
  /// AC5/AC8): invoked PER image read so slot edits and a later-arriving
  /// key apply without a restart. Null = the boot [vision] value is the
  /// capability (no live re-read).
  final Future<InspectImageConfig?> Function()? visionResolver;

  /// Receives the read auto-route's vision-model usage (gh-1984 AC2) so
  /// the host can surface the spend in /cost. Null = untracked.
  final void Function(Usage usage)? onImageInspectUsage;

  /// Audio/video read notes (gh-1984 AC10): the host opts in when its
  /// media surface matches the note text (CLI + headless name
  /// `transcribe_audio`; the app's transcriptionTool/read_video differ, so
  /// it keeps today's byte-identical read behavior).
  final bool mediaFileReadNotes;

  /// Whether the `transcribe_audio` tool is (or will be) registered —
  /// steers the audio read note between "call the tool" and "configure the
  /// slot". Null = [transcribe] presence decides.
  final bool Function()? transcribeAvailable;

  /// Resolves the live session id for the transcribe tool's sidecar
  /// placement (issue #1890 review: sidecars must ride the session-scoped
  /// spill bucket, not `sessionless`). Null = session-less host.
  final String? Function()? transcribeSessionId;
  final MediaToolServices? media;
  final DecisionsServices? decisions;
  final BrowserController? browserController;

  /// The browser screenshot saver. The builder hands it the SAME
  /// decorated env every fs-touching tool rides (base → sandbox →
  /// session vars, review #1230): a screenshot save clamps through the
  /// cube fs policy exactly like `generate_image` writes to the same
  /// tree. One rule — hosts must not close over their raw base env.
  final Future<String> Function(ExecutionEnv coreEnv, Uint8List png)?
  saveBrowserScreenshot;

  /// The host's declared extensions (issue #1079 slice 4 — the
  /// `HostExtensionApi`): named tool contributions with an explicit
  /// per-profile matrix (E6). The builder gates them: tool-id collisions
  /// rejected at build time with both registrants named (E7), and a
  /// profile-off extension hides with its reason surfaced on
  /// [WiredAgentCore.extensions] (E8). See [HostExtension].
  final List<HostExtension> extensions;

  /// Lifecycle telemetry for in-process hosts (issue #1322 Gap 3). When
  /// present, `buildAgentStack` attaches the sink to the built agent and
  /// wraps the stream function — turn/tool/first-token/provider-status
  /// records flow with zero further host code. Null = silent (today's
  /// behavior). The interface is pure; the fa.log file sink comes from
  /// `package:flutter_agent_harness/io.dart`.
  final AgentTelemetrySink? telemetry;

  /// Host-facing provider-key slot resolution (issue #1322 Gap 2). The
  /// host injects its env/store readers; [resolveKey] then answers which
  /// slot the request path WILL use. Null = the host resolves keys its
  /// own way (and owns the canonical-vs-pinned drift risk).
  final HostKeyResolver? keyResolver;

  /// Fires when the run's model resolved to a PINNED key slot instead of
  /// the canonical one — the same migration hint the CLI prints at boot.
  /// Requires [keyResolver]; called once per [WiredAgentCore.buildAgentStack].
  ///
  /// Scope note: the automatic check resolves STORE-only (it has no
  /// catalog facts), so a host that runs a catalog env var AND a pinned
  /// store twin may see a drift hint for a key the env leg actually wins.
  /// Hosts with catalog facts should call `services.resolveKey(envNames: …,
  /// defaultBaseUrl: …)` themselves and treat the boot-time hint as
  /// store-scope only.
  final void Function(String hint)? onKeySlotDrift;

  /// The hub-transport messaging backend. The builder composes the
  /// fabric's hub primary over it (slice 3: the fabric itself is
  /// builder-owned); null drops the hub transport at run-narrowing, the
  /// file layer keeps working.
  final MessagingRepository? hubFabric;

  /// The host's MAIN inbox resolver for the hub primary's mail merge —
  /// required whenever the hub transport wires (E1-loud otherwise). The
  /// CLI resolves `() => _subagentManager.mailboxOf('main')` lazily, so
  /// the manager may be constructed after the fabric.
  final String? Function()? mainMailbox;

  /// The subagent/task complex (slice 3). Null = the capability narrows
  /// off this run with a named reason; the task/monitoring surface and
  /// the fabric/manager/heartbeat never half-wire.
  final SubagentServices? subagents;

  // Remaining passthrough facilities the builder does not assemble yet
  // but the catalog's E1 contract declares for wired capabilities. Null =
  // honest run-narrowing of the affected capability/transport.
  final Object? extRuntimeFactory;
  final String? sessionRoot;

  /// The JS-app host surface marker (the `dynamic_message` machinery +
  /// the jsr app runtime, issue #102): the builder registers no tool for
  /// it — the host's extension carries the tool — but its presence keeps
  /// the `js_apps` cell honestly WIRED instead of run-narrowing off on
  /// hosts that have the surface (issue #1079 slice 5: the app passes its
  /// [DynamicMessagesService]-equivalent; `extRuntimeFactory` is the same
  /// kind of marker for `js_extensions`).
  final Object? dynamicMessageSink;

  /// The on-device inference bridges (webllm / transformers.js):
  /// a presence marker like [dynamicMessageSink] — the stream functions
  /// are per-connection host choices, the marker keeps the
  /// `on_device_providers` cell honest on the hosts that ship the
  /// runtimes.
  final Object? onDeviceProviderFactory;

  /// The host's session scope for the messaging root (issue #1079 slice
  /// 5): usually null — the fabric encodes [ExecutionEnv.cwd]. Hosts with
  /// a mount concept (the app's project folders, where sessionCwd is the
  /// mounted host path) name the scoped dir so mail is grouped by
  /// workspace, matching the sessions root the host already computes.
  final String? sessionCwd;

  /// The host's resolved redaction config for the bash shape interceptor
  /// (issue #1408 AC3, review 5456649624): the same `redact:` section
  /// steers command rewriting and result/job-log masking. Null = the
  /// default config (vendor shapes on).
  final RedactionConfig? redactionConfig;

  /// Live snapshot of the values the host registered as secrets
  /// (`request_secret`, preconfig keys): those literals are EXEMPT from
  /// command rewriting so an approved value still materializes while the
  /// pipeline masks it in transcripts (review 5456649624).
  final Set<String> Function()? approvedSecretLiterals;

  /// The gh-1835 auto-background liveness threshold for the bash tool: a
  /// foreground call still running after this long is converted (never
  /// restarted) to a background shell job, the pending tool call resolves
  /// with the backgrounded result, and the model decides wait/watch/cancel.
  /// `Duration.zero` is the kill switch (legacy foreground behavior). The
  /// CLI threads `waiting.autoBackgroundSeconds` here; the default (60s)
  /// keeps hosts that do not model the key — the app — at parity.
  final Duration shellAutoBackgroundAfter;

  const AgentCoreServices({
    required this.baseEnv,
    this.sessionEnvVars,
    this.sandbox,
    this.snapshots,
    this.webSearch,
    this.sqlite,
    this.lsp,
    this.mcp,
    this.shellJobsFactory,
    this.configServiceFactory,
    this.onPasswordPrompt,
    this.memory,
    this.onMemoryChanged,
    this.scheduledMessages,
    this.scheduleSenderMailbox,
    this.onAsk,
    this.onRequestSecret,
    this.isUnattended,
    this.obligationsClose,
    this.workingSet,
    this.sessionSearch,
    this.vision,
    this.transcribe,
    this.visionResolver,
    this.onImageInspectUsage,
    this.mediaFileReadNotes = false,
    this.transcribeAvailable,
    this.transcribeSessionId,
    this.media,
    this.decisions,
    this.browserController,
    this.saveBrowserScreenshot,
    this.extensions = const [],
    this.hubFabric,
    this.mainMailbox,
    this.subagents,
    this.extRuntimeFactory,
    this.sessionRoot,
    this.dynamicMessageSink,
    this.onDeviceProviderFactory,
    this.sessionCwd,
    this.redactionConfig,
    this.approvedSecretLiterals,
    this.shellAutoBackgroundAfter = const Duration(
      seconds: defaultShellAutoBackgroundSeconds,
    ),
    this.telemetry,
    this.keyResolver,
    this.onKeySlotDrift,
  });

  /// The effective key-slot name (and drift hints) for [baseUrl] — the
  /// host-facing ask the CLI kept internal (issue #1322 Gap 2). Null when
  /// no [keyResolver] was supplied.
  HostKeyResolution? resolveKey({
    String? provider,
    required String baseUrl,
    String? model,
    List<String> envNames = const [],
    String? defaultBaseUrl,
    String? activeCustomKeyName,
  }) => keyResolver?.resolveKey(
    provider: provider,
    baseUrl: baseUrl,
    model: model,
    envNames: envNames,
    defaultBaseUrl: defaultBaseUrl,
    activeCustomKeyName: activeCustomKeyName,
  );

  /// The catalog service names this bundle provides — the run-narrowing
  /// input. Names match [CapabilitySpec.requiredServices] keys exactly.
  Set<String> get providedServiceNames => {
    if (sandbox != null) ...{'cubeSpec', 'fsProbe'},
    if (shellJobsFactory != null) 'shellJobFactory',
    if (webSearch != null) 'webSearchSecrets',
    if (mcp != null) 'mcpTransportFactory',
    if (sqlite != null) 'sqliteEngine',
    if (lsp != null) 'lspTransportFactory',
    if (vision != null) 'visionConfig',
    if (transcribe != null) 'transcribeConfig',
    if (browserController != null) 'browserBridgeHandle',
    if (hubFabric != null) 'hubFabric',
    if (subagents != null) 'subagentServices',
    if (extRuntimeFactory != null) 'extRuntimeFactory',
    if (sessionRoot != null) 'sessionRoot',
    if (dynamicMessageSink != null) 'dynamicMessageSink',
    if (onDeviceProviderFactory != null) 'onDeviceProviderFactory',
  };
}

/// The per-run parameters [WiredAgentCore.buildAgentStack] needs to
/// construct the [Agent]. Pure data — the host's callbacks arrive as
/// fields, the builder owns the assembly.
final class AgentWiringSpec {
  final Model model;
  final String systemPrompt;
  final int maxEmptyRetries;

  /// gh-1577: the empty-hiccup retry budget, threaded next to
  /// [maxEmptyRetries] so the CLI and every host can tune it (the loop
  /// default is 3).
  final int emptyHiccupRetries;

  /// gh-1577: first backoff sleep between empty-hiccup retries (tests pin
  /// it to [Duration.zero]).
  final Duration emptyHiccupBaseDelay;

  /// gh-1577: cap on the exponential empty-hiccup backoff.
  final Duration emptyHiccupMaxBackoff;
  final void Function(Object error)? onRunIdleTimeout;
  final void Function()? onRunWatchdogPaused;
  final int? contextWindowCap;
  final StuckToolConfig? stuckTool;

  /// Foreground tool-call budget (issue #1786); `null` = the loop's
  /// defaults (600s budget, offer at B/2).
  final ForegroundCallBudgetConfig? foregroundCall;
  final bool wireDump;
  final OverWindowRelief? overWindowRelief;
  final ToolMisuseBreaker? toolMisuseBreaker;
  final MessageCapPolicy? messageCapPolicy;
  final MessageCapRelief? messageCapRelief;

  /// gh-2461: tools exempt from the identical-call loop guard
  /// (`agent.identicalCallExemptTools`) — watch/polling call sites whose
  /// byte-identical repetition is the tool's own contract.
  final Set<String> identicalCallExemptTools;

  const AgentWiringSpec({
    required this.model,
    required this.systemPrompt,
    this.maxEmptyRetries = 1,
    this.emptyHiccupRetries = 3,
    this.emptyHiccupBaseDelay = const Duration(milliseconds: 500),
    this.emptyHiccupMaxBackoff = const Duration(milliseconds: 8000),
    this.onRunIdleTimeout,
    this.onRunWatchdogPaused,
    this.contextWindowCap,
    this.stuckTool,
    this.foregroundCall,
    this.wireDump = false,
    this.overWindowRelief,
    this.toolMisuseBreaker,
    this.messageCapPolicy,
    this.messageCapRelief,
    this.identicalCallExemptTools = const <String>{},
  });
}

/// The wired core a host shell builds its agent from: the decorated env
/// chain, the capability-gated tool list (canonical order), the plan, and
/// the service instances the host needs to keep handles on (the CLI's
/// `/cube` family drives [sandboxEnv] live).
final class WiredAgentCore {
  /// The (run-narrowed) plan the wired capabilities come from.
  final HostWiringPlan plan;

  /// The services bundle this core was wired over — `buildAgentStack`
  /// reads the host-seam facilities (telemetry, key resolution) from it.
  final AgentCoreServices services;

  /// baseEnv → sandbox (when wired) → session vars (when provided).
  final ExecutionEnv env;

  /// The sandbox layer, when the profile wires the sandbox capability.
  /// Null on hosts without it (`/cube`-style hosts always have one).
  final SandboxedExecutionEnv? sandboxEnv;

  /// Web-egress gate derived from the live sandbox spec; null without a
  /// sandbox.
  final CubeNetworkGate? networkGate;

  /// The shell job board built over [env], when the host provided a
  /// factory for it.
  final ShellJobRegistry? shellJobs;

  /// The capability-gated core tools, in the canonical registration
  /// order (builtins → memory → schedule → ask → secret → vision →
  /// transcribe → media → browser → host extensions). Set at
  /// construction by [wireAgentCore] — a wired core ALWAYS carries its tools (no
  /// post-hoc assignment that a refactor could orphan). Child-safe: the
  /// task executor strips only `task` itself, so the gated task surface
  /// below never rides in this list.
  final List<AgentTool> tools;

  // ---- the builder-owned task/subagent complex (slice 3) ----
  // Null/empty when HostCapability.subagents is off (profile choice or
  // run-narrowing): no orphan handles, no half-wired surface (AC7).

  /// The messaging fabric over the file/hub transports; null when the
  /// profile declares messagingFabric off.
  final MessagingRepository? fabric;

  /// The swappable file layer (hosts re-point it on storage fallback).
  final SwappableMessagingRepository? fileFabric;

  /// The messaging root the file inboxes live under.
  final String? messagesRoot;

  /// The raw file layer under [fileFabric] — the handle the app host's
  /// hub-membership controller needs (issue #402: it swaps the hub
  /// primary over the swappable holder and swaps BACK to this layer).
  /// Null when the fabric is hub-only (no file transport survived).
  final FileMessagingRepository? fileLayer;

  final SubagentManager? subagentManager;
  final A2aManager? a2aManager;
  final SubagentHeartbeat? subagentHeartbeat;
  final TaskToolConfig? taskConfig;

  /// The gated task/monitoring surface (monitoring tools, then `task`
  /// LAST — the canonical pre-conversion order). Child-UNSAFE: kept out
  /// of [tools] so child tool pools never draw it.
  final List<AgentTool> taskSurface;

  /// The wired extension surface (slice 4): per-extension outcome — the
  /// tools that reached the stack, or the profile's off reason (E8) for
  /// the host's UI.
  final List<WiredHostExtension> extensions;

  Agent? _agent;

  WiredAgentCore._({
    required this.plan,
    required this.services,
    required this.env,
    required this.sandboxEnv,
    required this.networkGate,
    required this.shellJobs,
    required this.tools,
    required this.fabric,
    required this.fileFabric,
    required this.fileLayer,
    required this.messagesRoot,
    required this.subagentManager,
    required this.a2aManager,
    required this.subagentHeartbeat,
    required this.taskConfig,
    required this.taskSurface,
    required this.extensions,
  });

  /// Assembles the [ToolRegistry] (core tools first, then the gated task
  /// surface, then [additionalTools] — any residual host surface) and the
  /// [Agent] over it. The model-reading tool closures resolve against
  /// the constructed agent, exactly like the host shells' own
  /// `() => _agent.state.model` today.
  WiredAgentStack buildAgentStack({
    required AgentWiringSpec spec,
    required StreamFunction streamFunction,
    List<AgentTool> additionalTools = const [],
    void Function(String note)? onDuplicate,
  }) {
    // ---- issue #1322 host seams ----
    // Key-slot drift (Gap 2): when the host supplied a resolver, the run's
    // model gets the same boot-time canonical-vs-pinned check the CLI
    // prints — one visible warning instead of a silently empty slot.
    final keyResolver = services.keyResolver;
    if (keyResolver != null) {
      final resolution = keyResolver.resolveKey(
        provider: spec.model.provider,
        baseUrl: spec.model.baseUrl,
      );
      final hint = resolution.driftHint;
      if (hint != null) services.onKeySlotDrift?.call(hint);
    }
    // Telemetry (Gap 3): the adapter subscribes the sink to the agent and
    // wraps the provider leg (requestStart / firstToken / HTTP status on
    // error). Null sink → byte-identical to the pre-telemetry wiring.
    var wiredStream = streamFunction;
    AgentTelemetry? telemetryAdapter;
    final sink = services.telemetry;
    if (sink != null) {
      telemetryAdapter = AgentTelemetry(sink);
      wiredStream = telemetryAdapter.wrapStreamFunction(streamFunction);
    }
    final registry = ToolRegistry([
      ...tools,
      ...taskSurface,
      ...additionalTools,
    ], onDuplicate);
    final agent = _agent = Agent(
      model: spec.model,
      systemPrompt: spec.systemPrompt,
      streamFunction: wiredStream,
      toolRegistry: registry,
      maxEmptyRetries: spec.maxEmptyRetries,
      emptyHiccupRetries: spec.emptyHiccupRetries,
      emptyHiccupBaseDelay: spec.emptyHiccupBaseDelay,
      emptyHiccupMaxBackoff: spec.emptyHiccupMaxBackoff,
      onRunIdleTimeout: spec.onRunIdleTimeout,
      onRunWatchdogPaused: spec.onRunWatchdogPaused,
      contextWindowCap: spec.contextWindowCap,
      stuckTool: spec.stuckTool,
      foregroundCall: spec.foregroundCall,
      wireDump: spec.wireDump,
      overWindowRelief: spec.overWindowRelief,
      toolMisuseBreaker: spec.toolMisuseBreaker,
      identicalCallExemptTools: spec.identicalCallExemptTools,
      messageCapPolicy: spec.messageCapPolicy,
      messageCapRelief: spec.messageCapRelief,
    );
    // gh-2423 C1: the main agent's working-set store. The request
    // builder reads the newest snapshot from the agent's OWN session on
    // EVERY request (the system-channel block); `Agent._runWithLifecycle`
    // publishes it for the run, so the `working_set` tool writes through
    // the store the next request reads. Task children bind their own
    // session (the executor); a null service leaves the agent block-free.
    if (services.workingSet case final workingSetStore?) {
      agent.workingSetStore = workingSetStore;
    }
    telemetryAdapter?.attach(agent);
    return WiredAgentStack(registry: registry, agent: agent);
  }
}

// The canonical core tool list over [services]. Top-level by design:
// [wireAgentCore] computes it BEFORE the core exists and hands it in as a
// constructor parameter — "a wired core always has its tools" holds by
// construction. Media/browser/model closures read the agent lazily
// through [currentAgent] (the agent is built later, in buildAgentStack).
List<AgentTool> _buildCoreTools({
  required HostWiringPlan plan,
  required ExecutionEnv env,
  required CubeNetworkGate? networkGate,
  required ShellJobRegistry? shellJobs,
  required AgentCoreServices services,
  required ConfigService? configService,
  required Agent? Function() currentAgent,
}) {
  final media = services.media;
  final browser = switch (plan.planFor(HostCapability.browserBridge)) {
    WiredCapability() => browserTools(
      controller: services.browserController!,
      // Same decorated env as the vision/transcribe/media tools below
      // (review #1230): one rule — screenshot saves clamp through the
      // cube fs policy too.
      saveScreenshot: (png) => services.saveBrowserScreenshot!(env, png),
    ),
    _ => null,
  };
  return [
    // Core builtins: read/write/edit/list/shell (+ job board, lsp, web
    // search, config, mcp). The nullable params agree with the plan by
    // construction: run-narrowing declared the absent facilities off.
    ...builtinTools(
      env,
      snapshots: services.snapshots ?? HashlineSnapshotStore(),
      webSearch: services.webSearch,
      networkGate: networkGate,
      config: configService,
      model: () => currentAgent()?.state.model,
      // gh-1984: the read auto-route rides the live vision-slot resolver
      // (per-read so slot edits apply without a restart), falling back to
      // the boot value; the side-call's usage joins the host's /cost
      // meter; the audio/video notes are a host opt-in.
      vision: services.visionResolver ?? (() async => services.vision),
      onImageUsage: services.onImageInspectUsage,
      mediaFileReadNotes: services.mediaFileReadNotes,
      transcribeAvailable:
          services.transcribeAvailable ?? (() => services.transcribe != null),
      sqlite: services.sqlite,
      lsp: services.lsp,
      mcp: services.mcp,
      shellJobs: shellJobs,
      onPasswordPrompt: services.onPasswordPrompt,
      redactionConfig: services.redactionConfig,
      approvedSecretLiterals: services.approvedSecretLiterals,
      shellAutoBackgroundAfter: services.shellAutoBackgroundAfter,
    ),
    ...memoryTools(services.memory, onChanged: services.onMemoryChanged),
    ...?services.scheduledMessages == null
        ? null
        : [
            scheduleMessageTool(
              services.scheduledMessages!,
              senderMailbox: services.scheduleSenderMailbox,
            ),
          ],
    // ask / request_secret register UNCONDITIONALLY: a null callback is
    // the tools' documented headless mode (executing throws a StateError
    // the agent loop converts into a graceful "cannot answer questions" /
    // "cannot request secrets" result) — byte-identical to the
    // pre-conversion CLI, which always registered them. Dropping them
    // would surface a bare "Tool ask not found" instead.
    askTool(callback: services.onAsk),
    requestSecretTool(
      callback: services.onRequestSecret,
      unattended: services.isUnattended,
    ),
    // The obligations close path (issue #1380 lifecycle): same
    // always-registered graceful-null contract as ask/request_secret.
    obligationMarkDoneTool(close: services.obligationsClose),
    // The working-set write path (issue #2423 C1; replaces gh-210's
    // `recite_goal`): same contract — the tool is pure SDK and needs no
    // host capability; the store is the main agent's session.
    workingSetTool(store: services.workingSet),
    // Hosts with a real session repository register archive search BEFORE
    // their availability gate. The callback resolves the live session per
    // call; hosts without one keep the capability absent.
    ...?services.sessionSearch == null
        ? null
        : [sessionSearchTool(search: services.sessionSearch!)],
    // Deliberate env-chain change vs the pre-conversion CLI (review,
    // #1230): vision/transcribe/media used to ride the RAW base env and
    // bypassed the sandbox; they now take the decorated chain
    // (base → sandbox → session vars), so image reads, transcription
    // input and media file writes are clamped by the active cube fs
    // policy — closing a sandbox escape, not a regression. The browser
    // screenshot saver rides the same chain (see the browser assembly
    // above) — one rule for every fs-touching tool.
    ...?services.vision == null
        ? null
        : [
            // gh-1984 review thread 7: the tool's own vision spend rides
            // the host sink (the same default the read auto-route gets),
            // so /cost sees inspect_image like every other media call.
            inspectImageTool(
              env,
              services.vision!,
              onUsage: services.onImageInspectUsage,
            ),
          ],
    ...?services.transcribe == null
        ? null
        : [
            transcribeAudioTool(
              env,
              services.transcribe!,
              sessionId: services.transcribeSessionId,
            ),
          ],
    ...?media == null
        ? null
        : [
            // GOAL #28 (issue #2416): capability-conditional birth — a
            // media tool whose slot is unset or marked unsupported is
            // ABSENT (unregistered; the host's /tools names the reason),
            // never present-and-erroring (#1079 rule). Pure
            // configuration checks: no key is resolved here (the async
            // endpoint resolvers keep that at call time).
            ...?mediaGenerationSlotCapability(
                  media.modelsConfig,
                  'imageGeneration',
                ).present
                ? [
                    generateImageTool(
                      env: env,
                      modelsConfig: media.modelsConfig,
                      mainBaseUrl: () => currentAgent()!.state.model.baseUrl,
                      mainModelId: () => currentAgent()!.state.model.id,
                      mainApiKey: media.mainApiKey,
                      resolveKey: media.resolveKey,
                    ),
                  ]
                : null,
            ...?mediaGenerationSlotCapability(
                  media.modelsConfig,
                  'videoGeneration',
                ).present
                ? [
                    generateVideoTool(
                      env: env,
                      modelsConfig: media.modelsConfig,
                      mainBaseUrl: () => currentAgent()!.state.model.baseUrl,
                      mainModelId: () => currentAgent()!.state.model.id,
                      mainApiKey: media.mainApiKey,
                      resolveKey: media.resolveKey,
                    ),
                  ]
                : null,
            modelDocsTool(
              resolve: (category, override) async {
                final model = (override ?? '').trim();
                switch (category) {
                  case ModelDocsCategory.video:
                    final endpoint = await resolveVideoGenerationEndpoint(
                      media.modelsConfig,
                      mainBaseUrl: currentAgent()!.state.model.baseUrl,
                      mainModelId: currentAgent()!.state.model.id,
                      mainApiKey: media.mainApiKey(),
                      resolveKey: media.resolveKey,
                    );
                    if (endpoint == null) return null;
                    return ModelDocsTarget(
                      baseUrl: endpoint.baseUrl,
                      modelId: model.isNotEmpty ? model : endpoint.modelId,
                      apiKey: endpoint.apiKey,
                    );
                  case ModelDocsCategory.image:
                    final endpoint = await resolveImageGenerationEndpoint(
                      media.modelsConfig,
                      mainBaseUrl: currentAgent()!.state.model.baseUrl,
                      mainModelId: currentAgent()!.state.model.id,
                      mainApiKey: media.mainApiKey(),
                      resolveKey: media.resolveKey,
                    );
                    if (endpoint == null) return null;
                    return ModelDocsTarget(
                      baseUrl: endpoint.baseUrl,
                      modelId: model.isNotEmpty ? model : endpoint.modelId,
                      apiKey: endpoint.apiKey,
                    );
                  case ModelDocsCategory.speech:
                  case ModelDocsCategory.music:
                    return null;
                }
              },
            ),
          ],
    // gh-1844: structured decisions via OpenRouter's Decisions API —
    // rides the main connection when (and only when) the main provider
    // is OpenRouter (the tool gates with an actionable error otherwise,
    // before any network call). Its own facility bundle (review): the
    // tool's availability must not depend on the media facility. GOAL
    // #28: the call-time gate is also the BIRTH registration predicate.
    ...?services.decisions == null
        ? null
        : [
            ...?services.decisions!.mainProviderKind() == 'openrouter'
                ? [
                    decideTool(
                      mainBaseUrl: () => currentAgent()!.state.model.baseUrl,
                      mainProviderKind: () =>
                          currentAgent()!.state.model.provider,
                      mainApiKey: services.decisions!.mainApiKey,
                    ),
                  ]
                : null,
          ],
    ...?browser,
  ];
}

/// The registry + agent a host shell drives after wiring.
final class WiredAgentStack {
  final ToolRegistry registry;
  final Agent agent;

  const WiredAgentStack({required this.registry, required this.agent});
}

/// The assembled task/subagent complex (slice 3): the service instances a
/// host shell keeps handles on, plus the gated tool surface.
final class _WiredTaskSurface {
  final SubagentManager subagentManager;
  final A2aManager a2aManager;
  final SubagentHeartbeat subagentHeartbeat;
  final TaskToolConfig taskConfig;
  final List<AgentTool> tools;

  const _WiredTaskSurface({
    required this.subagentManager,
    required this.a2aManager,
    required this.subagentHeartbeat,
    required this.taskConfig,
    required this.tools,
  });
}

/// Assembles the messaging fabric when the (run-narrowed) plan wires
/// [HostCapability.messagingFabric]: the file layer over the session
/// root, the hub primary only when the hub transport survived
/// run-narrowing (hub fabric provided). Independent of the subagent
/// complex — the MAIN inbox drain rides it even where subagents stay
/// off. Null when the profile declares the capability off.
///
/// File-less shapes keep their wired hub: a hub-only (mobile) profile
/// gets the hub repository itself as the fabric — the file transport's
/// absence discards only the file layer, never the whole fabric. A
/// transport state can ALSO survive on transports that declare no host
/// service (a2a rides the subagent bundle's gateway, not a repository):
/// hub-less + file-less then composes nothing — null is the honest
/// answer, the a2a mail path rides the subagent complex directly.
FabricFileFabricFileLayerMessagesRoot? _wireFabric({
  required HostWiringPlan plan,
  required AgentCoreServices services,
}) {
  final fabricPlan = plan.planFor(HostCapability.messagingFabric);
  if (fabricPlan is! WiredCapability) return null;
  final transports = fabricPlan.transports;
  final wantFile = transports.contains('file');
  if (wantFile && services.sessionRoot == null) {
    // E1: run-narrowing guarantees sessionRoot for a wired file
    // transport; a caller bypassing _narrowToServices gets the loud
    // named failure instead of a silent discard.
    throw HostWiringException(
      'Profile "${plan.profile.name}" wires the messagingFabric file '
      'transport but the host provided no sessionRoot (E1: name the '
      'missing service, never a null crash at write time).',
    );
  }
  if (transports.contains('hub') && services.mainMailbox == null) {
    // E1: the hub primary merges mail into a host-named mailbox — a host
    // serving the hub transport must say which one, or say nothing loud.
    throw HostWiringException(
      'Profile "${plan.profile.name}" wires the messagingFabric hub '
      'transport but the host provided no mainMailbox resolver (E1: name '
      'the missing service, never a null crash at mail time).',
    );
  }
  if (!wantFile) {
    // File-less (hub-only/mobile) profile: the wired hub IS the fabric —
    // no file layer to swap and no root to name. Narrowing drops the hub
    // transport when hubFabric is absent, BUT a transport with no
    // declared service (a2a) survives unconditionally — so a file-less
    // state here does NOT prove the hub is present. Hub-less means there
    // is no repository to compose: return null (never a null-deref; the
    // E1 guard above still fires for a hub that DID survive without a
    // mainMailbox resolver).
    final hub = services.hubFabric;
    if (hub == null) return null;
    return (fabric: hub, fileFabric: null, fileLayer: null, messagesRoot: null);
  }
  return buildAgentFabric(
    env: services.baseEnv,
    sessionRoot: services.sessionRoot!,
    sessionCwd: services.sessionCwd,
    homeDir: services.subagents?.homeDir,
    hubFabric: transports.contains('hub') ? services.hubFabric : null,
    // The hub primary merges mail into the MAIN inbox only — resolved
    // lazily by the host once its manager exists. The fallback is dead
    // code without a hub (the E1 guard above covers hub-wired hosts).
    mainMailbox: services.mainMailbox ?? (() => null),
  );
}

/// Assembles the fabric → manager → heartbeat → task/monitoring complex
/// when the (run-narrowed) plan wires [HostCapability.subagents] and the
/// host provided the [SubagentServices] bundle; null otherwise — the
/// capability stays off, the surface stays absent (AC7).
///
/// The complex rides the host's BASE env (the fabric's file inboxes and
/// the JSONL child-session helpers are infrastructure, not tools — the
/// shell wired them identically pre-conversion; the decorated chain
/// remains the rule for fs-touching TOOLS, review #1230).
_WiredTaskSurface? _wireTaskSurface({
  required HostWiringPlan plan,
  required AgentCoreServices services,
  required MessagingRepository? fabric,
  required List<AgentTool> coreTools,
  required Agent? Function() currentAgent,
}) {
  final bundle = services.subagents;
  if (bundle == null ||
      plan.planFor(HostCapability.subagents) is! WiredCapability) {
    return null;
  }
  final manager = SubagentManager(
    parentSessionId: '',
    messaging: fabric,
    selfId: 'main',
    homeDir: bundle.homeDir,
    wakeProcess: bundle.wakeProcess,
    sink: bundle.registrySink,
    source: bundle.registrySource,
  )..machineName = bundle.machineName;
  // A2A remote agents ride the a2a transport (phase 5a): the gateway
  // merges cross-machine `agent_message` mail into the manager.
  final a2a = A2aManager(bundle.a2a);
  final fabricPlan = plan.planFor(HostCapability.messagingFabric);
  if (fabricPlan is WiredCapability && fabricPlan.transports.contains('a2a')) {
    manager.a2aGateway = A2aMailGateway(
      manager: a2a,
      machineName: bundle.machineName,
    );
  }
  final heartbeat = SubagentHeartbeat(
    manager: manager,
    notify: bundle.notifyHeartbeat,
    heartbeatMinutes: bundle.heartbeatMinutes,
    stallMinutes: bundle.stallMinutes,
  )..start();
  // The `task` tool (omp's background subagents): children draw from the
  // child-safe core tool surface (never `task` itself), completions are
  // injected back into the parent conversation as async-result messages.
  // Live accessors, resolved per spawn: a runtime `/provider`/`/model`
  // switch (or a token refresh) re-points the stream function/the agent
  // model, and children spawned afterwards must inherit the LIVE
  // credential — a boot-frozen wiring would send the stale key (401).
  final taskConfig = TaskToolConfig(
    childTools: coreTools,
    streamFunction: () => currentAgent()!.streamFunction,
    model: () => currentAgent()!.state.model,
    rolesResolver: bundle.rolesResolver,
    subagentManager: manager,
    a2aManager: a2a,
    compactionEngine: bundle.compactionEngine,
    // gh-2098: children ride the same `compaction:` trigger tuning the
    // main agent's gate applies.
    compactionTuning: bundle.compactionTuning,
    // gh-1742: children resolve the same registered windows the main
    // agent publishes (invariant 2), under the same owner cap.
    contextWindowRegistry: bundle.contextWindowRegistry,
    contextWindowCap: bundle.contextWindowCap,
    misuseBreaker: bundle.misuseBreaker,
    identicalCallExemptTools: bundle.identicalCallExemptTools,
    deliverableRedactor: bundle.deliverableRedactor,
    // gh-1956: reply auto-spill is the default delivery for oversized
    // reports; the kill switch getter and the durable-artifact seam ride
    // the same config surface.
    replyAutoSpill: bundle.replyAutoSpill,
    deliverableArtifactSink: bundle.deliverableArtifactSink,
    deliverableArtifactSource: bundle.deliverableArtifactSource,
    // gh-2632 rework: every child assistant turn folds into the leg's
    // `token usage:` meter — the exit line covers the whole run.
    onChildTurnUsage: bundle.onChildTurnUsage,
    childSessionFactory: bundle.childSessionFactory,
    // Issue #222: the resume path reopens a child's JSONL session by
    // path so task_resume/task_send continue the child in the SAME file.
    // Issue #427: the reopen rides the same transient-ENOENT retry as
    // every other session open.
    childSessionOpener: jsonlChildSessionOpener(
      services.baseEnv,
      ioRetry: bundle.sessionIoRetry ?? const SessionIoRetryConfig(),
    ),
  );
  // gh-970: a scheduled reminder (or sibling mail) that fires into a
  // finished child's inbox resumes the child in its own session — the
  // child-side analog of the idle inbox wake. The sweep (dedup, status
  // gates) lives on the manager; the resume rides the executor.
  manager.wakeChild = (id) => taskConfig.executor.resumeChild(
    id,
    childInboxWakePrompt,
    resumeSource: childInboxWakeResumeSource,
  );
  final tools = [
    // Issue #222: child messaging IS available on this host — observe
    // reads the child's JSONL transcript; send/resume continue the child
    // in its own session via the session-shared executor. Issue #332:
    // task_cancel reaches inline children (blocking batches, resumes)
    // through the executor's in-flight cancel set — without it the
    // tombstone fallback would fire over LIVE children.
    ...subagentMonitoringTools(
      manager: manager,
      jobs: taskConfig.jobManager,
      // gh-1948: observe resolves a RUNNING child's real JSONL (the
      // registry handle still carries the `<parentId>/<id>` placeholder
      // mid-run) and reads ride the transient-ENOENT retry — the file is
      // being appended to while it is read.
      readMessages: jsonlChildMessageReader(
        services.baseEnv,
        ioRetry: bundle.sessionIoRetry ?? const SessionIoRetryConfig(),
      ),
      resolveSessionPath: bundle.resolveChildSessionPath,
      resumeChild: taskConfig.executor.resumeChild,
      executor: taskConfig.executor,
    ),
    taskTool(config: taskConfig),
  ];
  return _WiredTaskSurface(
    subagentManager: manager,
    a2aManager: a2a,
    subagentHeartbeat: heartbeat,
    taskConfig: taskConfig,
    tools: tools,
  );
}

/// Wires the agent core for [profile] over [services]: run-narrows the
/// profile against the provided services, builds the plan (E1 loud on
/// anything still wired without its services), constructs the env chain
/// and the canonical tool list.
WiredAgentCore wireAgentCore({
  required HostCapabilityProfile profile,
  required AgentCoreServices services,
}) {
  final runProfile = _narrowToServices(
    profile: profile,
    present: services.providedServiceNames,
  );
  final plan = HostWiringBuilder(
    profile: runProfile,
    // E1 input: the narrowed profile only leaves wired what the bundle
    // provides, so the names themselves satisfy the service contract.
    platformServices: {
      for (final name in services.providedServiceNames) name: services,
    },
  ).build();

  // ---- env chain ----
  var env = services.baseEnv;
  SandboxedExecutionEnv? sandboxEnv;
  if (plan.planFor(HostCapability.sandboxEnv) is WiredCapability) {
    final sandbox =
        services.sandbox ??
        (throw HostWiringException(
          'Profile "${plan.profile.name}" wires the sandbox capability but '
          'the host provided no SandboxServices (E1: name the missing '
          'service, never null-crash at runtime).',
        ));
    sandboxEnv = SandboxedExecutionEnv(
      env,
      sandbox.spec,
      homeDir: sandbox.homeDir,
      workspaceRoot: env.cwd,
      pathProbe: sandbox.pathProbe,
      os: sandbox.os,
      onWarning: sandbox.onWarning,
      protectedPaths: sandbox.protectedPaths,
    );
    env = sandboxEnv;
  }
  final sessionVars = services.sessionEnvVars;
  if (sessionVars != null) {
    env = SessionVarsExecutionEnv(env, sessionVars);
  }
  final sandbox = sandboxEnv;
  final networkGate = sandbox == null
      ? null
      : CubeNetworkGate(() => sandbox.activeSpec);

  // ---- env-dependent services ----
  final shellJobs = services.shellJobsFactory?.call(env);
  final configService = services.configServiceFactory?.call(env);

  // backgroundShellJobs is PLAN-gated, not factory-gated (review, #1230):
  // "off means absent from tools AND surfaced tokens" — a host that
  // profiles the capability off but still provides a factory must not
  // see the bash_job board.
  final gatedShellJobs =
      plan.planFor(HostCapability.backgroundShellJobs) is WiredCapability
      ? shellJobs
      : null;

  // ---- host extensions (slice 4, HostExtensionApi) ----
  // The surface RIDES the hostExtensionApi capability cell: a profile
  // declaring it off hides every declared extension with the cell's
  // reason — the same hide-with-reason contract as any off capability
  // (E8). Declared-but-unenforced would make the cell decorative (E2:
  // silence is not a declaration). E6 was enforced at construction
  // (every built-in profile declared); below, the builder resolves each
  // extension against the profile the host actually wires (custom
  // profiles included — a missing state is a wire-time E6 violation).
  // The E7 collision check runs after the task complex assembles.
  final extensionCell = plan.planFor(HostCapability.hostExtensionApi);
  final extensionWiring = extensionCell is WiredCapability
      ? _wireExtensions(
          profileName: profile.name,
          extensions: services.extensions,
        )
      : [
          for (final extension in services.extensions)
            WiredHostExtension(
              extension: extension,
              tools: const [],
              hiddenReason: (extensionCell as HiddenCapability).reason,
            ),
        ];

  // Tools first, core second: the list rides the constructor so a wired
  // core can never exist without its tools. The agent closures read the
  // late-bound agent through the (already-assigned by first use) core.
  late final WiredAgentCore core;
  final sdkTools = _buildCoreTools(
    plan: plan,
    env: env,
    networkGate: networkGate,
    shellJobs: gatedShellJobs,
    services: services,
    configService: configService,
    currentAgent: () => core._agent,
  );
  // The wired extension tools splice after the SDK core — the canonical
  // tail position the raw hostTools list occupied (slice 4).
  final tools = [
    ...sdkTools,
    for (final wired in extensionWiring) ...wired.tools,
  ];
  // The task/subagent complex (slice 3) assembles after the core list —
  // children draw it as their tool pool — and reads the late-bound agent
  // through the same closure. The fabric assembles independently: the
  // MAIN inbox drain rides it wherever messagingFabric wires.
  final fabricAssembly = _wireFabric(plan: plan, services: services);
  final taskComplex = _wireTaskSurface(
    plan: plan,
    services: services,
    fabric: fabricAssembly?.fabric,
    coreTools: tools,
    currentAgent: () => core._agent,
  );
  // E7, over every statically assembled surface — AFTER the complex so
  // its gated surface joins the check, BEFORE anything reaches a registry.
  _rejectToolIdCollisions({
    'the SDK core': sdkTools,
    if (taskComplex != null) 'the task surface': taskComplex.tools,
    for (final wired in extensionWiring.where((w) => !w.isHidden))
      'extension "${wired.extension.name}"': wired.tools,
  });
  core = WiredAgentCore._(
    plan: plan,
    services: services,
    env: env,
    sandboxEnv: sandboxEnv,
    networkGate: networkGate,
    shellJobs: gatedShellJobs,
    tools: tools,
    fabric: fabricAssembly?.fabric,
    fileFabric: fabricAssembly?.fileFabric,
    fileLayer: fabricAssembly?.fileLayer,
    messagesRoot: fabricAssembly?.messagesRoot,
    subagentManager: taskComplex?.subagentManager,
    a2aManager: taskComplex?.a2aManager,
    subagentHeartbeat: taskComplex?.subagentHeartbeat,
    taskConfig: taskComplex?.taskConfig,
    taskSurface: taskComplex?.tools ?? const [],
    extensions: extensionWiring,
  );
  return core;
}

/// Resolves each declared extension against the profile the host wires
/// (slice 4): `on` → its tools wire; `off` → hidden with the reason (E8);
/// a custom profile without a state → wire-time E6 violation. The base
/// profile name drives the lookup — run-narrowing renames the profile
/// (`cli.run`) but an extension's matrix is declared per base profile.
List<WiredHostExtension> _wireExtensions({
  required String profileName,
  required List<HostExtension> extensions,
}) => [
  for (final extension in extensions)
    switch (extension.stateFor(profileName)) {
      null => throw HostWiringException(
        'HostExtension "${extension.name}" declares no state for profile '
        '"$profileName" — declare every profile the host can wire (E6: '
        'built-ins at construction, customs before wiring).',
      ),
      final CapabilityOffState off => WiredHostExtension(
        extension: extension,
        tools: const [],
        hiddenReason: off.reason,
      ),
      _ => WiredHostExtension(
        extension: extension,
        tools: List.unmodifiable(extension.tools),
      ),
    },
];

/// E7, builder edition: tool-id collisions across the statically
/// assembled surfaces are rejected at build time with both registrants
/// named. The [ToolRegistry]'s own replace-and-note leniency stays for
/// the child-pool contract (issue #862) and the per-run
/// `buildAgentStack(additionalTools:)` surface — the STATIC host/SDK
/// wiring gets the loud check instead, because an extension id colliding
/// with a core tool would silently override SDK behavior.
void _rejectToolIdCollisions(Map<String, List<AgentTool>> groups) {
  final owner = <String, String>{};
  void claim(String registrant, Iterable<AgentTool> tools) {
    for (final tool in tools) {
      final previous = owner[tool.name];
      if (previous != null) {
        throw HostWiringException(
          'Tool-id collision at build time (E7): "${tool.name}" is '
          'registered by both $previous and $registrant — the builder '
          'never silently replaces a tool; rename one of the two.',
        );
      }
      owner[tool.name] = registrant;
    }
  }

  for (final MapEntry(key: registrant, value: tools) in groups.entries) {
    claim(registrant, tools);
  }
}

/// Run-narrows [profile] against the service names the host provided:
/// wired capabilities with absent required services turn `off(reason)`;
/// wired transports with absent per-transport services are dropped (to
/// zero = `off`). Unwired capabilities and fully-served states pass
/// through untouched.
HostCapabilityProfile _narrowToServices({
  required HostCapabilityProfile profile,
  required Set<String> present,
}) {
  String missingServices(Set<String> services) =>
      (services.difference(present).toList()..sort()).join(', ');
  final overrides = <HostCapability, CapabilityState>{};
  for (final capability in HostCapability.values) {
    final state = profile.stateFor(capability);
    if (state is CapabilityOffState) continue;
    final spec = hostCapabilityCatalog[capability]!;
    final wiredTransports = switch (state) {
      CapabilityOnState() => hostCapabilityTransports[capability]!.defaults,
      CapabilityTransportState(:final transports) => transports,
      CapabilityOffState() => const <String>{},
    };
    final missingBase = spec.requiredServices.difference(present);
    if (missingBase.isNotEmpty) {
      overrides[capability] = CapabilityOffState(
        'not wired this run: platform service(s) '
        '${missingServices(spec.requiredServices)} not provided (config '
        'section absent, or the host lacks the facility)',
      );
      continue;
    }
    final kept = {
      for (final transport in wiredTransports)
        if (spec.requiredServicesByTransport[transport]
                ?.difference(present)
                .isEmpty ??
            true)
          transport,
    };
    if (kept.length == wiredTransports.length) continue;
    final dropped = wiredTransports.difference(kept).toList()..sort();
    if (kept.isEmpty) {
      overrides[capability] = CapabilityOffState(
        'not wired this run: transport(s) $dropped dropped — their platform '
        'services were not provided',
      );
    } else {
      overrides[capability] = CapabilityTransportState(
        kept,
        'transport(s) $dropped dropped this run: their platform services '
        'were not provided; the remaining transports still wire',
      );
    }
  }
  if (overrides.isEmpty) return profile;
  return profile.narrowed(overrides, name: '${profile.name}.run');
}
