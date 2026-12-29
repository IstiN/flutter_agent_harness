/// Agent commands and host hooks for the background Dart runtime (Phase 3).
///
/// Built on the shared envelopes in `runtime_protocol.dart`: commands are
/// [RuntimeRequest]s named `agent.*` / `runtime.*`, prepared view models
/// travel as [RuntimeEvent]s on [agentViewTopic], and UI-bound or
/// plugin-bound work (approvals, ask, plugin tools, JS extensions, auth
/// token, voice audio / TTS) goes back to the host as [RuntimeHostCall]s.
///
/// Pure Dart: no Flutter imports.
library;

/// Host -> runtime: liveness probe. Result: `{ok: true, protocol: 1}`.
const String runtimePingMethod = 'runtime.ping';

/// Host -> runtime: start a prompt. Params: `{text, sessionId?}`.
const String agentPromptMethod = 'agent.prompt';

/// Host -> runtime: steer the active run. Params: `{text, sessionId?}`.
const String agentSteerMethod = 'agent.steer';

/// Host -> runtime: abort the active run. Params: `{sessionId?}`.
const String agentCancelMethod = 'agent.cancel';

/// Host -> runtime: create and switch to a session. Params: `{sessionId?}`.
const String agentNewSessionMethod = 'agent.newSession';

/// Host -> runtime: switch the visible session. Params: `{sessionId}`.
const String agentSwitchSessionMethod = 'agent.switchSession';

/// Host -> runtime: list in-memory and persisted sessions.
/// Result: `{activeSessionId, sessions: [...]}`.
const String agentListSessionsMethod = 'agent.listSessions';

/// Host -> runtime: delete a session. Params: `{sessionId}`.
const String agentDeleteSessionMethod = 'agent.deleteSession';

/// Host -> runtime: compact a session's context.
/// Params: `{sessionId?, customInstructions?, keepRecentTokens?}`.
const String agentCompactMethod = 'agent.compact';

/// Host -> runtime: list registered tool names in the runtime.
const String agentToolsMethod = 'agent.tools';

/// Host -> runtime: answer an approval.
/// Params: `{id, approved, decision?: 'approveOnce'|'approveAlways'|'deny'}`.
const String agentApproveMethod = 'agent.approve';

/// Host -> runtime: answer an ask prompt.
/// Params: `{id, answer?, answers?, cancelled?}`.
const String agentAskResponseMethod = 'agent.askResponse';

/// Host -> runtime: current prepared view. Result: `{view: {...}}`.
const String agentSnapshotMethod = 'agent.snapshot';

/// Host -> runtime: update the prepared Drive badge.
/// Params: `{state, label, pendingCount}`.
const String agentDriveStatusMethod = 'agent.driveStatus';

/// Host -> runtime: run a shell command in the runtime-owned sandbox.
/// Params: `{command}`. Result: `{exitCode, stdout, stderr}`.
const String agentShellMethod = 'agent.shell';

/// Host -> runtime: lightweight sandbox file operations for the UI file
/// browser when the worker owns the sandbox.
const String agentFsReadMethod = 'agent.fsRead';
const String agentFsWriteMethod = 'agent.fsWrite';
const String agentFsDeleteMethod = 'agent.fsDelete';
const String agentFsListMethod = 'agent.fsList';

/// Runtime -> host event carrying a prepared view snapshot or delta.
/// Data: `{type: 'snapshot', view: {...}}` or an [AgentViewDelta] map.
const String agentViewTopic = 'view.projection';

/// Host call methods on [RuntimeHostService.interaction].
const String hostApprovalMethod = 'approval';
const String hostAskMethod = 'ask';

/// Host call method on [RuntimeHostService.pluginTool].
const String hostPluginToolMethod = 'execute';

/// Host call method on [RuntimeHostService.auth].
const String hostAuthGetTokenMethod = 'getToken';

/// Host call methods for JS extensions and voice, carried on
/// [RuntimeHostService.pluginTool] with a `kind` discriminator so the
/// protocol revision stays compatible with Phase 2 hosts.
const String hostJsExtensionKind = 'jsExtension';
const String hostVoiceKind = 'voice';

/// Voice hook methods (TTS / audio) executed by the host.
const String hostVoiceSpeakMethod = 'speak';
const String hostVoiceStopMethod = 'stop';

/// Host -> runtime: update provider/model/tools/approvalMode for sessions.
/// Params: `{providerKind?, apiKey?, model?: {...}, approvalMode?, systemPrompt?}`.
const String agentConfigureMethod = 'agent.configure';
