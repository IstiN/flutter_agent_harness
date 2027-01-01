// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:fa/boot/host_connection_resolver.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/services/agent_network_controller.dart';
import 'package:fa/services/tools_availability_store.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/prompts.g.dart';
import 'package:fa/transformers_js/transformers_js_service.dart';
import 'package:fa/transformers_js/transformers_js_stream_function.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_service.dart';
import 'package:fa/webllm/webllm_stream_function.dart';
import 'package:fa/webllm/webllm_types.dart';
import 'package:fa/services/app_log.dart';
import 'agent_service.dart';
import 'agent_service_background_runtime.dart';
import 'agent_service_connection_guard.dart';
import 'agent_service_office_readiness.dart';
import 'agent_service_prompt.dart';

/// Backend wiring of [AgentService]: the stream-function picker, the
/// redaction + approval attachment, the skills/tools consent setters,
/// the system-prompt composition, and the secret-request host
/// handlers. The state they drive lives on the class in
/// `agent_service.dart` (extensions hold no instance state; shared
/// members are reached through the facade exports).
extension AgentServiceWiring on AgentService {
  /// Picks the stream function for [config]'s backend: the on-device
  /// bridges for `webllm`/`transformers_js`, the HTTP adapters
  /// otherwise. HTTP adapters get the live session id as the prompt-cache
  /// affinity key (resolved lazily — the session is created after this).
  /// Internal: shared across the agent_service facade files.
  StreamFunction streamFunctionFor(AgentConfig config) {
    if (config.providerKind == webLlmProviderKind) {
      return webLlmStreamFunction(createWebLlmService());
    }
    if (config.providerKind == transformersJsProviderKind) {
      return transformersJsStreamFunction(createTransformersJsService());
    }
    // CodeMie: the credential form decides the slot (gh-2795). A
    // COOKIE jar rides model.headers (set by toModel); pass an empty
    // key so the adapter skips `Authorization: Bearer`. A JWT
    // credential must KEEP its key — the adapter turns it into
    // `Authorization: Bearer <jwt>`; blanking it (or sending it as a
    // cookie) mis-shapes the request and 302-loops every chat turn.
    final apiKey =
        isCodeMieProvider(config.baseUrl) && !isCodeMieJwtToken(config.apiKey)
        ? ''
        : config.apiKey;
    String? Function() rowLabel = () => connectionDisplayName(
      bootProviderRegistry,
      config.baseUrl,
    ); // null = pass-through, no registry row to name.
    // The bare provider stream — the host decorator must see the RAW
    // error text (leading `NNN:` status + structured rate-limit info);
    // the row-label auth decoration wraps it from OUTSIDE so a passed-
    // through failure still names the row.
    StreamFunction providerFor(String key) => providerStreamFunction(
      config.providerKind,
      key,
      sessionId: () => session?.cachedId,
    );
    // The host-session seam (gh-2391): requests riding the host entry get
    // the quota notice + one silent bridge re-resolution. Non-host (and
    // stock) connections keep the exact pre-2391 stream shape.
    if (!HostSessionHandle.instance.serves(config.baseUrl)) {
      return decorateAuthErrors(providerFor(apiKey), rowLabel);
    }
    return decorateAuthErrors(
      decorateHostSession(
        providerFor(apiKey),
        config,
        rebuildWithKey: providerFor,
      ),
      rowLabel,
    );
  }

  /// Composes redaction hooks onto the agent so secret values never reach
  /// the model, the transcript, or the session files. Attached even for an
  /// empty redactor: `request_secret` grants register values at runtime and
  /// must be masked from that point on (an empty redactor's hooks are a
  /// cheap pass-through).
  /// Internal: shared across the agent_service facade files.
  void attachRedactor(
    SecretRedactor? redactor, [
    Map<String, String> bootSecrets = const {},
  ]) {
    // Seed for the live re-enable ([AgentServiceAppConfig]).
    if (bootSecrets.isNotEmpty) this.bootSecrets = bootSecrets;
    if (redactor == null) return;
    attachSecretRedactor(agent, redactor);
    // The layered pipeline (issue #24), now config-driven (AC4); a
    // yaml-disabled one stays null, exactly like the CLI.
    if (yamlRedactConfig is RedactionConfig && !yamlRedactConfig!.enabled) {
      return;
    }
    redactionPipeline ??= RedactionPipeline(
      registeredSecrets: [
        for (final value in bootSecrets.values)
          if (value.length >= SecretRedactor.minValueLength) value,
      ],
      config: yamlRedactConfig ?? const RedactionConfig(),
    );
    attachRedactionPipeline(agent, redactionPipeline!);
  }

  /// Registers a secret into both masking systems (legacy exact redactor
  /// + the layered pipeline's registered layer).
  /// Internal: shared across the agent_service facade files.
  void registerRedactionSecret(String name, String value) {
    redactor?.register(name, value);
    redactionPipeline?.registerSecret(value);
  }

  /// Attaches the approval gate. The prompt surface is [approvalPromptHandler]
  /// — installed by the chat screen, which owns a [BuildContext]; until then
  /// (and whenever it is unset) prompt-policy calls are denied, the safe
  /// default for a sandbox.
  /// Internal: shared across the agent_service facade files.
  void attachApprovalPrompt() {
    approval.prompt = (request) async {
      final handler = approvalPromptHandler;
      if (handler == null) return ApprovalDecision.deny;
      final beforeMode = approval.mode;
      final decision = await handler(request);
      AppLog.i(
        'approval',
        'host prompt tool=${request.toolName} tier=${request.tier.name} '
            'mode=${beforeMode.name}->${approval.mode.name} '
            'decision=${decision.name}',
      );
      if (decision == ApprovalDecision.approveAlways) {
        approval.allowAlways(request.toolName);
        unawaited(syncBackgroundRuntimeConfig());
      }
      return decision;
    };
    attachApproval(agent, approval);
  }

  /// The composed registry's tool names, in registration order (issue
  /// #692 AC1 tests): pins the per-host availability floor — surfaces the
  /// sandbox cannot run (LSP, MCP servers, DAP, checkpoints, the sqlite
  /// engine) must be ABSENT from the app registry, not merely error at
  /// call time.
  @visibleForTesting
  List<String> get registeredToolNamesForTest => [
    for (final tool in agent.state.tools) tool.name,
  ];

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

  /// The current consent for third-party skill discovery (`.claude`,
  /// `.github/skills`, `.codex`). Default: [SkillsAccess.granted].
  SkillsAccess get skillsAccess => skillsAccessValue;

  // gh-1848: the extension `setSkillsAccess` twin was DELETED as dead code —
  // class members always shadow extension members, and `AgentService` declares
  // its own `setSkillsAccess` (agent_service.dart), so this copy could never
  // execute (no explicit `AgentServiceWiring(...)` application exists in the
  // repo; verified with a resolution repro on the standalone SDK). The live
  // member on the class is the one under test.

  /// The base system prompt plus the skills/context suffix (kept as one
  /// place so model/provider switches preserve the sections).
  String composeSystemPrompt(AgentConfig config) {
    final base = effectiveAgentSystemPrompt(config, redactor);
    final parts = [
      base,
      ?_projectMountNote(),
      if (promptSuffix.isNotEmpty) promptSuffix,
      if (memorySection.isNotEmpty) memorySection,
      if (_messagingSection().isNotEmpty) _messagingSection(),
      // gh-2653: content-free Office readiness status — early requests get
      // an honest "Office is starting/unavailable; use Retry" answer
      // instead of a failing mail-tool call. gh-2680: the service-aware
      // twin additionally names the transient ready-without-install
      // mismatch instead of falling silent.
      ?officeReadinessServicePromptNote(),
    ];
    return parts.join('\n\n');
  }

  /// The `## Agent messaging` prompt section: the agent's own mailbox in
  /// the fabric + how discovery/addressing work. Empty until the session
  /// (and thus the mailbox prefix) exists.
  String _messagingSection() {
    final manager = subagentManagerValue;
    if (manager == null ||
        manager.messaging == null ||
        manager.mailboxPrefix.isEmpty) {
      return '';
    }
    return appMessagingSectionPrompt.replaceAll(
      '{{mailbox}}',
      manager.mailboxOf(manager.selfId),
    );
  }

  /// Re-reads the `<memory>` section from the memory stores and recomposes
  /// the prompt when it changed.
  /// Internal: shared across the agent_service facade files.
  Future<void> refreshMemorySection() async {
    final controller = memoryController;
    final config = this.config;
    if (controller == null || config == null) return;
    final section = await controller.formatPromptSection();
    if (section == memorySection) return;
    memorySection = section;
    agent.state.systemPrompt = composeSystemPrompt(config);
  }

  /// The project-folder mount note for the system prompt (macOS): tells the
  /// model where the mounted project lives for file tools and the shell.
  String? _projectMountNote() {
    // [AgentService.create] always wraps the shared env in
    // [SecretsExecutionEnv]; look through it for the mount env.
    final mountEnv = resolveProjectMountEnv(env);
    if (mountEnv == null) return null;
    final root = mountEnv.mountedRoot;
    if (root == null) return null;
    return 'A project folder is mounted at $projectMountSegment '
        '(host: $root). File tools take $projectMountSegment/... paths; '
        'shell commands work on the host path directly (cd $root).';
  }

  /// Recomposes the system prompt after the project-folder mount changes
  /// (the file browser's open/unmount flow).
  void refreshProjectMountPrompt() {
    final config = this.config;
    if (config != null) {
      agent.state.systemPrompt = composeSystemPrompt(config);
    }
  }

  /// The memory LLM slot, resolved per call: the `smol` task-model override
  /// when one is set (settings change mid-session), else the main model.
  /// Internal: shared across the agent_service facade files.
  HarnessLlmSlot? resolveMemoryLlmSlot() {
    final role = taskRolesResolver?.resolveRole(smolModelRole);
    if (role != null) return role;
    return (model: agent.state.model, stream: agent.streamFunction);
  }

  /// Routes the ask tool's questions to the installed [askHandler].
  /// Internal: shared across the agent_service facade files.
  Future<List<AskAnswer>?> answerAskQuestions(
    List<AskQuestion> questions,
  ) async {
    final handler = askHandler;
    if (handler == null) return null;
    return handler(questions);
  }

  /// Routes the `request_secret` tool to the installed
  /// [secretRequestHandler] and makes a grant live: persisted into the Keys
  /// store, injected into the running shell environment, and registered with
  /// the redactor — so the next run's system-prompt name list, bash `$NAME`
  /// expansion, and transcript redaction all pick it up.
  /// Internal: shared across the agent_service facade files.
  Future<RequestSecretResult?> handleSecretRequest(
    String name,
    String reason,
  ) async {
    final handler = secretRequestHandler;
    if (handler == null) return null;
    final result = await handler(name, reason);
    if (result == null) return null;
    return acceptSecretGrant(result);
  }

  /// The merged host secrets the agent runs with (dotenv + saved keys +
  /// `request_secret` grants) — the read surface behind the JS apps'
  /// `jsr.fa.keys.list/get` bridge. Empty for services built around a
  /// pre-constructed [Agent].
  Map<String, String> hostSecrets() =>
      secretsEnv?.secretsSnapshot() ?? const {};

  /// The Keys settings section is the production revocation path
  /// (gh-1444 E3): the store's ChangeNotifier fires on every save/delete
  /// and this reconcile mirrors the delta into the live env — a deleted
  /// name has its value revoked ([SecretsExecutionEnv.revokeSecret] keeps
  /// the NAME on the roster so `env` renders `NAME: ABSENT`), a saved name
  /// is (re-)injected. Names the store never carried (dotenv entries,
  /// `request_secret` grants) are never revoked by a store edit.
  /// Internal: shared across the agent_service facade files.
  /// Role-resolver secrets: the live secrets snapshot PLUS the host-session
  /// bridged key under its endpoint key slot. The host key is memory-only
  /// (never in the secrets store), so without this a role pinned to the
  /// main AIIN model failed with `missing API key: FA_KEY_API_AIIN_BY`.
  Map<String, String> roleSecretsSnapshot([Map<String, String>? base]) {
    final out = <String, String>{...?base ?? secretsEnv?.secretsSnapshot()};
    final host = HostSessionHandle.instance.state;
    if (host != null && host.bridgedKey.isNotEmpty) {
      out[CustomProviderRegistry.keyNameFor(host.provider.baseUrl)] =
          host.bridgedKey;
    }
    return out;
  }

  /// The role-resolver stream factory: a role pinned to the HOST-SESSION
  /// endpoint rides the MAIN agent's live stream — the same decorated host
  /// connection the chat uses (bridge key re-resolution, quota notice and
  /// the product's own wire) instead of a parallel provider stream whose
  /// browser fetch fails under the host-only shell. Any other endpoint (a
  /// role with its own provider/key) keeps the stock per-kind stream.
  StreamFunction roleStreamFactoryFor(String kind, String apiKey) {
    return (model, context, {cancelToken}) {
      final host = HostSessionHandle.instance.state;
      if (host != null && HostSessionHandle.instance.serves(model.baseUrl)) {
        return agent.streamFunction(model, context, cancelToken: cancelToken);
      }
      return providerStreamFunction(
        kind,
        apiKey,
        sessionId: () => session?.cachedId,
      )(model, context, cancelToken: cancelToken);
    };
  }

  void reconcileSessionKeySecrets() {
    final env = secretsEnv;
    final store = sessionKeys;
    if (env == null || store == null) return;
    final savedNames = store.names.toSet();
    for (final name in storeSecretNames.difference(savedNames).toList()) {
      env.revokeSecret(name);
      storeSecretNames.remove(name);
    }
    for (final name in savedNames) {
      final value = store.valueOf(name);
      if (value == null || value.isEmpty) continue;
      if (env.secretsSnapshot()[name] == value) continue;
      env.addSecrets({name: value});
      taskRolesResolver?.addSecret(name, value);
      registerRedactionSecret(name, value);
      storeSecretNames.add(name);
    }
  }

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
    taskRolesResolver?.addSecret(result.name, result.value);
    registerRedactionSecret(result.name, result.value);
    return RequestSecretResult(
      name: result.name,
      value: result.value,
      persisted: sessionKeys != null,
    );
  }

  /// The user's per-tool availability choices (the app twin of the CLI
  /// `tools:` section; persisted via [ToolsAvailabilityStore]).
  ToolsConfig get toolsConfig => toolsAvailability.config;

  /// Model id of the active backend, read live from the agent's model state;
  /// the settings Task models section uses it as the editor's placeholder.
  String get agentModelId => agent.state.model.id;

  /// The agent's opt-in hub membership (issue #402) — surfaces read the
  /// live state and toggle the join from here.
  AgentNetworkController get agentNetwork =>
      agentNetworkValue ??
      (throw StateError('agentNetwork before initialize()'));
}
