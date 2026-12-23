import '../context.dart';
import '../types.dart';
import '../trajectory/trajectory_blobs.dart';
import '../trajectory/trajectory_record.dart';
import 'finalize_gate.dart';
import 'stuck_tool.dart';
import 'foreground_call_budget.dart';
import 'tool_pairing.dart';
import 'agent_loop.dart';

/// Events emitted by the agent loop.
///
/// Ported from pi's `AgentEvent` union as a sealed class hierarchy. A turn is
/// one assistant response plus any tool calls/results it triggers. Partial
/// snapshots follow the partial-first invariant: every [MessageUpdateEvent]
/// carries the live partial [AssistantMessage].
sealed class AgentEvent {
  const AgentEvent();
}

/// The loop started processing a prompt or continuation.
final class AgentStartEvent extends AgentEvent {
  const AgentStartEvent();
}

/// The loop finished. Always the last event; carries every message produced
/// by this run (prompts included for [agentLoop], excluded for
/// [agentLoopContinue]).
final class AgentEndEvent extends AgentEvent {
  const AgentEndEvent(this.messages);

  /// Messages produced by this run, in order.
  final List<Message> messages;
}

/// The agent is fully idle: the run AND every queued follow-up have drained
/// and all awaited listeners for the run's events (including `agent_end`)
/// have settled (pi's `agent_settled`).
///
/// Emitted only by the stateful `Agent` (in agent.dart), after the last
/// [AgentEndEvent] of a run and before [Agent.waitForIdle] resolves — the
/// low-level loop never emits it, so [AgentEventStream] still completes on
/// [AgentEndEvent].
final class AgentSettledEvent extends AgentEvent {
  const AgentSettledEvent();
}

/// A new turn (assistant response + tool calls) started.
final class TurnStartEvent extends AgentEvent {
  const TurnStartEvent();
}

/// A turn finished: the assistant message completed and its tool calls (if
/// any) produced [toolResults].
final class TurnEndEvent extends AgentEvent {
  const TurnEndEvent({required this.message, required this.toolResults});

  /// The completed assistant message of this turn.
  final AssistantMessage message;

  /// Tool results produced this turn, in assistant source order.
  final List<ToolResultMessage> toolResults;
}

/// A message entered the transcript: a prompt, a (partial) assistant
/// message, or a tool result.
final class MessageStartEvent extends AgentEvent {
  const MessageStartEvent(this.message);

  /// The message. For assistant messages this is the first partial snapshot.
  final Message message;
}

/// The streamed assistant message advanced. Only emitted for assistant
/// messages; [message] is the live partial snapshot carried by
/// [assistantMessageEvent].
final class MessageUpdateEvent extends AgentEvent {
  const MessageUpdateEvent({
    required this.message,
    required this.assistantMessageEvent,
  });

  /// The live partial assistant message.
  final AssistantMessage message;

  /// The underlying provider event that produced this update.
  final AssistantMessageEvent assistantMessageEvent;
}

/// A message is complete: the final assistant message, a prompt, or a tool
/// result.
final class MessageEndEvent extends AgentEvent {
  const MessageEndEvent(this.message);

  /// The final message.
  final Message message;
}

/// Execution of a tool call started.
final class ToolExecutionStartEvent extends AgentEvent {
  const ToolExecutionStartEvent({
    required this.toolCallId,
    required this.toolName,
    required this.args,
    required this.timestamp,
  });

  /// The [ToolCall.id] being executed.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The parsed tool call arguments.
  final Map<String, dynamic> args;

  /// Wall-clock time the execution started.
  final DateTime timestamp;
}

/// The outbound request summary captured before a provider call.
///
/// Emitted right before [StreamFunction] runs; [detail] describes the exact
/// payload about to be sent (message count/sizes, tool names). The
/// trajectory builder attaches it to the assistant step the request
/// produces, and hosts persist it (a hidden `model_request_summary`
/// record) so replayed sessions keep the same Request tab data.
final class ModelRequestEvent extends AgentEvent {
  const ModelRequestEvent({
    required this.detail,
    this.promptBlob,
    this.manifestBlob,
    this.rawWireDump,
  });

  /// Cheap summary of the outbound request payload.
  final TrajectoryRequestDetail detail;

  /// The full system prompt sent with this request (issue #385 F1), for
  /// hosts to persist once per content hash. Null when the request had no
  /// system prompt.
  final TrajectoryPromptBlob? promptBlob;

  /// The complete tool manifest (names, descriptions, schemas — F2), for
  /// hosts to persist once per content hash. Null when no tools were sent.
  final TrajectoryToolManifestBlob? manifestBlob;

  /// The RAW serialized outbound request JSON (F5), only when
  /// [AgentLoopConfig.wireDump] is on. Hosts MUST redact (secrets live in
  /// plaintext inside) and cap before persisting.
  final String? rawWireDump;
}

/// The FinalizeGate task ledger parsed from the run's final assistant
/// message (gh-1412). Emitted once per run, right before [AgentEndEvent],
/// when [AgentLoopConfig.finalizeGate] is on and the answer carries a
/// `task-ledger` fenced block. Hosts persist it as a hidden
/// `task_ledger` session record (the TaskLedger — post-mortems see WHAT
/// was self-checked, the bench summary reports near-miss proximity); the
/// trajectory snapshot builder folds persisted records back on replay.
final class TaskLedgerEvent extends AgentEvent {
  const TaskLedgerEvent(this.ledger);

  /// The checklist the run finished with.
  final TaskLedger ledger;
}

/// A tool reported a partial execution result.
final class ToolExecutionUpdateEvent extends AgentEvent {
  const ToolExecutionUpdateEvent({
    required this.toolCallId,
    required this.toolName,
    required this.args,
    required this.partialResult,
  });

  /// The [ToolCall.id] being executed.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The parsed tool call arguments.
  final Map<String, dynamic> args;

  /// The partial result.
  final ToolExecutionResult partialResult;
}

/// Execution of a tool call finished (successfully or with an error result).
final class ToolExecutionEndEvent extends AgentEvent {
  const ToolExecutionEndEvent({
    required this.toolCallId,
    required this.toolName,
    required this.result,
    required this.isError,
  });

  /// The [ToolCall.id] that was executed.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The final result.
  final ToolExecutionResult result;

  /// Whether the result is an error (unknown tool, executor threw, blocked,
  /// aborted, or truncated arguments).
  final bool isError;
}

/// Liveness heartbeat for a long-outstanding tool call (gh-1054).
///
/// Emitted every [StuckToolConfig.heartbeatInterval] once the call has run
/// past [StuckToolConfig.heartbeatStart] — cheap, append-only sideband
/// records that let external watchers (and the owner) distinguish
/// alive-busy from dead. Never provider traffic.
final class ToolCallHeartbeatEvent extends AgentEvent {
  const ToolCallHeartbeatEvent({
    required this.toolCallId,
    required this.toolName,
    required this.args,
    required this.elapsed,
    required this.outputBytes,
    required this.attempt,
    required this.timestamp,
  });

  /// The [ToolCall.id] still executing.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The parsed tool call arguments (the command/args of the call).
  final Map<String, dynamic> args;

  /// How long the call has been running.
  final Duration elapsed;

  /// Captured output so far — the size of the last partial result the tool
  /// reported (0 when the tool reports no progress updates).
  final int outputBytes;

  /// 1-based execution attempt (the stuck-follow-up retry is attempt 2).
  final int attempt;

  /// When the heartbeat fired.
  final DateTime timestamp;
}

/// What the stuck-call follow-up did (or decided) at the threshold.
enum StuckFollowUpAction {
  /// The threshold was hit and the configured follow-up mode is
  /// `advisory` (an explicit `agent.stuckTool.followUp: advisory`
  /// opt-out — gh-1632 removed the implicit interactive default):
  /// nothing was cancelled.
  advisory,

  /// The stuck call was cancelled and is being retried once (marked).
  cancelRetry,

  /// The retry also exceeded the threshold and was converted to a
  /// background job via its soft-yield path; the turn continues with the
  /// job id + log path.
  backgroundConvert,

  /// Recovery failed: the session-visible escalation names the call, its
  /// duration, and the partial output.
  escalate;

  /// The snake_case label used in session records and HEP frames
  /// (`cancel_retry`, `background_convert`).
  String get label => switch (this) {
    advisory => 'advisory',
    cancelRetry => 'cancel_retry',
    backgroundConvert => 'background_convert',
    escalate => 'escalate',
  };
}

/// A stuck-call follow-up transition (gh-1054): the threshold fired and the
/// supervisor acted — advised, cancelled+retried, background-converted, or
/// escalated. Session-visible so a hung call never dies silently.
final class ToolCallStuckEvent extends AgentEvent {
  const ToolCallStuckEvent({
    required this.toolCallId,
    required this.toolName,
    required this.args,
    required this.elapsed,
    required this.action,
    this.detail = '',
    required this.timestamp,
  });

  /// The [ToolCall.id] that was stuck.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The parsed tool call arguments.
  final Map<String, dynamic> args;

  /// How long the call had run when the action fired.
  final Duration elapsed;

  /// The follow-up action taken.
  final StuckFollowUpAction action;

  /// Human-readable detail (the reason, or the partial-output pointer for
  /// an escalation).
  final String detail;

  /// When the action fired.
  final DateTime timestamp;
}

/// Emitted when the outbound request context needed tool-pairing surgery
/// (issue #85): orphaned tool results dropped, missing results synthesized,
/// or duplicate ids renamed. Repairs are never silent — [report] carries
/// the counts and affected ids, and [providerError] is set when the pass
/// ran in response to a provider pairing error (the self-healing retry).
final class ToolPairingRepairEvent extends AgentEvent {
  const ToolPairingRepairEvent({required this.report, this.providerError});

  /// What the repair changed (empty report = detection only).
  final ToolPairingRepairReport report;

  /// Raw provider error that triggered this pass, when it ran on the
  /// retry path; null for the pre-request repair.
  final String? providerError;
}

/// Emitted when the gh-1680 message-cap self-heal ran: the provider refused
/// the request because the message ARRAY exceeded its per-request cap
/// (`array length N exceeds limit M`). The cap was learned per model, the
/// outbound payload was coalesced (outbound-only — the session JSONL is
/// byte-identical), and — when the host configured [MessageCapRelief] — a
/// compaction pass ran before the single retry. Repairs are never silent.
final class MessageCapRepairEvent extends AgentEvent {
  const MessageCapRepairEvent({
    required this.messageCount,
    this.learnedCap,
    this.compacted = false,
    this.providerError,
  });

  /// The message count that rode the refused request — the number the
  /// provider's cap refused.
  final int messageCount;

  /// The cap learned from the refusal text; null when the refusal carried
  /// no parseable limit (cap-unknown, edge E1).
  final int? learnedCap;

  /// Whether a host compaction pass ran over the live transcript before
  /// the retry (the [MessageCapRelief] answered non-null).
  final bool compacted;

  /// The raw provider error that triggered the heal.
  final String? providerError;
}

/// A budget-ladder action (issue #1786): an offer surfaced, a call moved to
/// the background, or a call aborted with partial output — every rung lands
/// here, session-visible, so no escalation is ever silent (AC6).
final class ToolCallBudgetEvent extends AgentEvent {
  const ToolCallBudgetEvent({
    required this.toolCallId,
    required this.toolName,
    required this.args,
    required this.rung,
    required this.action,
    required this.elapsed,
    required this.steeringCount,
    this.detail = '',
    required this.timestamp,
  });

  /// The [ToolCall.id] the ladder acted on.
  final String toolCallId;

  /// The tool's name.
  final String toolName;

  /// The parsed tool call arguments.
  final Map<String, dynamic> args;

  /// Which rung fired (1 = offer/auto, 2 = force, 3 = watchdog).
  final ForegroundBudgetRung rung;

  /// What the supervisor did (or is offering to do).
  final ForegroundBudgetAction action;

  /// How long the call had run when the rung fired.
  final Duration elapsed;

  /// Steering messages queued at fire time (the count the escalation
  /// delivers into the next turn through the existing boundary drain).
  final int steeringCount;

  /// The deterministic announcement line (the REG-1 byte-scan target).
  final String detail;

  /// When the rung fired.
  final DateTime timestamp;
}

/// Emitted when the gh-1934 recovery ladder ran: the request was refused
/// for SIZE and a pass rebuilt the payload through the registry (pass
/// events carry the real dropped/stripped counts the rebuilt request
/// rode), or the ladder exhausted ([failed] — the single actionable
/// exhaustion event, its counts describing the last refused build, after
/// which nothing more could be shed). Repairs are never silent: per-pass
/// counts also ride the host notice seam.
///
/// Mirrors `ImageRecoveryEvent` (the notice-seam type in
/// `image_recovery.dart` — kept loop-layer-free), which is converted
/// into this type at each emission site; keep the five fields in sync.
final class ImagePayloadRecoveryEvent extends AgentEvent {
  const ImagePayloadRecoveryEvent({
    required this.pass,
    required this.dropped,
    required this.stripped,
    this.failed = false,
    this.providerError,
  });

  /// The ladder pass that ran (1 = budget drop, 2 = strip-all).
  final int pass;

  /// Images dropped by the halved adaptive budget.
  final int dropped;

  /// Image blocks stripped to `[image dropped: …]` placeholders.
  final int stripped;

  /// Whether the ladder exhausted (the provider still refuses): fired
  /// once, then the error surfaces as before.
  final bool failed;

  /// The raw provider error behind a [failed] event.
  final String? providerError;
}

/// Emitted right before the [MessageEndEvent] of an assistant attempt the
/// LOOP ITSELF aborted to deliver pending steering (issue #1923): the
/// provider request was unproductive (zero bytes or silent past the
/// steering stall window) and the run is about to resubmit with the
/// steering injected. This is NOT a failure — hosts suppress the
/// aborted-run error for the turn that follows.
final class SteeringInterruptAbortEvent extends AgentEvent {
  const SteeringInterruptAbortEvent();
}
