// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Adapter exposing the [AgentService] surface the voice host package calls
/// (including the extension members, which `dynamic` dispatch cannot see).
library;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/agent_service_background_runtime.dart';
import 'package:fa/services/agent_service_subagents.dart'
    show OpenedVoiceChildSession;
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Typed host adapter passed to `package:fa_voice_app` controllers.
final class VoiceHostAdapter {
  /// Wraps [service].
  VoiceHostAdapter(this.service);

  /// The underlying app service.
  final AgentService service;

  Agent get agent => service.agent;
  AgentRuntimeClient? get backgroundAgentRuntime =>
      service.backgroundAgentRuntime;
  Future<String?> runVoiceTurnInBackgroundRuntime(String text) =>
      service.runVoiceTurnInBackgroundRuntime(text);
  ApprovalManager get approval => service.approval;
  SecretRedactor? get redactor => service.redactor;
  RedactionPipeline? get redactionPipeline => service.redactionPipeline;
  SubagentManager? get subagentManager => service.subagentManager;
  TaskModelsStore? get taskModelsStore => service.taskModelsStore;
  ModelRolesResolver? get taskRolesResolver => service.taskRolesResolver;
  String get promptSuffix => service.promptSuffix;
  String? get currentSessionCwd => service.currentSessionCwd;
  ExecutionEnv get env => service.env;
  MediaGateway? get mediaGateway => service.mediaGateway;
  MediaModelsStore? get mediaModelsStore => service.mediaModelsStore;
  String? get sessionId => service.sessionId;
  bool get transcriptionUsesMainConnection =>
      service.transcriptionUsesMainConnection;
  int? get voiceContextWindowCap => service.voiceContextWindowCap;
  Future<bool> Function(ShellJobEntry job)? get shellJobOwnerSettleHandler =>
      service.shellJobOwnerSettleHandler;
  set shellJobOwnerSettleHandler(
    Future<bool> Function(ShellJobEntry job)? value,
  ) => service.shellJobOwnerSettleHandler = value;

  /// Resolves a deferred tool (issue #2416) for the voice child: the tool
  /// mounts live in the main availability gate and is returned so the voice
  /// subagent can register it in ITS own registry too (`aiin_tools` stuck
  /// on "already loaded" without this).
  Future<AgentTool?> resolveDeferredToolForCall(String name) =>
      service.toolsAvailability.resolveDeferredToolForCall(name);

  Future<OpenedVoiceChildSession?> openOrCreateVoiceChildSession({
    required String modelId,
  }) => service.openOrCreateVoiceChildSession(modelId: modelId);

  Future<void> sendAgentMessageToMain({
    required String fromId,
    required String text,
  }) => service.sendAgentMessageToMain(fromId: fromId, text: text);

  Future<AsrTranscriber?> resolveAsrTranscriber() =>
      service.resolveAsrTranscriber();

  /// Forwards the end-of-call history card. `recordVoiceCall` lives on an
  /// extension, so `dynamic` dispatch from `fa_voice_app` cannot see it
  /// unless the adapter exposes it as a real member.
  Future<void> recordVoiceCall({
    required String title,
    required Duration duration,
    required List<VoiceCallTranscriptTurn> transcript,
    String? sessionId,
    String? targetSessionId,
  }) => service.recordVoiceCall(
    title: title,
    duration: duration,
    transcript: transcript,
    sessionId: sessionId,
    targetSessionId: targetSessionId,
  );
}
