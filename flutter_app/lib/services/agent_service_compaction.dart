// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// A real library (partless transition #2546): top-level helpers and the
// trailing compaction hooks / store-view classes live here; shared state
// is reached through the agent_service.dart facade exports.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:fa_ui/fa_ui.dart' show FaChatMessage;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';
import 'compaction_engine_loader.dart';

import 'package:fa/services/task_models_store.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_types.dart';

import 'agent_service.dart';

/// Configuration needed to talk to a provider.
final class AgentConfig {
  AgentConfig({
    required this.providerKind,
    required this.modelId,
    required this.baseUrl,
    required this.apiKey,
    this.systemPrompt,
    this.contextWindow = fallbackContextWindow,
    this.maxTokens = fallbackMaxTokens,
    this.supportsImages,
    this.thinkingLevel,
  });

  /// Provider adapter kind: `openai-completions`, `anthropic`, `google`,
  /// `webllm` (on-device, web — see `lib/webllm/`) or `transformers_js`
  /// (on-device, web — see `lib/transformers_js/`).
  final String providerKind;

  /// Model id passed to the provider.
  final String modelId;

  /// Provider base URL (e.g. OpenRouter `https://openrouter.ai/api/v1`).
  /// Empty for on-device providers.
  final String baseUrl;

  /// API key for the provider. Empty for on-device providers.
  final String apiKey;

  /// Optional system prompt override.
  final String? systemPrompt;

  /// Context window reported to the agent loop (drives overflow/compaction
  /// heuristics). Small for on-device models.
  final int contextWindow;

  /// Output-token cap reported to the agent loop.
  final int maxTokens;

  /// Whether the model accepts image input. When null (session restores,
  /// tests, programmatic configs) the vision heuristic
  /// [modelIdSuggestsVision] decides from [modelId]; the settings form
  /// passes the user's explicit checkbox value.
  final bool? supportsImages;

  /// Optional thinking/reasoning rung (`minimal|low|medium|high`); null is
  /// "off" (no reasoning request).
  final String? thinkingLevel;

  /// A copy with a different model id — used when a persisted session
  /// records the model it was run with (CLI sessions carry it in their
  /// metadata): reopening the session must run THAT model, not the
  /// default chat model.
  AgentConfig withModelId(String id) => AgentConfig(
    providerKind: providerKind,
    modelId: id,
    baseUrl: baseUrl,
    apiKey: apiKey,
    systemPrompt: systemPrompt,
    contextWindow: contextWindow,
    maxTokens: maxTokens,
    supportsImages: supportsImages,
    thinkingLevel: thinkingLevel,
  );

  Model toModel() => Model(
    id: modelId,
    name: modelId,
    api: providerKind,
    provider: providerKind,
    baseUrl: baseUrl,
    reasoning: thinkingLevel != null,
    thinkingLevel: thinkingLevel,
    contextWindow: contextWindow,
    maxTokens: maxTokens,
    // CodeMie auth splits by credential form (gh-2795): a COOKIE jar
    // rides model.headers as the `cookie` entry (the adapter skips
    // `Authorization: Bearer` when the key is empty), while a JWT
    // credential IS the key — `Authorization: Bearer <jwt>` — and must
    // never be copied into the cookie slot (a raw JWT is not a
    // `name=value` pair; the gateway would see neither form). The
    // always-on client header (issue #2426) rides either way: the
    // gateway picks the billing budget by it, and a header-less request
    // 429s against the personal budget.
    headers: isCodeMieProvider(baseUrl) && apiKey.isNotEmpty
        ? isCodeMieJwtToken(apiKey)
              ? codeMieRequestHeaders // Bearer key — no cookie header
              : {...codeMieRequestHeaders, 'cookie': apiKey}
        : null,
    input: [
      'text',
      if (supportsImages ?? modelIdSuggestsVision(modelId)) 'image',
    ],
  );
}

/// A UI-facing chat message: one of `user`, `assistant`, `thinking`,
/// `tool`, `system`. Alias of the shared fa_ui type — new code should use
/// [FaChatMessage] directly.
typedef FahChatMessage = FaChatMessage;

/// Whether [baseUrl] points at a CodeMie organization (SSO/cookie-based
/// auth). CodeMie providers authenticate via the full cookie string sent as
/// a `Cookie:` header (riding in [Model.headers]) instead of a Bearer key —

/// The in-chat compaction-failure notice lead (gh-1077 AC2): names WHERE
/// to fix the summarizer — the app's Quick-model slot IS the `smol` role.
/// The IT suite asserts this string; change both together.
const String appCompactionFailureNoticeLead =
    'Context compaction failed — nothing was summarized and no history '
    'was lost. Fix the summarizer in Settings → Task models → Quick '
    'model (or check the main connection key/quota).';

/// The full in-chat notice: the lead plus the underlying error.
String appCompactionFailureNotice(Object error) =>
    '$appCompactionFailureNoticeLead\n$error';

/// [AutoCompactorHooks] impl for the Flutter chat sheet. The chat list is
/// rebuilt from `state.messages` at the end of the run, so per-pass UX
/// stays silent; FAILURES are recorded and surfaced after the rebuild as
/// an in-chat system notice (gh-1077 AC2 — a failed compaction used to be
/// a silent per-turn no-op until the provider hard-overflowed).
class _AutoCompactorFlutterHooks implements AutoCompactorHooks {
  _AutoCompactorFlutterHooks(this.failures);

  /// Errors recorded via [onBothRolesFailed] — one entry per exhausted
  /// summarizer ladder. `maybeAutoCompact` turns the last one into the
  /// chat notice once the transcript rebuild is done.
  final List<Object> failures;

  @override
  void onDelta(String delta) {}

  @override
  void onAttemptStart(String label, int attempt, Duration budget) {}

  @override
  void onPass(AutoCompactorPass pass) {}

  @override
  void onRetry(int attempt, int maxAttempts, Duration backoff, Object error) {}

  @override
  void onDone(int passes, int tokens, {String? reason}) {}

  @override
  void onBothRolesFailed(Object lastError) => failures.add(lastError);
}

/// A live [Map] view of the [TaskModelsStore]'s role overrides in
/// `roles:` config shape. Reads through on every access, so settings edits
/// resolve on the next `task` spawn without rebuilding the agent (used by
/// [taskRolesResolver]).
///
/// Public (gh-1077): this IS the documented app-stores → roles mapping —
/// one [ModelRef] per configured role — and the AC5 parity test drives it
/// against the CLI's roles config over the same inputs.
final class StoreBackedRolesMap
    with MapMixin<String, List<ModelRef>>
    implements Map<String, List<ModelRef>> {
  /// [fallback] carries the yaml `roles:` chains (issue #1078): a store
  /// miss reads through to it (E1 — the explicit app-UI store wins, yaml
  /// fills the gaps). The store is null when no TaskModelsStore was
  /// wired (yaml-only services).
  StoreBackedRolesMap(this._store, {Map<String, List<ModelRef>>? fallback})
    // ignore: prefer_initializing_formals
    : _fallback = fallback;

  final TaskModelsStore? _store;
  final Map<String, List<ModelRef>>? _fallback;
  @override
  List<ModelRef>? operator [](Object? key) {
    if (key is! String) return null;
    final config = _store?.overrideFor(key);
    if (config != null) {
      return [
        ModelRef(
          provider: config.providerKind,
          modelId: config.modelId,
          apiKeyName: config.apiKeyName,
          baseUrl: config.baseUrl,
          // gh-2660: a deliberate keyless role ref serves the EMPTY
          // credential instead of probing a secret that does not exist.
          keyless: config.keyless,
          thinkingLevel: config.thinkingLevel,
        ),
      ];
    }
    return _fallback?[key];
  }

  @override
  Iterable<String> get keys => {
    ...?_store?.configuredRoles,
    ...?_fallback?.keys,
  }.toList(growable: false);

  @override
  void operator []=(String key, List<ModelRef> value) =>
      throw UnsupportedError('read-only');

  @override
  void clear() => throw UnsupportedError('read-only');

  @override
  List<ModelRef>? remove(Object? key) => throw UnsupportedError('read-only');
}

/// The compaction window sizing + the auto-compact trigger — extension on
/// [AgentService] living in this part to keep the main file under the
/// 2800-line guard (same library, so private members resolve).
extension CompactionWindowSizing on AgentService {
  /// Compaction thresholds for the active model (gh-1077): resolved by the
  /// SHARED host wiring the CLI also computes through — the effective
  /// window under the owner cap (`agent.contextWindowCap`, applied by
  /// [resolveCompactionHostWiring] via [effectiveContextWindow]), scaled by
  /// [CompactionSettings.forWindow] to the conversation window (the model's
  /// context window minus the system-prompt overhead). pi's fixed defaults
  /// exceed the whole window of an on-device model, so the same settings
  /// cannot serve hosted 128k models and 8k WebLLM presets.
  CompactionSettings get compactionSettings => _compactionWiring.settings;

  /// The app's compaction engine (issue #148 D8, default flip #287):
  /// project .fah/config.yaml < ~/.fah/config.yaml, default structured.
  CompactionEngine get appCompactionEngine =>
      loadAppCompactionEngine(env.sessionCwd) ?? CompactionEngine.structured;

  /// The host wiring for the live agent (gh-1077). The smol summarizer is
  /// resolved lazily by [maybeAutoCompact] — a broken smol chain must not
  /// fail the pre-run gate — so it is not part of this getter. Exposed for
  /// the parity/window tests; [_conversationWindow] rides inside it.
  @visibleForTesting
  CompactionHostWiring get compactionWiringForTest => _compactionWiring;

  /// The window left for the conversation after [_systemOverheadTokens]
  /// and the owner cap; `0` when the prompt alone exhausts the model
  /// window (compaction then has nothing sensible to plan against).
  @visibleForTesting
  int get conversationWindowForTest => _compactionWiring.conversationWindow;

  CompactionHostWiring get _compactionWiring => resolveCompactionHostWiring(
    mainModel: agent.state.model,
    contextWindowCap: contextWindowCap,
    systemOverheadTokens: _systemOverheadTokens,
    // GOAL #2394 (host parity): the same `compaction:` tuning keys the
    // CLI resolves — soft line, hand-over budget, hysteresis.
    tuning: compactionTuningOverride ?? appCompactionTuning,
  );

  /// Estimated tokens the provider counts against the context window on top
  /// of the transcript: the rendered system prompt plus — for the chat-only
  /// on-device backends (WebLLM, transformers.js), whose stream functions
  /// run through the prompt-tools wrapper — the tool instructions appended
  /// to that prompt. The wrapper's instruction block outweighs the base
  /// system prompt several times over, so ignoring it would size compaction
  /// against a window the engine does not actually have.
  int get _systemOverheadTokens {
    var system = agent.state.systemPrompt;
    if (providerKindValue == webLlmProviderKind ||
        providerKindValue == transformersJsProviderKind) {
      system = '$system\n\n${promptToolInstructions(agent.state.tools)}';
    }
    return estimateTokens(UserMessage.text(system));
  }

  /// Auto-compaction after each completed run (CLI parity): the shared
  /// [AutoCompactor] in core drives the multi-pass loop + smol→main
  /// fallback + transient retry. This wrapper resolves the host wiring
  /// (gh-1077: the same shared resolution the CLI computes through),
  /// builds the per-host smol/main summarizers, and surfaces failures
  /// in-chat instead of silently no-oping.
  Future<bool> maybeAutoCompact({bool postRun = false}) async {
    // GOAL #2394 (D6/E37): tags ride the wire only under the structured
    // engine — re-resolved per run like the engine itself (the Settings
    // picker edits apply without a restart).
    agent.recordTagsEnabled =
        appCompactionEngine == CompactionEngine.structured;
    final wiring = _compactionWiring;
    handOverTrigger.hysteresis.turns =
        wiring.handOverHysteresisTurns ?? handOverHysteresisTurnsDefault;
    if (session == null || !wiring.enabled) return false;
    final conversationWindow = wiring.conversationWindow;
    if (conversationWindow <= 0) return false;
    final settings = wiring.settings;
    // The same request-size basis as the loop's over-window guard and the
    // CLI's compaction gate: transcript estimate PLUS the system-prompt /
    // tool-schema overhead when no provider-usage anchor prices them in —
    // the threshold must trip on what the next request actually carries.
    final transcriptTokens = estimateRequestTokens(
      agent.state.messages,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
    );
    final hard = shouldCompact(transcriptTokens, conversationWindow, settings);
    // GOAL #2394 (AC11/D8): the POST-RUN soft line arms the merged
    // hand-over alone — in the [soft, hard) band, muted by the hysteresis
    // for N user turns after any run. The over-window relief stays
    // hard-only: the hard guard is never suppressed.
    final soft =
        !hard &&
        postRun &&
        handOverTrigger.softReached(
          tokens: transcriptTokens,
          window: conversationWindow,
          settings: settings,
          softRatio: wiring.softRatio,
        );
    if (!hard && !soft) return false;
    // The whole transcript fits in the kept region: compaction could not
    // drop anything. (A single oversized message can still overflow the
    // engine — that surfaces as a readable run error, not a compaction
    // loop.)
    if (transcriptTokens <= settings.keepRecentTokens) return false;

    // smol resolved AFTER the gate (CLI parity): a broken smol chain must
    // not turn every prompt into a compaction failure — only an actual
    // compaction run can, and that surfaces as the in-chat notice.
    final smolSlot = _resolveCompactionSmol();

    // gh-2554: the session instance the compaction writes through, kept
    // across the run. The external-file watcher may swap `session` to a
    // fresh open WHILE this run is in flight (the run's own persist
    // flush triggers it) — the fresh open's index predates this run's
    // appends, so the post-run transcript rebuild must read the WRITING
    // instance, never the post-swap one.
    final compactionSession = session!;

    final failures = <Object>[];
    try {
      await AutoCompactorFactory(
        session: compactionSession,
        state: agent.state,
        window: conversationWindow,
        settings: settings,
        sources: AutoCompactorSources(
          smolStream: smolSlot?.stream,
          smolModel: smolSlot?.model,
          mainStream: agent.streamFunction,
          mainModel: agent.state.model,
        ),
        hooks: _AutoCompactorFlutterHooks(failures),
        prompts: const CompactionPrompts(),
        // The engine rides the same config chain as the CLI (issue #148
        // D8, default flip #287): project .fah/config.yaml < ~/.fah/
        // config.yaml, default structured. Resolved per compaction so
        // edits apply without a restart (the Settings picker relies on
        // this — a flip takes effect at the NEXT compaction).
        engine: appCompactionEngine,
        // gh-1409: the enabled skills' operative lines ride every
        // summarization prompt as the verbatim-preserve pinned block.
        operativeSkills: agent.operativeSkills,
        // GOAL #2394 (AC1/AC2): the last main request as sent (S0) — a
        // snapshot valid for the session's model selects the merged
        // hand-over (cache-affine prefix); the budget knob is
        // `compaction.handOver.maxTokens`.
        requestSnapshot: agent.requestSnapshots.validFor(agent.state.model),
        handOverMaxTokens: wiring.handOverMaxTokens ?? handOverMaxTokensDefault,
        // GOAL #2394 (AC11): the post-run soft line armed this run.
        softTriggered: soft,
      ).run();
      // The run may have appended records — the projection the snapshot
      // described is no longer the live one.
      agent.invalidateRequestSnapshot('compaction run');
    } on Object catch (error) {
      // A throwing run (unresolvable summarizer chain, engine crash) is a
      // compaction failure like any other: the session stays intact
      // (failure-safe append — nothing is ever lost) and the user learns
      // why instead of watching silent no-ops.
      failures.add(error);
    }

    // The AutoCompactor replaces `state.messages` on success; rebuild the
    // chat view from the session records (gh-2554): compaction cards and
    // expand controls replace the raw marker user bubbles, and the view
    // stays aligned with the wire projection the compactor just wrote.
    persistedCount = agent.state.messages.length;
    await rebuildTranscriptFromSession(session: compactionSession);
    // Surface the failure AFTER the rebuild so the notice is not wiped
    // (gh-1077 AC2): an in-chat system note naming where to fix the
    // summarizer, plus the debug log for post-mortems.
    if (failures.isNotEmpty) {
      final error = failures.last;
      AppLog.i('compaction', 'auto-compaction failed: $error');
      messages.add(
        FahChatMessage(
          role: 'system',
          content: appCompactionFailureNotice(error),
        ),
      );
    }
    // Extensions may not call the protected notifyListeners — notify is
    // the class's own one-line wrapper, in scope via the same library.
    notify();
    // GOAL #2394 (D8): any run — success or failure alike — starts the
    // hysteresis window.
    handOverTrigger.recordRun();
    // Success signal for the over-window guard's auto-continuation: the
    // transcript actually shrank (same basis as the gate above).
    final afterTokens = estimateRequestTokens(
      agent.state.messages,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
    );
    return afterTokens < transcriptTokens;
  }

  /// ONE synchronous DETERMINISTIC pass for the loop's over-window guard
  /// (the issue #387 analogue, gh-1077 AC4; gh-209 moved it to the
  /// emergency tier): the guard calls this when a request is about to be
  /// refused as over-window. Returns the relieved transcript to retry
  /// with, or `null` when compaction freed nothing — the loop then
  /// surfaces its verbatim guard error. The guard bounds this to ONE
  /// attempt per response; there is no loop here either.
  Future<List<Message>?> relieveOverWindow(List<Message> overWindow) async {
    if (session == null) return null;
    // gh-2554: the instance this relief writes through — the mirror
    // below must read the SAME instance (the file watcher may swap
    // `session` to a stale-index fresh open mid-relief).
    final reliefSession = session!;
    overWindowReliefCountForTest++;
    final systemPrompt = agent.state.systemPrompt;
    final tools = agent.state.tools;
    final beforeTokens = estimateRequestTokens(
      overWindow,
      systemPrompt: systemPrompt,
      tools: tools,
    );
    AppLog.i('compaction', 'over-window relief start tokens=$beforeTokens');
    // gh-2097: drain the pending persist BEFORE compacting. The
    // structured engine re-anchors the agent state on the session
    // projection at run start, so a transcript with messages still in
    // flight (the crash-safe persister appends unawaited — the just-sent
    // user message rides in memory only) would re-anchor onto a
    // projection that lacks them: the live context silently loses the
    // newest message and the trim valve finds nothing droppable. Same
    // ordering as [_onAgentEnd] and the CLI's over-window funnel
    // (`_persistMessages` before compaction); best effort like every
    // persist pass — a failed flush keeps the pre-gh-2097 behavior.
    try {
      await persist();
    } on Object {
      // The transcript stays in memory; the next trigger retries the
      // missed appends (see persistedCount).
    }
    // gh-209: the relief path runs ONLY the deterministic emergency tier
    // (hide stale tool groups + the local trim valve — seconds, no LM).
    // The quality tier owns the turn boundaries ([maybeAutoCompact]
    // after each run); a slow judge can no longer stall an in-turn
    // overflow.
    final wiring = _compactionWiring;
    if (wiring.conversationWindow > 0) {
      await EmergencyRelief(
        session: reliefSession,
        state: agent.state,
        window: wiring.conversationWindow,
        settings: wiring.settings,
      ).run();
      // GOAL #2394 (gh-2407 review thread 1): the relief re-anchors the
      // transcript — the pre-relief S0 is stale, drop it (the CLI's
      // `_runEmergencyRelief` does the same), or the next post-run soft
      // trigger builds the merged hand-over over the replaced prefix.
      agent.invalidateRequestSnapshot(
        'over-window relief replaced the '
        'projection',
      );
    }
    final after = agent.state.messages.toList();
    final afterTokens = estimateRequestTokens(
      after,
      systemPrompt: systemPrompt,
      tools: tools,
    );
    if (afterTokens >= beforeTokens) {
      AppLog.i('compaction', 'over-window relief no-op');
      return null;
    }
    // The relief replaced `state.messages`; rebuild the chat view from
    // the session records (gh-2554 — same contract as the post-run
    // compaction path above).
    // GOAL #2394 (AC2): S0 described the pre-relief, over-window prefix.
    agent.invalidateRequestSnapshot('over-window relief');
    persistedCount = after.length;
    await rebuildTranscriptFromSession(session: reliefSession);
    notify();
    AppLog.i(
      'compaction',
      'over-window relief done tokens=$afterTokens (was $beforeTokens)',
    );
    return after;
  }

  /// The compaction summarizer slot (gh-1077 fix contract 1): the `smol`
  /// role resolved through the SAME [ModelRolesResolver] semantics the CLI
  /// uses — chain resolution, key rotation, the retry policy, and the
  /// main-model fallback as last resort — over the app's store-backed
  /// roles map ([StoreBackedRolesMap]). When the resolver cannot serve the
  /// store override (a provider kind the roles catalog does not know, e.g.
  /// an on-device engine), the legacy direct-store build applies; `null` =
  /// the main stream summarizes.
  HarnessLlmSlot? _resolveCompactionSmol() {
    final resolver = taskRolesResolver;
    if (resolver != null) {
      try {
        final role = resolver.resolveRole(smolModelRole);
        if (role != null) return role;
      } on Object catch (error) {
        // A configured chain with no usable entry (missing key, unknown
        // provider): never throw out of the compaction path — fall through
        // to the legacy build; a total failure still lands in the notice.
        AppLog.i('compaction', 'smol role unresolved: $error');
      }
    }
    return _legacySmolSlotFromStore();
  }

  /// The pre-gh-1077 smol build: one Model over the store override's
  /// provider kind + endpoint, keyed by the named secret (else the main
  /// connection's key). Kept for provider kinds the roles catalog cannot
  /// resolve (on-device engines).
  HarnessLlmSlot? _legacySmolSlotFromStore() {
    final smolConfig = taskModelsStore?.overrideFor(TaskRole.smol);
    if (smolConfig == null || smolConfig.modelId.isEmpty) return null;
    // gh-2660: a KEYLESS role override guarantees the EMPTY key — it must
    // never inherit the main connection's credential. Keyless and
    // "inherit main" are different states; only an unresolved NAMED secret
    // keeps the main key (legacy interpretation).
    var apiKey = smolConfig.keyless ? '' : activeApiKey;
    final keyName = smolConfig.apiKeyName;
    if (!smolConfig.keyless && keyName != null && keyName.isNotEmpty) {
      final resolved = secretsEnv?.secretsSnapshot()[keyName];
      if (resolved != null && resolved.isNotEmpty) apiKey = resolved;
    }
    final model = Model(
      id: smolConfig.modelId,
      name: smolConfig.modelId,
      api: agent.state.model.api,
      provider: agent.state.model.provider,
      baseUrl: smolConfig.baseUrl,
      contextWindow: agent.state.model.contextWindow,
      maxTokens: agent.state.model.maxTokens,
      input: agent.state.model.input,
    );
    return (
      model: model,
      stream: providerStreamFunction(smolConfig.providerKind, apiKey),
    );
  }
}
