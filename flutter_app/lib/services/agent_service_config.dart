// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';
import 'context_window_config.dart';
import 'agent_service.dart';

extension AgentServiceAppConfig on AgentService {
  /// The layered redaction pipeline ([attachRedactor]); null when the
  /// yaml section disabled redaction (issue #1078 AC4 tests).
  @visibleForTesting
  RedactionPipeline? get redactionPipelineForTest => redactionPipeline;

  /// The model-roles resolver ([create] wiring); null when neither the
  /// TaskModelsStore nor yaml `roles:` provided anything (AC1 tests).
  @visibleForTesting
  ModelRolesResolver? get taskRolesResolverForTest => taskRolesResolver;

  /// The live agent (AC3 tests): the transcript is where a ttsr
  /// injection lands ([UserMessage] with the rule body).
  @visibleForTesting
  Agent get agentForTest => agent;

  /// Whether redaction is currently active on this service: the live
  /// pipeline's switch, else the yaml intent, else the core default (on).
  /// The settings Redaction section reads this.
  bool get redactionEnabled =>
      redactionPipeline?.config.enabled ?? (yamlRedactConfig?.enabled ?? true);

  /// Attaches the ttsr controller when the yaml section ships rules
  /// (issue #1078 AC3) — the CLI's exact pair ([TtsrManager] over
  /// [TtsrController]) watching this agent's stream. Public: this is the
  /// documented app surface the settings registry's `ttsrRules` appRef
  /// names. Injections persist through the same crash-safe chain the
  /// transcript uses ([AgentServicePersistence]); the closure reads the
  /// LIVE session, so a session switch re-points the sink without a
  /// re-attach.
  void attachAppConfigTtsr(AppFahSections? appConfig) {
    final ttsr = appConfig?.ttsr;
    if (ttsr == null || !ttsr.settings.enabled) return;
    final manager = TtsrManager(settings: ttsr.settings);
    for (final rule in ttsr.rules) {
      manager.addRule(rule);
    }
    for (final warning in manager.warnings) {
      AppLog.i('ttsr', warning);
    }
    if (!manager.hasRules()) return;
    // The controller self-subscribes (it owns its unsubscribe); no other
    // lifecycle is needed — session switches ride the live sink closure.
    TtsrController(
      agent: agent,
      manager: manager,
      sink: TtsrSessionSink(
        session: () => session,
        persistedMessageCount: () => persistedCount,
        persistMessage: (message) async {
          final session = this.session;
          if (session == null) return;
          await session.appendMessage(message);
          persistedCount++;
        },
        persistInjection: (content, ruleNames) async {
          final session = this.session;
          if (session == null) return;
          await session.appendCustomMessageEntry(
            customType: ttsrInjectionCustomType,
            content: content,
            display: false,
            details: {'rules': ruleNames},
          );
          await session.appendCustomEntry(
            customType: ttsrInjectionRecordType,
            data: {'rules': ruleNames},
          );
          persistedCount++;
        },
      ),
      onTriggered: (rules) => AppLog.i(
        'ttsr',
        'rule violation: '
            '${rules.map((rule) => rule.name).join(', ')} — retrying',
      ),
      onWarning: (message) => AppLog.i('ttsr', message),
    );
  }

  /// Live redaction toggle (issue #1078 AC4/E3 — the settings Redaction
  /// section): flips the layered pipeline's config in place, building +
  /// attaching it on demand when redaction was yaml-disabled or never
  /// configured. Pure engine state — the section widget owns its repaint.
  void setRedactionEnabled(bool enabled) {
    final pipeline = redactionPipeline;
    if (pipeline == null) {
      if (!enabled) return;
      // Rebuild from the boot secrets snapshot: the yaml-disabled path
      // early-returned before any pipeline existed, so without this the
      // freshly enabled pipeline would mask nothing until a new
      // request_secret grant lands.
      redactionPipeline = RedactionPipeline(
        registeredSecrets: [
          for (final value in bootSecrets.values)
            if (value.length >= SecretRedactor.minValueLength) value,
        ],
        config: (yamlRedactConfig ?? const RedactionConfig()).copyWith(
          enabled: true,
        ),
      );
      attachRedactionPipeline(agent, redactionPipeline!);
      return;
    }
    pipeline.config = pipeline.config.copyWith(enabled: enabled);
  }
}

extension AgentServiceWindowCapOps on AgentService {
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
}

extension AgentServiceModelWindowOps on AgentService {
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
        layer ?? capabilityOverridesLayer ?? loadAppCapabilityOverrides();
    final model = agent.state.model;
    final pinned = modelCapabilityOverrides
        ?.lookup(provider, modelId)
        ?.contextWindow;
    if (model.provider == provider && model.id == modelId) {
      final base = pinned ?? activeConfigWindow ?? model.contextWindow;
      final window = effectiveContextWindow(base, contextWindowCap);
      if (window != model.contextWindow) {
        agent.state.model = model.copyWith(contextWindow: window);
      }
    }
    notify();
  }
}
