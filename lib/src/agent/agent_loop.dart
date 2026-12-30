/// The low-level agent loop: stream the model, execute tool calls, append
/// results, re-invoke the model until stop.
///
/// Ported from pi-mono `packages/agent/src/agent-loop.ts`. Kept close to the
/// original control flow so future pi fixes port trivially. Deliberate
/// divergences from the TypeScript original:
///
/// - `AgentMessage` is our [Message] union directly; pi's custom-message
///   extension point and `convertToLlm` are absent because our messages are
///   already LLM-shaped. [TransformContextHook] (pi's `transformContext`) is
///   the only rewrite applied before each provider call.
/// - Tools are not self-executing here: pi's `AgentTool.execute` is replaced
///   by an injected [ToolExecutor] callback, and the provider adapter is an
///   injected [StreamFunction], so the loop is fully unit-testable without
///   HTTP or a tool registry. Schema validation and argument preparation
///   live in the tool registry's executor adapter; the per-tool
///   `executionMode` override is honored here when a [Context] tool is an
///   [AgentTool].
/// - Hooks (`beforeToolCall`/`afterToolCall`/`transformContext`/
///   `prepareNextTurn`) and steering/follow-up message queues are config
///   fields here, mirroring pi's `AgentLoopConfig`; the stateful `Agent`
///   (same directory) wires its queues and public hooks into them. pi's
///   `shouldStopAfterTurn` is not ported yet. pi's `convertToLlm` is absent:
///   our messages are already LLM-shaped.
/// - `AbortSignal` is [CancelToken]; cancellation is also checked *before*
///   each provider call and a synthetic aborted message is produced if the
///   token is already cancelled, instead of relying solely on the provider
///   returning an aborted error event.
/// - pi has no `maxTurns` in `AgentLoopConfig`; neither do we. Turns end when
///   the model stops calling tools, fails, or is aborted.
/// - pi does not consult `isContextOverflow` in the low-level loop (overflow
///   handling lives in the session/compaction layer); neither do we. The
///   upcoming hooks (`shouldStopAfterTurn`) are the extension point.
library;

import 'dart:async';

import '../cancel_token.dart';
import '../compaction/overhead_calibration.dart';
import '../compaction/record_tag.dart' show TranscriptSeqMap;
import '../compaction/request_snapshot.dart' show RequestSnapshotStore;
import 'image_recovery.dart' show ImagePayloadRecoveryState;
// The supervisor's cancel marker + the soft-yield hand-back marker live in
// the pure-data stuck_tool module (gh-1054 review) so the tool layer can
// recognize a supervisor-driven yield; re-exported for the loop's
// consumers.
export 'stream_cache_routing.dart';
export 'stuck_tool.dart'
    show
        StuckCallFollowUp,
        stuckBackgroundHandbackMarker,
        stuckBackgroundHandbackSentence,
        stuckBackgroundHandbackText;
import '../compaction/working_set_snapshot.dart' show WorkingSetSnapshot;
import '../context.dart';
import '../event_stream.dart';
import '../exceptions.dart';
import '../model.dart';
import '../skills/skills.dart' show Skill;
import '../types.dart';
import 'agent_tool.dart';
import 'empty_completion.dart';
import 'image_registry.dart';
import 'message_cap.dart' show MessageCapPolicy;
import 'misuse_breaker.dart';
import 'loop_guard.dart';
import 'poll_guard.dart';
import 'stuck_tool.dart';
import 'foreground_call_budget.dart';
import 'tool_pairing.dart';
import 'agent_loop_entry.dart';
import 'agent_loop_events.dart';
import 'agent_loop_finalize_gate.dart';
import 'agent_loop_message_cap.dart';
import 'agent_loop_steering_yield.dart';
import 'agent_loop_tool_calls.dart';

export 'agent_loop_empty_completion.dart' show retryEmptyCompletion;
export 'agent_loop_entry.dart'
    show AgentEventStream, agentLoop, agentLoopContinue;
export 'agent_loop_events.dart'
    show
        AgentEvent,
        AgentStartEvent,
        AgentEndEvent,
        AgentSettledEvent,
        TurnStartEvent,
        TurnEndEvent,
        MessageStartEvent,
        MessageUpdateEvent,
        MessageEndEvent,
        ToolExecutionStartEvent,
        ModelRequestEvent,
        TaskLedgerEvent,
        ToolExecutionUpdateEvent,
        ToolExecutionEndEvent,
        ToolCallHeartbeatEvent,
        StuckFollowUpAction,
        ToolCallStuckEvent,
        ToolPairingRepairEvent,
        MessageCapRepairEvent,
        ToolCallBudgetEvent,
        ImagePayloadRecoveryEvent,
        SteeringInterruptAbortEvent;
export 'agent_loop_message_cap.dart'
    show MessageCapRelief, applyMessageCapCoalesce;

typedef ContextAgentLoopConfigPair = (Context, AgentLoopConfig);
typedef ResultsHasMore = ({List<ToolResultMessage> results, bool hasMore});

/// The default stall-window provider: minutes-class patience for
/// embedders that do not derive one from their watchdog.
Duration _defaultSteeringStallWindow() => const Duration(minutes: 5);

/// Marker embedded in the over-window guard's error message (see
/// [streamAssistantResponse]): hosts match it to recognize "the loop
/// refused to send because the outgoing context exceeded the model
/// window" and can then auto-compact + continue the interrupted turn.
const String contextWindowExhaustedMarker = 'Context window exhausted';

/// Whether an assistant [AssistantMessage.errorMessage] was produced by
/// the loop's mid-turn over-window guard (as opposed to a provider
/// error, a tool failure, or an abort).
bool isContextWindowExhaustedError(String? errorMessage) =>
    errorMessage != null && errorMessage.contains(contextWindowExhaustedMarker);

/// Provider adapter contract consumed by the agent loop.
///
/// Matches the shape of the provider adapters (`streamOpenAICompletions`,
/// `streamAnthropic`, `streamGoogle`): a model and a [Context] in, an
/// [AssistantMessageEventStream] out. The adapters' extra positional options
/// are adapted with a thin closure, e.g.
///
/// ```dart
/// (model, context, {cancelToken}) => streamOpenAICompletions(
///   model,
///   context,
///   OpenAICompletionsOptions(cancelToken: cancelToken),
/// )
/// ```
///
/// Contract (identical to the adapters'): never throw; all failures —
/// network, rate limiting, abort — arrive as an [ErrorEvent] on the returned
/// stream with [StopReason.error] or [StopReason.aborted]. The loop is
/// defensive anyway: a throw or a stream that closes without a terminal
/// event is converted into an error [AssistantMessage].
typedef StreamFunction = AssistantMessageEventStream Function(
  Model model,
  Context context, {
  CancelToken? cancelToken,
});

/// How tool calls from a single assistant message are executed.
///
/// Ported from pi's `ToolExecutionMode`.
enum ToolExecutionMode {
  /// Each tool call is executed and finalized before the next one starts.
  sequential,

  /// Tool calls are preflighted sequentially, then executed concurrently.
  /// [ToolExecutionEndEvent]s are emitted in completion order, while
  /// tool-result message events are emitted in assistant source order after
  /// all calls settle.
  parallel,
}

/// Final or partial result produced by a tool execution.
///
/// Ported subset of pi's `AgentToolResult`: [content] is what goes back to
/// the model; `details`/`addedToolNames` arrive with the tool registry.
final class ToolExecutionResult {
  const ToolExecutionResult({required this.content, this.terminate = false});

  /// Convenience constructor for a plain-text result.
  factory ToolExecutionResult.text(String text, {bool terminate = false}) {
    return ToolExecutionResult(
      content: [TextContent(text: text)],
      terminate: terminate,
    );
  }

  /// Text or image content returned to the model.
  final List<ContentBlock> content;

  /// Hint that the agent should stop after the current tool batch.
  /// Early termination only happens when every finalized tool result in the
  /// batch sets this to `true` (pi semantics).
  final bool terminate;
}

/// Callback used by a tool executor to stream partial execution updates.
///
/// Scoped to a single tool call; updates emitted after the executor's future
/// settles are ignored by the loop (pi semantics).
typedef ToolUpdateCallback = void Function(ToolExecutionResult partialResult);

/// Executes a single tool call and returns its result.
///
/// Throw to signal failure — the loop converts the error into an error tool
/// result (pi's "throw on failure instead of encoding errors in `content`").
/// [cancelToken] should abort in-flight work promptly; [onUpdate] streams
/// partial results.
typedef ToolExecutor = Future<ToolExecutionResult> Function(
  ToolCall toolCall,
  CancelToken? cancelToken,
  ToolUpdateCallback? onUpdate,
);

/// Sink receiving every event the loop emits (pi's `AgentEventSink`).
///
/// Awaiting the returned future delays the loop, which is how the stateful
/// `Agent` folds its listeners into the run's settlement.
typedef AgentEventSink = FutureOr<void> Function(AgentEvent event);

/// Context passed to [BeforeToolCallHook].
///
/// Ported from pi's `BeforeToolCallContext` (minus `args`, which arrives with
/// schema validation in the tool registry).
final class BeforeToolCallContext {
  const BeforeToolCallContext({
    required this.assistantMessage,
    required this.toolCall,
    required this.context,
  });

  /// The assistant message that requested the tool call.
  final AssistantMessage assistantMessage;

  /// The raw tool call block from [AssistantMessage.content].
  final ToolCall toolCall;

  /// The loop's context at the time the tool call is prepared.
  final Context context;
}

/// Result returned from [BeforeToolCallHook].
///
/// Returning `block: true` prevents the tool from executing; the loop emits
/// an error tool result with [reason] (or a default message) instead.
/// Ported from pi's `BeforeToolCallResult`.
final class BeforeToolCallResult {
  const BeforeToolCallResult({this.block = false, this.reason});

  /// Whether to block execution of the tool call.
  final bool block;

  /// Text of the error tool result emitted when [block] is true.
  final String? reason;
}

/// Called before a tool is executed (pi's `beforeToolCall`).
///
/// The hook receives the run's [CancelToken] and is responsible for honoring
/// it. A throw is converted into an error tool result (pi semantics).
typedef BeforeToolCallHook = FutureOr<BeforeToolCallResult?> Function(
  BeforeToolCallContext context,
  CancelToken? cancelToken,
);

/// Context passed to [AfterToolCallHook].
///
/// Ported from pi's `AfterToolCallContext` (minus `args`/`details`).
final class AfterToolCallContext {
  const AfterToolCallContext({
    required this.assistantMessage,
    required this.toolCall,
    required this.result,
    required this.isError,
    required this.context,
  });

  /// The assistant message that requested the tool call.
  final AssistantMessage assistantMessage;

  /// The raw tool call block from [AssistantMessage.content].
  final ToolCall toolCall;

  /// The executed tool result before any overrides are applied.
  final ToolExecutionResult result;

  /// Whether the executed result is currently treated as an error.
  final bool isError;

  /// The loop's context at the time the tool call is finalized.
  final Context context;
}

/// Partial override returned from [AfterToolCallHook].
///
/// Merge semantics are field-by-field (pi semantics, no deep merge): each
/// provided field replaces the corresponding value of the executed result;
/// omitted fields keep their original values.
final class AfterToolCallResult {
  const AfterToolCallResult({this.content, this.isError, this.terminate});

  /// Replaces the tool result content in full.
  final List<ContentBlock>? content;

  /// Replaces the error flag.
  final bool? isError;

  /// Replaces the early-termination hint.
  final bool? terminate;
}

/// Called after a tool finishes executing, before `tool_execution_end` and
/// the tool-result message events are emitted (pi's `afterToolCall`).
///
/// A throw turns the result into an error tool result (pi semantics).
typedef AfterToolCallHook = FutureOr<AfterToolCallResult?> Function(
  AfterToolCallContext context,
  CancelToken? cancelToken,
);

/// Context passed to [PrepareNextTurnHook] after a turn fully completes.
///
/// Ported from pi's `PrepareNextTurnContext`.
final class NextTurnContext {
  const NextTurnContext({
    required this.message,
    required this.toolResults,
    required this.context,
    required this.newMessages,
  });

  /// The assistant message that completed the turn.
  final AssistantMessage message;

  /// Tool results produced this turn, in assistant source order.
  final List<ToolResultMessage> toolResults;

  /// The loop's context after the turn's messages have been appended.
  final Context context;

  /// The messages this run will return if it exits now (prompts included for
  /// [agentLoop]/[runAgentLoop], excluded for continuations).
  final List<Message> newMessages;
}

/// Replacement runtime state used by the loop before another provider
/// request. Ported subset of pi's `AgentLoopTurnUpdate` (no `thinkingLevel`:
/// reasoning levels are not ported yet).
final class AgentLoopTurnUpdate {
  const AgentLoopTurnUpdate({this.context, this.model});

  /// Context for the next provider request. `null` keeps the current one.
  final Context? context;

  /// Model for the next provider request. `null` keeps the current one.
  final Model? model;
}

/// Called after `turn_end` and before the loop decides whether another
/// provider request should start (pi's `prepareNextTurn`).
///
/// Return an [AgentLoopTurnUpdate] to replace the context and/or model for
/// the next turn in this run; return `null` to keep the current ones.
typedef PrepareNextTurnHook = FutureOr<AgentLoopTurnUpdate?> Function(
  NextTurnContext context,
);

/// Emergency over-window relief (issue #387): called by the loop's
/// over-window guard when a request is about to be refused (gross mid-turn
/// overflow). The host runs ONE synchronous compaction and returns the
/// relieved transcript to retry with — or `null` when nothing hideable
/// remains (the loop then surfaces the verbatim guard error). The argument
/// is the loop's live transcript; the returned list REPLACES it for the
/// rest of the run.
typedef OverWindowRelief = Future<List<Message>?> Function(
  List<Message> overWindowMessages,
);

/// Rewrites the message list sent to the provider before each call (pi's
/// `transformContext`). The transcript itself is never modified.
///
/// Contract (pi): must not throw; return a safe fallback instead. A throw
/// propagates out of the loop and fails the run.
typedef TransformContextHook = FutureOr<List<Message>> Function(
  List<Message> messages,
  CancelToken? cancelToken,
);

/// Returns queued messages to inject into the conversation.
///
/// Used for steering (polled after each turn, and once before the first) and
/// follow-ups (polled when the run would otherwise stop). Contract (pi):
/// must not throw; return an empty list when nothing is queued.
typedef QueuedMessagesSource = FutureOr<List<Message>> Function();

/// Configuration for one agent loop run.
///
/// Ported subset of pi's `AgentLoopConfig`. `convertToLlm`,
/// `shouldStopAfterTurn`, `getApiKey`, and the provider-option fields are not
/// ported (see the library doc).
final class AgentLoopConfig {
  const AgentLoopConfig({
    required this.model,
    this.toolExecution = ToolExecutionMode.parallel,
    this.beforeToolCall,
    this.afterToolCall,
    this.transformContext,
    this.prepareNextTurn,
    this.overWindowRelief,
    this.overheadCalibration,
    this.windowReserveTokens,
    this.messageCapPolicy,
    this.messageCapRelief,
    this.getSteeringMessages,
    this.getFollowUpMessages,
    this.steeringNotifications,
    this.hasPendingSteering,
    this.getPendingSystemNotices,
    this.hasPendingSystemNotices,
    this.maxEmptyRetries = 1,
    this.emptyHiccupRetries = 3,
    this.emptyHiccupBaseDelay = const Duration(milliseconds: 500),
    this.emptyHiccupMaxBackoff = const Duration(milliseconds: 8000),
    this.maxSteeringTurns = 20,
    this.contextWindowCap,
    this.wireDump = false,
    this.toolMisuseBreaker,
    this.stuckTool,
    this.foregroundCallBudget,
    this.pendingSteeringCount,
    this.foregroundBudgetControls,
    this.finalizeGate = false,
    this.operativeSkills = const [],
    this.workingSetProvider,
    this.toolsProvider,
    this.takePendingNotices,
    this.reportedOrphanKeys,
    this.budgetLineProvider,
    this.imageCapLatches,
    this.imageRecovery,
    this.onTruncatedToolCall,
    this.missingToolResolver,
    this.steeringStallWindow = _defaultSteeringStallWindow,
    this.steeringInterruptNotice,
    this.recordSeqs,
    this.requestSnapshots,
    this.identicalCallNoticeThreshold = defaultIdenticalCallNoticeThreshold,
    this.identicalCallAbortThreshold = defaultIdenticalCallAbortThreshold,
    this.identicalCallExemptTools = const <String>{},
    this.antiPollNoticeThreshold = defaultAntiPollNoticeThreshold,
    this.antiPollAbortThreshold = defaultAntiPollAbortThreshold,
  });

  /// The model to call each turn.
  final Model model;

  /// How tool calls within one assistant message are executed.
  /// Default: [ToolExecutionMode.parallel] (pi default).
  final ToolExecutionMode toolExecution;

  /// Called before each tool execution; can block it.
  final BeforeToolCallHook? beforeToolCall;

  /// GOAL #28 (issue #2416 review round 2): called when a tool call names
  /// a tool MISSING from [Context.tools] — the manifest partition keeps
  /// enabled-but-deferred tools out of the schema, so a direct call to
  /// one must route to the host's DEFERRED-MOUNT path instead of a dead
  /// not-found gate. The resolver mounts the tool live (registry +
  /// `agent.state.tools` + prompt rebuild) and returns it; the call then
  /// proceeds natively — the REAL name rides approval tiers, redaction,
  /// misuse policy and the executor exactly like any mounted call (I2).
  /// Return null (or omit the hook) to keep pi's plain not-found
  /// semantics — disabled and capability-absent tools never resolve.
  final Future<Tool?> Function(String name)? missingToolResolver;

  /// Called after each tool execution; can override the result.
  final AfterToolCallHook? afterToolCall;

  /// Rewrites the message list sent to the provider before each call.
  final TransformContextHook? transformContext;

  /// Adjusts context/model between turns.
  final PrepareNextTurnHook? prepareNextTurn;

  /// Emergency relief for the over-window guard (issue #387). Called at
  /// most once per response before the guard's refusal surfaces; see
  /// [OverWindowRelief]. `null` = the guard keeps today's behavior.
  final OverWindowRelief? overWindowRelief;

  /// gh-2411: the session's overhead calibration, read per request so the
  /// guard prices an unanchored request exactly as the host's ctx meter
  /// does. `null` = the uncalibrated heuristic.
  final OverheadCalibration Function()? overheadCalibration;

  /// gh-2411: the host's compaction reserve for the effective window —
  /// the soft-window regime (fixed overhead + newest user turn ≥
  /// `window - reserve`: no trim can ever land under the TRIGGER) lets a
  /// request through untrimmed while it is still UNDER the window; over
  /// the window the guard keeps its stop (the owner's live test: skipping
  /// there grew the context to 114%). `null`/absent = the window itself
  /// is the line (no reserve).
  final int Function()? windowReserveTokens;

  /// gh-1680: the learned per-model message-cap policy: a classified cap
  /// refusal is learned and the loop retries ONCE (coalesced payload +
  /// [messageCapRelief] compaction). `null` = pre-gh-1680 behavior.
  final MessageCapPolicy? messageCapPolicy;

  /// gh-1680: the host compaction pass for the message-cap self-heal; see
  /// [MessageCapRelief]. Fires only when [messageCapPolicy] classified.
  final MessageCapRelief? messageCapRelief;

  /// Steering messages to inject at the next turn boundary.
  final QueuedMessagesSource? getSteeringMessages;

  /// Follow-up messages to process after the run would otherwise stop.
  final QueuedMessagesSource? getFollowUpMessages;

  /// Fires when a steering message arrives mid-run (the in-process queue).
  /// The tool-call phase turns the first arrival into a soft-yield request
  /// (see [currentYieldToken]): yield-aware long-running tools (bash, task)
  /// finish the tool call early WITHOUT stopping the underlying work, so the
  /// user message is delivered at the next step boundary instead of waiting
  /// for the whole tool call.
  final Stream<void>? steeringNotifications;

  /// Probes for externally pending steering (e.g. the messaging inbox)
  /// WITHOUT draining it — polled on a slow timer during the tool-call
  /// phase as a second yield trigger. Null when the host has no external
  /// steering source.
  final Future<bool> Function()? hasPendingSteering;

  /// gh-2623: drains the host's cap-EXEMPT system notices (local
  /// background shell-job lifecycle records — exited/adopted/liveness) at
  /// every steering poll. Unlike [getSteeringMessages], this lane is
  /// drained BEFORE/outside the [maxSteeringTurns] anti-chatter cap and
  /// NEVER counts toward `steeringExtensions`: a long build/test session
  /// with more background jobs than the cap must still deliver every
  /// completion notice without starving or aborting the run. The returned
  /// batch is injected at the boundary (or via the provider-phase
  /// interrupt) through the same truthful inject path. Null when the host
  /// has no exempt notice lane.
  final QueuedMessagesSource? getPendingSystemNotices;

  /// gh-2623: non-draining probe paired with [getPendingSystemNotices] —
  /// true when an exempt notice is pending. Keeps the provider-phase
  /// steering interrupt and the tool-phase soft-yield armed while the
  /// steering budget itself is exhausted (a pending notice is still
  /// deliverable by an interrupt). Null when the host has no lane.
  final bool Function()? hasPendingSystemNotices;

  /// The mid-stream steering stall window PROVIDER (issue #1923 AC1):
  /// evaluated at every steering signal and stall re-arm — never
  /// snapshotted per run (bot r2, thread `PRRT_kwDOTXdlLc6wfxlV`: the
  /// watchdog re-windows on EVERY arm, so a mid-run failover must be able
  /// to shrink the steering window with it). Returns how long an
  /// in-flight provider stream may stay silent after a steering arrival
  /// before the attempt counts UNPRODUCTIVE and is interrupted (zero-byte
  /// attempts interrupt immediately regardless). `<= 0` disables the
  /// mid-stream interrupt. Hosts derive it BELOW the actually-armed
  /// run-idle watchdog window so the interrupt wins the race against the
  /// whole-run kill (the [Agent] uses `armed window - 30s`, payload
  /// scaling inherited).
  final Duration Function() steeringStallWindow;

  /// Host-visible notices for the provider-phase steering interrupt
  /// (issue #1923 AC4) — the pinned queued/delivered lines. Null keeps
  /// the core silent.
  final void Function(String line)? steeringInterruptNotice;

  /// GOAL #2394: the transcript's tag epoch — every request copy is
  /// stamped `m<seq>` from it before the request transforms (null = no
  /// tags; the transcript itself is never modified).
  final TranscriptSeqMap? recordSeqs;

  /// GOAL #2394: the main-send seam writes the request snapshot (S0)
  /// here on every send; null disables capturing.
  final RequestSnapshotStore? requestSnapshots;

  /// How many times a degenerate EMPTY completion (stopReason `stop`, no
  /// tool calls, no text — some providers answer like this under load) is
  /// retried with the same context before the turn accepts it. Default: 1
  /// (one automatic retry — a blank answer never ends a run on the first
  /// try).
  final int maxEmptyRetries;

  /// gh-1577: how many times an empty completion that follows PARTIAL
  /// content (assistant text, tool activity, or a truncation signal — see
  /// [classifyEmptyCompletion]'s `emptyAfterPartial` verdict) is retried
  /// with exponential backoff before the run ends with an explicit
  /// empty-exhaustion error instead of settling a silent success. Default:
  /// 3. `0` still converts an empty-after-partial into the exhaustion error
  /// after the [maxEmptyRetries] budget — the never-settle-empty contract
  /// is not switchable off.
  final int emptyHiccupRetries;

  /// gh-1577: first backoff sleep between empty-hiccup retries (the
  /// model-roles `retry.baseDelayMs` shape).
  final Duration emptyHiccupBaseDelay;

  /// gh-1577: cap on the exponential empty-hiccup backoff (the model-roles
  /// `retry.maxBackoffMs` shape).
  final Duration emptyHiccupMaxBackoff;

  /// How many steering batches may extend ONE run (mid-run user input or
  /// external mail). Without a cap, a self-sustaining agent chatter loop
  /// (every inbound message steers a reply that triggers the next
  /// inbound) extends the run forever — the spinner never stops and
  /// typed input queues behind an endless turn. Once the cap is reached
  /// the run settles; undelivered steering stays queued and is picked up
  /// by the next run (whose own wake caps apply). Default: 20.
  ///
  /// gh-2623: the cap is an anti-chatter budget for USER/agent steering
  /// only. Local machine-generated system notices ([getPendingSystemNotices]
  /// — shell-job lifecycle records) drain at every poll EXEMPT from the
  /// cap and never consume a slot; and once the cap is exhausted the
  /// provider-phase steering interrupt stays inert (the in-flight request
  /// finishes; the run settles at the boundary) — at-cap steering never
  /// aborts an active provider call.
  final int maxSteeringTurns;

  /// Owner-side effective context override (`agent.contextWindowCap`,
  /// issues #273/#729). The over-window guard measures the outgoing
  /// request against [effectiveContextWindow] — a 1M-window model run
  /// under a 256k owner cap trips the guard at 256k, not 1M, and a
  /// 200k-catalog model whose endpoint serves ~1M runs at the raised cap
  /// instead of falsely overflowing at the catalog value. `null` =
  /// uncapped: the raw model window, byte-identical to the pre-cap loop.
  final int? contextWindowCap;

  /// Opt-in raw wire-dump capture (issue #385 F5). When true, every
  /// [ModelRequestEvent] carries `rawWireDump` — the serialized outbound
  /// request JSON BEFORE provider shaping; hosts redact through their
  /// active pipeline and cap before persisting. Default: false.
  final bool wireDump;

  /// Observer for every tool call failed by output truncation (issue
  /// #1829, Core flow B): fired with the salvage-parsed call so a
  /// harness-owned capture can persist deliverable TEXT (reply /
  /// agent_message bodies) as a partial artifact. Capture-only — the
  /// call is still failed unexecuted, never executed; awaited before
  /// the failure result (gh-1956): persist re-seeds durable ids first.
  final Future<void> Function(ToolCall call)? onTruncatedToolCall;

  /// The tool-misuse circuit breaker (issue #862): N consecutive identical
  /// rejections of the same tool arm a corrective note for the next request
  /// payload; M stop executing that identical call for the rest of the run.
  /// `null` disables the breaker entirely — behavior is byte-identical to
  /// the pre-breaker loop (E5).
  final ToolMisuseBreaker? toolMisuseBreaker;

  /// The identical-call loop guard (gh-2461): after
  /// [identicalCallNoticeThreshold] consecutive assistant turns issuing the
  /// byte-identical tool call (same name + recursively normalized
  /// arguments), ONE enveloped `<system-notice>` ("stop and re-plan")
  /// rides the next request as a synthetic user message; at
  /// [identicalCallAbortThreshold] (0 disables) the run ends with an
  /// honest `StopReason.error` BEFORE the duplicated tool batch executes —
  /// a model degeneration must never burn unbounded provider calls
  /// unattended. Tools named in [identicalCallExemptTools] are opted out
  /// per call site (watch/polling commands whose contract is repetition);
  /// exempt turns neither advance nor reset the streak. A user/steering
  /// message between turns resets the streak. [identicalCallNoticeThreshold]
  /// ≤ 0 disables the guard entirely — behavior byte-identical to the
  /// pre-gh-2461 loop.
  final int identicalCallNoticeThreshold;

  /// See [identicalCallNoticeThreshold]. Defaults to 8 (three more
  /// identical calls after the notice were ignored); 0 or negative
  /// disables the abort (the notice still fires).
  final int identicalCallAbortThreshold;

  /// See [identicalCallNoticeThreshold]: tool names whose repetition is
  /// the tool's contract (watch commands, polling probes).
  final Set<String> identicalCallExemptTools;

  /// The anti-poll guard (gh-2495): the sibling of the identical-call
  /// guard for the poll loop whose calls are all DISTINCT — a `bash`
  /// sleep/echo no-op tick plus `bash_job` status/output reads whose job
  /// ids VARY every cycle (factory run 46186528757: 201 ticks, 214 job
  /// reads, ids sh-1…sh-213 — byte-identical streak detection never
  /// fires). After [antiPollNoticeThreshold] (default 3) consecutive
  /// unchanged poll cycles — same poll shape, no new substantive output
  /// between cycles — ONE enveloped `<system-notice>` rides the next
  /// request ("end your turn — the headless drain will wake you"); at
  /// [antiPollAbortThreshold] (default 6, 0 disables) the run ends with
  /// an honest `StopReason.error`. A cycle with new output, a turn with
  /// any substantive call, a text answer, and a user/steering message
  /// all reset the streak. [antiPollNoticeThreshold] ≤ 0 disables the
  /// guard entirely — behavior byte-identical to the pre-gh-2495 loop.
  final int antiPollNoticeThreshold;

  /// See [antiPollNoticeThreshold]. Defaults to 6 (three more unchanged
  /// poll cycles after the notice were ignored); 0 or negative disables
  /// the abort (the notice still fires).
  final int antiPollAbortThreshold;

  /// Stuck-call supervision (gh-1054): liveness heartbeats for long-running
  /// tool calls plus the autonomous cancel/retry/convert follow-up.
  /// `null` = unsupervised (byte-identical legacy behavior).
  final StuckToolConfig? stuckTool;

  /// Foreground tool-call budget (issue #1786): bounds how long a running
  /// foreground tool call can keep the agent unreachable by steering.
  /// `null` = the default budget applies (10 minutes, offer at B/2) — the
  /// bounded-unreachability invariant is on by default.
  final ForegroundCallBudgetConfig? foregroundCallBudget;

  /// Peeks how many steering messages are queued WITHOUT draining them
  /// (issue #1786): gates the rung-1 offer ("steering FIFO non-empty") and
  /// supplies the steering count for the escalation announcements. Null
  /// when the host has no in-process steering queue (rung 1 never fires on
  /// the steering condition; rung 2 still bounds the window).
  final int Function()? pendingSteeringCount;

  /// Host-created CLI→loop controls for the budget ladder (the one-key
  /// "background & deliver steering" accept and the watchdog's escalate
  /// invocation). `null` = headless/unattended: rung 1 waits for rung 2
  /// (or auto-converts when configured); the watchdog keeps its nudge.
  final ForegroundCallBudgetControls? foregroundBudgetControls;

  /// The FinalizeGate (gh-1412): when true (unattended/bench runs), the
  /// loop parses the `task-ledger` fenced block out of the run's final
  /// assistant message and emits [TaskLedgerEvent] so hosts persist the
  /// hidden `task_ledger` session record. Default: false (interactive
  /// runs are byte-identical — the contract is unattended-only).
  final bool finalizeGate;

  /// gh-1409: the skills known to the session. Their `operative:` lines
  /// ride every post-compaction request as the verbatim pinned carrier
  /// (payload-only — the transcript is never touched). Empty (default) →
  /// requests are byte-identical to the pre-pin loop (F4 compat guard).
  final List<Skill> operativeSkills;

  /// gh-1556: the session deadline's per-turn budget line for the LLM
  /// request context (e.g. `time-left: 5min`). Consulted LIVE before
  /// every provider call, so the line refreshes per turn; returning null
  /// (deadline unarmed/cleared) leaves the payload byte-for-byte
  /// untouched. Payload-only — the transcript is never modified.
  final String? Function()? budgetLineProvider;

  /// gh-2423 (C1): resolves the agent's newest working-set snapshot before
  /// a provider call; non-null result ⇒ the `<working-set>` block rides
  /// the SYSTEM channel of that request (a suffix on the system prompt —
  /// payload-only, the transcript and the static prompt are untouched);
  /// null (no store / no snapshot / cleared) ⇒ the request is
  /// byte-identical to before. Read per request, so a `working_set` write
  /// lands on the very next call.
  final Future<WorkingSetSnapshot?> Function()? workingSetProvider;

  /// gh-2458: the loop's LIVE tool list — resolved before EVERY provider
  /// call, like [overheadCalibration] ("read per request"). A mid-run
  /// tool-surface change (`others` → `ToolAvailabilityGate.apply` →
  /// `agent.state.tools`, GOAL #28) lands here without a new run: the
  /// next request in the SAME run advertises the mounted tool instead of
  /// the run-start snapshot the model can never call. When installed, a
  /// non-null result REPLACES `Context.tools` for the outbound request
  /// only (the transcript is never touched); hosts that build configs
  /// directly (null provider) keep the run-start snapshot unchanged.
  final List<Tool>? Function()? toolsProvider;

  /// gh-2423 (C3): drains the host's pending context notices (the
  /// post-hide / near-limit `<system-notice>` records). Called right
  /// before the queued steering is injected — a notice rides the NEXT
  /// request the run makes anyway (user prompt, tool continuation,
  /// over-window continuation), through the same inject/persist path as
  /// steering, but it is NOT steering: it never opens a turn of its own
  /// (the steering queue's stop-check drain would turn every notice into
  /// an extra model turn — and, under a low trigger, into a
  /// notice → answer → hide → notice loop). An empty result ⇒ the loop
  /// is byte-identical to before.
  final List<Message> Function()? takePendingNotices;

  /// gh-1449: the session's one-shot latch of already-reported orphan
  /// results ([orphanReportKey]s). The loop adds every key it reports in
  /// [ToolPairingRepairReport.notedOrphanKeys] back into the set once the
  /// request carrying its note actually STREAMED (first stream event;
  /// gh-2270 — a terminal-refused or never-streamed build does not consume
  /// the one-shot), so the SAME orphan never re-emits its note on a later
  /// request. Hosts seed the set from the persisted `orphan_report` records
  /// at resume (IT-RESUME); `null` (a loop built without an owner set)
  /// keeps the legacy always-note behavior.
  final Set<String>? reportedOrphanKeys;

  /// Issue #1750: the run-lifetime latch of learned per-model image caps,
  /// keyed by [imageCapLatchKey] (`provider|modelId`). A classified
  /// image-count refusal writes the learned cap here (runtime-only,
  /// never persisted) and every later request build for the same pair
  /// rides it. Hosts own the map (same pattern as [reportedOrphanKeys]);
  /// `null` keeps the re-send working within one response but the cap is
  /// not remembered across turns.
  final Map<String, int>? imageCapLatches;

  /// gh-1934: session-scoped 413 recovery state; latches are keyed per
  /// (provider, model) (#2269). Hosts own it (as [imageCapLatches]).
  final ImagePayloadRecoveryState? imageRecovery;

  /// Returns a copy with [model] replaced (used by [prepareNextTurn]).
  AgentLoopConfig copyWith({Model? model}) {
    return AgentLoopConfig(
      model: model ?? this.model,
      toolExecution: toolExecution,
      beforeToolCall: beforeToolCall,
      afterToolCall: afterToolCall,
      transformContext: transformContext,
      prepareNextTurn: prepareNextTurn,
      overWindowRelief: overWindowRelief,
      overheadCalibration: overheadCalibration,
      windowReserveTokens: windowReserveTokens,
      getSteeringMessages: getSteeringMessages,
      getFollowUpMessages: getFollowUpMessages,
      steeringNotifications: steeringNotifications,
      hasPendingSteering: hasPendingSteering,
      getPendingSystemNotices: getPendingSystemNotices,
      hasPendingSystemNotices: hasPendingSystemNotices,
      maxEmptyRetries: maxEmptyRetries,
      emptyHiccupRetries: emptyHiccupRetries,
      emptyHiccupBaseDelay: emptyHiccupBaseDelay,
      emptyHiccupMaxBackoff: emptyHiccupMaxBackoff,
      maxSteeringTurns: maxSteeringTurns,
      contextWindowCap: contextWindowCap,
      wireDump: wireDump,
      toolMisuseBreaker: toolMisuseBreaker,
      stuckTool: stuckTool,
      foregroundCallBudget: foregroundCallBudget,
      pendingSteeringCount: pendingSteeringCount,
      foregroundBudgetControls: foregroundBudgetControls,
      finalizeGate: finalizeGate,
      operativeSkills: operativeSkills,
      workingSetProvider: workingSetProvider,
      toolsProvider: toolsProvider,
      takePendingNotices: takePendingNotices,
      reportedOrphanKeys: reportedOrphanKeys,
      budgetLineProvider: budgetLineProvider,
      imageCapLatches: imageCapLatches,
      imageRecovery: imageRecovery,
      onTruncatedToolCall: onTruncatedToolCall,
      steeringStallWindow: steeringStallWindow,
      steeringInterruptNotice: steeringInterruptNotice,
      recordSeqs: recordSeqs,
      requestSnapshots: requestSnapshots,
      identicalCallNoticeThreshold: identicalCallNoticeThreshold,
      identicalCallAbortThreshold: identicalCallAbortThreshold,
      identicalCallExemptTools: identicalCallExemptTools,
      antiPollNoticeThreshold: antiPollNoticeThreshold,
      antiPollAbortThreshold: antiPollAbortThreshold,
    );
  }
}

/// Starts an agent loop with new prompt messages, delivering events to
/// [emit] and resolving with the messages produced by the run.
///
/// This is the emit-based core beneath [agentLoop] (pi's `runAgentLoop`);
/// use it when events must be awaited as part of the run (the stateful
/// `Agent` does this for its listeners). Unlike [agentLoop], exceptions
/// from [emit] or a [TransformContextHook] propagate to the caller instead
/// of being swallowed into a closed stream.
Future<List<Message>> runAgentLoop({
  required List<Message> prompts,
  required Context context,
  required AgentLoopConfig config,
  required StreamFunction streamFunction,
  required ToolExecutor toolExecutor,
  required AgentEventSink emit,
  CancelToken? cancelToken,

  /// The writable side of [cancelToken] (issue #1923 AC1): the provider-
  /// phase steering interrupt cancels the run through it and re-arms the
  /// latch before the resubmit. Null keeps the interrupt inert (the
  /// pre-#1923 boundary-only steering semantics).
  CancelTokenSource? cancelTokenSource,
}) {
  return _runAgentLoop(
    prompts: prompts,
    context: context,
    config: config,
    emit: emit,
    streamFunction: streamFunction,
    toolExecutor: toolExecutor,
    cancelToken: cancelToken,
    cancelTokenSource: cancelTokenSource,
  );
}

/// Continues an agent loop from [context], delivering events to [emit].
///
/// Emit-based core beneath [agentLoopContinue] (pi's `runAgentLoopContinue`).
/// Throws [ConfigException] synchronously if [context] has no messages or
/// ends with an assistant message (pi validation).
Future<List<Message>> runAgentLoopContinue({
  required Context context,
  required AgentLoopConfig config,
  required StreamFunction streamFunction,
  required ToolExecutor toolExecutor,
  required AgentEventSink emit,
  CancelToken? cancelToken,
  CancelTokenSource? cancelTokenSource,
}) {
  if (context.messages.isEmpty) {
    throw const ConfigException('Cannot continue: no messages in context');
  }
  if (context.messages.last.role == 'assistant') {
    throw const ConfigException('Cannot continue from message role: assistant');
  }

  return _runAgentLoop(
    prompts: const [],
    context: context,
    config: config,
    emit: emit,
    streamFunction: streamFunction,
    toolExecutor: toolExecutor,
    cancelToken: cancelToken,
    cancelTokenSource: cancelTokenSource,
  );
}

/// gh-2623 review: the steering-poll result with its two lanes kept
/// DISTINCT — [steering] is real user/agent steering (budgeted by
/// `maxSteeringTurns`; resets the gh-2461 identical-call streak and
/// reopens a settling run); [notices] is the cap-exempt machine-notice
/// lane ([AgentLoopConfig.getPendingSystemNotices], delivery-only).
/// Consumers that DELIVER merge the lanes (the mid-stream interrupt
/// drain and the start / end-of-turn boundary polls); consumers that
/// make LOOP DECISIONS (streak resets, stop-check reopens) key on
/// [steering] alone.
typedef _SteeringPoll = ({List<Message> steering, List<Message> notices});

/// Port of pi's `runAgentLoop` + `runLoop`.
Future<List<Message>> _runAgentLoop({
  required List<Message> prompts,
  required Context context,
  required AgentLoopConfig config,
  required AgentEventSink emit,
  required StreamFunction streamFunction,
  required ToolExecutor toolExecutor,
  CancelToken? cancelToken,
  CancelTokenSource? cancelTokenSource,
}) async {
  final newMessages = <Message>[...prompts];
  var currentContext = Context(
    systemPrompt: context.systemPrompt,
    messages: [...context.messages, ...prompts],
    tools: context.tools,
  );
  var currentConfig = config;
  // The FinalizeGate (gh-1516 review): hosts persist
  // (`_persistIncremental`) and render (`_onAssistantMessageEnd`) the
  // message a MessageEndEvent carries — both happen DURING the run, long
  // before any end-of-run rewrite could reach them. The strip therefore
  // happens at this choke point: the interceptor rewrites every
  // gate-mode assistant MessageEndEvent to the ledger-free message and
  // stashes what it stripped; [emitFinalizeGateFold] consumes the stash
  // when the run ends (including the error/aborted early return —
  // [_terminalRunMessages]). The gate key is read per event from the
  // loop's live config so the interceptor and the fold always agree on
  // the same value; within a run it is constant — nothing in the loop
  // mutates `finalizeGate` mid-run.
  final strippedLedgers = <StrippedLedger>[];
  if (config.finalizeGate) {
    emit = finalizeGateStrippingSink(
      emit,
      strippedLedgers,
      () => currentConfig.finalizeGate,
    );
  }
  // Issue #862: breaker counters are per run (per user turn) — a fresh
  // prompt starts from zero consecutive failures.
  config.toolMisuseBreaker?.beginRun();

  // gh-2461 + gh-2495: the loop guards — one streak state per run each.
  // `*NoticeThreshold <= 0` keeps a null guard: the loop body then runs
  // byte-identical to the pre-guard shape (construction details live in
  // [_identicalCallGuardOf] / [_antiPollGuardOf] — the CRAP ratchet
  // owns the loop body's decision budget).
  final loopGuard = _identicalCallGuardOf(config);
  final pollGuard = _antiPollGuardOf(config);

  await _emitRunStart(prompts, emit);

  var firstTurn = true;
  // Steering-extension cap: a self-sustaining chatter loop (every inbound
  // message steers a reply that triggers the next inbound) must not keep
  // the run alive forever. Undelivered steering stays queued; the next
  // run picks it up under its own wake caps.
  var steeringExtensions = 0;
  // gh-2623 Gate 1: whether steering can still be DRAINED in this run —
  // the provider-phase interrupt and the tool-phase soft-yield stay armed
  // only while this holds. A cap-exempt system notice keeps them armed:
  // notices deliver at unproductive-stream interrupts and boundaries
  // without burning the budget.
  bool canInterruptForSteering(AgentLoopConfig config) =>
      steeringExtensions < config.maxSteeringTurns ||
      (config.hasPendingSystemNotices?.call() ?? false);
  // gh-2623 review: the two poll lanes stay DISTINCT in the result —
  // the steering lane is real user/agent input (budgeted by
  // `maxSteeringTurns`, resets the gh-2461 identical-call streak,
  // reopens a settling run); the exempt notice lane is DELIVERY-only
  // (it never resets the streak and never holds a settling run open —
  // see the stop-check drain below). The lanes merge only where they
  // are consumed FOR DELIVERY: the mid-stream interrupt drain
  // ([drainSteeringMessages]) and the start / end-of-turn boundary
  // polls.
  Future<_SteeringPoll> pollSteering(
    AgentLoopConfig config, {
    bool includeNotices = true,
  }) async {
    // gh-2623: cap-exempt system notices (shell-job lifecycle records)
    // drain at EVERY poll regardless of the cap and never count toward
    // `steeringExtensions` — 20+ background bash jobs in one dev leg must
    // never starve or abort the run. `includeNotices: false` marks a poll
    // that may DECIDE TO SETTLE: it must not consume records it will not
    // deliver, so the lane stays untouched for the next run's start poll.
    final notices = includeNotices
        ? await config.getPendingSystemNotices?.call() ?? const <Message>[]
        : const <Message>[];
    var messages = const <Message>[];
    if (steeringExtensions < config.maxSteeringTurns) {
      messages = await _steeringMessages(config);
      if (messages.isNotEmpty) steeringExtensions++;
    }
    return (steering: messages, notices: notices);
  }

  /// gh-2623 review: merged-lane drain for the mid-stream steering
  /// interrupt — an exempt notice that fired the watch must ride the
  /// same resubmit payload, so both lanes deliver merged here.
  Future<List<Message>> drainSteeringMessages(AgentLoopConfig config) async {
    final poll = await pollSteering(config);
    return [...poll.steering, ...poll.notices];
  }

  // Check for steering messages at start (user may have typed while
  // waiting). Both lanes deliver at this run's first boundary: queued
  // notices from a previous run ride the start poll (the stop-check
  // never consumes them).
  var pendingPoll = await pollSteering(currentConfig);
  var pendingMessages = [...pendingPoll.steering, ...pendingPoll.notices];

  // Outer loop: continues when queued follow-up messages arrive after the
  // agent would stop. Inner loop: tool calls and steering messages.
  while (true) {
    var hasMoreToolCalls = true;
    while (hasMoreToolCalls || pendingMessages.isNotEmpty) {
      await _emitTurnStart(firstTurn, emit);
      firstTurn = false;

      // Inject queued messages before the next assistant response
      // (gh-2423 C3 boundary drain + the gh-2461 steering-only streak
      // reset — see [_injectTurnBoundaryMessages]). gh-2623 review: the
      // streak resets on the STEERING lane only — a cap-exempt notice
      // batch is machine content, not user evidence (the doctrine
      // [_injectTurnBoundaryMessages] already applies to gh-2423
      // context notices).
      pendingMessages = await _injectTurnBoundaryMessages(
        pendingMessages,
        currentConfig,
        loopGuard,
        pollGuard,
        emit,
        currentContext,
        newMessages,
        steeringArrived: pendingPoll.steering.isNotEmpty,
      );
      AssistantMessage message;
      (message, currentContext) = await streamAssistantResponse(
        currentContext,
        currentConfig,
        emit,
        streamFunction,
        cancelToken,
        newMessages: newMessages,
        drainSteering: () => drainSteeringMessages(currentConfig),
        cancelTokenSource: cancelTokenSource,
        canInterruptForSteering: () => canInterruptForSteering(currentConfig),
      );
      (message, currentContext) = await retryDegenerateEmpty(
        message,
        currentContext,
        currentConfig,
        emit,
        streamFunction,
        cancelToken,
        newMessages: newMessages,
        drainSteering: () => drainSteeringMessages(currentConfig),
        cancelTokenSource: cancelTokenSource,
        canInterruptForSteering: () => canInterruptForSteering(currentConfig),
      );
      newMessages.add(message);

      final terminal = await _terminalRunMessages(
        message,
        newMessages,
        currentContext.messages,
        strippedLedgers,
        currentConfig.finalizeGate,
        emit,
      );
      if (terminal != null) return terminal;

      final toolPhase = await _runToolCallPhase(
        currentContext,
        message,
        currentConfig,
        toolExecutor,
        cancelToken,
        emit,
        newMessages,
        canInterruptForSteering: () => canInterruptForSteering(currentConfig),
      );
      final toolResults = toolPhase.results;
      hasMoreToolCalls = toolPhase.hasMore;

      // gh-2461 + gh-2495: the loop-guard verdicts — after the tool
      // phase so the verdicts are OUTCOME-aware (turns whose every call
      // failed are the tool-misuse breaker's domain, issue #862, and
      // never advance either streak). The guards are DISTINCT rule sets
      // with DISTINCT streaks, and the anti-poll guard is the
      // COMPLEMENT of the identical-call guard: it folds only the turns
      // the identical verdict leaves undelivered, so a single call can
      // never earn two notices (gh-2495, no double-fire by
      // construction). An abort ends the run BEFORE TurnEnd and before
      // the next provider call — the 6th unchanged poll cycle executed
      // once, the 7th provider call never happens; an armed notice rides
      // after this turn's tool results (see [_applyLoopGuardVerdict]).
      final identicalVerdict = loopGuard?.acceptTurn(
        message,
        turnSucceeded: toolResults.any((result) => !result.isError),
      );
      final pollVerdict = _foldAntiPollVerdict(
        pollGuard,
        identicalVerdict,
        message,
        toolResults,
      );
      final guardStop = await _applyLoopGuardVerdict(
        identicalVerdict: identicalVerdict,
        pollVerdict: pollVerdict,
        currentContext: currentContext,
        config: currentConfig,
        strippedLedgers: strippedLedgers,
        newMessages: newMessages,
        emit: emit,
      );
      if (guardStop != null) return guardStop;

      final turnResults = List<ToolResultMessage>.unmodifiable(toolResults);
      await emit(TurnEndEvent(message: message, toolResults: turnResults));
      final turnUpdate = await currentConfig.prepareNextTurn?.call(
        NextTurnContext(
          message: message,
          toolResults: turnResults,
          context: currentContext,
          newMessages: List.unmodifiable(newMessages),
        ),
      );
      (currentContext, currentConfig) = _applyTurnUpdate(
        currentContext,
        currentConfig,
        turnUpdate,
      );

      pendingPoll = await pollSteering(currentConfig);
      pendingMessages = [...pendingPoll.steering, ...pendingPoll.notices];
    }

    // Agent would stop here. Check for follow-up messages.
    final followUpMessages =
        await currentConfig.getFollowUpMessages?.call() ?? const <Message>[];
    if (followUpMessages.isNotEmpty) {
      // Set as pending so the inner loop processes them.
      pendingMessages = followUpMessages;
      // gh-2623 review bookkeeping: follow-ups are queued USER prompts —
      // they arrived as non-empty pending at this boundary pre-gh-2623
      // and so reset the guard streak; they count as steering evidence.
      pendingPoll = (steering: followUpMessages, notices: const <Message>[]);
      continue;
    }
    // Final steering drain (issue #314): a steer landing between the last
    // boundary poll and this stop-check would otherwise sit queued with no
    // run left to deliver it - the loop is still alive here, so open the
    // turn now. Cap-exhausted steering stays queued for the next run.
    //
    // gh-2623 review: this reopen keys on the STEERING lane only — the
    // exempt notice lane never holds a settling run open (a machine
    // notice pending at every poll would otherwise never let the run
    // settle; pre-gh-2623 this loop was bounded by `maxSteeringTurns`).
    // The notice lane is deliberately NOT drained here (`includeNotices:
    // false`): a poll that decides to settle must not consume records it
    // will not deliver — anything landing in this window waits in the
    // lane and rides the next run's start poll (or a mid-run boundary
    // poll when steering keeps the loop alive).
    pendingPoll = await pollSteering(currentConfig, includeNotices: false);
    pendingMessages = pendingPoll.steering;
    if (pendingMessages.isNotEmpty) continue;

    break;
  }

  // The FinalizeGate (gh-1412, gh-1516): unattended runs fold the task
  // ledger out of the FINAL assistant message — see [emitFinalizeGateFold].
  if (currentConfig.finalizeGate) {
    await emitFinalizeGateFold(
      newMessages,
      currentContext.messages,
      strippedLedgers,
      emit,
    );
  }

  await emit(AgentEndEvent(List.unmodifiable(newMessages)));
  return newMessages;
}

/// Emits the run-start sequence: `agent_start`, the first `turn_start`, and
/// the lifecycle events of every prompt message.
Future<void> _emitRunStart(List<Message> prompts, AgentEventSink emit) async {
  await emit(const AgentStartEvent());
  await emit(const TurnStartEvent());
  for (final prompt in prompts) {
    await emit(MessageStartEvent(prompt));
    await emit(MessageEndEvent(prompt));
  }
}

/// Emits `turn_start` for every turn after the first (the first turn's start
/// was already emitted by [_emitRunStart]).
Future<void> _emitTurnStart(bool firstTurn, AgentEventSink emit) async {
  if (!firstTurn) await emit(const TurnStartEvent());
}

/// Ends the run when the assistant [message] failed or was aborted, emitting
/// the closing `turn_end`/`agent_end` and returning the run's messages.
/// Returns `null` for a healthy message so the turn continues.
///
/// The FinalizeGate fold runs on this path too (gh-1516 review): the
/// `MessageEndEvent` interceptor already stripped the ledger out of the
/// PERSISTED answer during the run, so without the fold an error/aborted
/// run would discard the hidden `task_ledger` record — the self-check of
/// precisely the near-miss case the gate exists to capture — and ship the
/// unstripped original in `AgentEndEvent`, disagreeing with the session
/// JSONL. An aborted run still ends on an assistant answer, so gh-1412's
/// "run must end on the answer" rule is satisfied.
Future<List<Message>?> _terminalRunMessages(
  AssistantMessage message,
  List<Message> newMessages,
  List<Message> contextMessages,
  List<StrippedLedger> stash,
  bool finalizeGate,
  AgentEventSink emit,
) async {
  if (message.stopReason != StopReason.error &&
      message.stopReason != StopReason.aborted) {
    return null;
  }
  if (finalizeGate) {
    await emitFinalizeGateFold(newMessages, contextMessages, stash, emit);
  }
  await emit(TurnEndEvent(message: message, toolResults: const []));
  await emit(AgentEndEvent(List.unmodifiable(newMessages)));
  return newMessages;
}

/// Applies a [PrepareNextTurnHook]'s [turnUpdate]: replaces the context
/// and/or model for the next turn; `null` keeps the current ones.
ContextAgentLoopConfigPair _applyTurnUpdate(
  Context currentContext,
  AgentLoopConfig currentConfig,
  AgentLoopTurnUpdate? turnUpdate,
) {
  if (turnUpdate == null) return (currentContext, currentConfig);
  if (turnUpdate.context != null) currentContext = turnUpdate.context!;
  if (turnUpdate.model != null) {
    currentConfig = currentConfig.copyWith(model: turnUpdate.model);
  }
  return (currentContext, currentConfig);
}

/// Drains the turn-boundary queue into the request: the polled steering
/// (and any follow-ups) plus the gh-2423 pending context notices, which
/// ride the same injection slot (last, after any steering) and never
/// count as steering extensions.
///
/// gh-2461: the steering-only verdict is captured BEFORE the machine
/// notices merge — a user/steering message ends the unattended stretch
/// and resets the identical-call streak; a context notice is not user
/// evidence, and a reset on it would buy a degenerate loop 5 fresh
/// identical calls exactly where notices fire most (near-limit reads).
/// Always returns `const []`: the boundary queue is fully consumed.
///
/// gh-2623 review: [steeringArrived] is the caller's STEERING-lane
/// verdict (whether that poll's steering lane was non-empty) — the
/// merged [pendingMessages] may also carry cap-exempt system notices,
/// which are machine content and must never reset the streak (the
/// doctrine this function already applies to gh-2423 context notices).
Future<List<Message>> _injectTurnBoundaryMessages(
  List<Message> pendingMessages,
  AgentLoopConfig config,
  IdenticalCallLoopGuard? loopGuard,
  AntiPollLoopGuard? pollGuard,
  AgentEventSink emit,
  Context currentContext,
  List<Message> newMessages, {
  required bool steeringArrived,
}) async {
  final pendingNotices = config.takePendingNotices?.call() ?? const <Message>[];
  // gh-2461 + gh-2495: a user/steering message ends the unattended
  // stretch — BOTH guard streaks reset (the anti-poll streak is its own
  // streak state and carries the same doctrine).
  if (steeringArrived) {
    loopGuard?.resetStreak();
    pollGuard?.resetStreak();
  }
  if (pendingNotices.isNotEmpty) {
    pendingMessages = [...pendingMessages, ...pendingNotices];
  }
  await injectPendingMessages(
    pendingMessages,
    emit,
    currentContext,
    newMessages,
  );
  return const [];
}

/// gh-2461: the identical-call guard for one run, or `null` when
/// [AgentLoopConfig.identicalCallNoticeThreshold] disables it (`<= 0`) —
/// the loop body then runs byte-identical to the pre-gh-2461 shape.
IdenticalCallLoopGuard? _identicalCallGuardOf(AgentLoopConfig config) {
  if (config.identicalCallNoticeThreshold <= 0) return null;
  return IdenticalCallLoopGuard(
    noticeThreshold: config.identicalCallNoticeThreshold,
    abortThreshold: config.identicalCallAbortThreshold,
    exemptTools: config.identicalCallExemptTools,
  );
}

/// gh-2495: the anti-poll guard for one run — the DISTINCT sibling rule
/// for poll cycles whose calls are all different (varying job ids) — or
/// `null` when [AgentLoopConfig.antiPollNoticeThreshold] disables it
/// (`<= 0`): the loop body then runs byte-identical to the pre-gh-2495
/// shape.
AntiPollLoopGuard? _antiPollGuardOf(AgentLoopConfig config) {
  if (config.antiPollNoticeThreshold <= 0) return null;
  return AntiPollLoopGuard(
    noticeThreshold: config.antiPollNoticeThreshold,
    abortThreshold: config.antiPollAbortThreshold,
  );
}

/// gh-2495: the anti-poll guard folds only the turns the identical-call
/// verdict leaves undelivered — the COMPLEMENT rule, so a single call
/// can never earn two notices (by construction, not by tie-breaking).
/// Returns `null` when the turn is not the poll guard's to fold.
PollGuardVerdict? _foldAntiPollVerdict(
  AntiPollLoopGuard? pollGuard,
  IdenticalCallVerdict? identicalVerdict,
  AssistantMessage message,
  List<ToolResultMessage> toolResults,
) {
  if (pollGuard == null) return null;
  if ((identicalVerdict?.action ?? IdenticalCallAction.none) !=
      IdenticalCallAction.none) {
    return null;
  }
  return pollGuard.acceptTurn(message, results: toolResults);
}

/// gh-2461 + gh-2495: applies the loop guards' verdicts for one turn.
/// The guards are folded at the call site (outcome-aware: a turn whose
/// every call failed is the tool-misuse breaker's jurisdiction, issue
/// #862 — it never advances either streak); the anti-poll guard folds
/// only turns the identical verdict leaves undelivered (the complement
/// rule). This applier delivers ONE verdict per turn — a single call can
/// never earn two notices (gh-2495: distinct rule sets, single
/// delivery).
///
/// - `abortRun`: the honest terminal lands via [finishWithoutStream] —
///   the 8th identical call (or 6th unchanged poll cycle) executed once,
///   the next one never happens. The run's final messages come back (the
///   abort arm never returns null).
/// - `injectNotice`: the armed notice rides AFTER this turn's tool
///   results — as a synthetic user message at the context tail it is the
///   model-visible LAST line on the next request (the gh-1603
///   continuation-nudge emission shape: MessageStart/End lands it in the
///   transcript and session record, a truthful record of what the model
///   was told).
/// - `none`: the run continues — returns null.
Future<List<Message>?> _applyLoopGuardVerdict({
  required IdenticalCallVerdict? identicalVerdict,
  required PollGuardVerdict? pollVerdict,
  required Context currentContext,
  required AgentLoopConfig config,
  required List<StrippedLedger> strippedLedgers,
  required List<Message> newMessages,
  required AgentEventSink emit,
}) async {
  // One delivery per turn (gh-2495): the poll verdict is only non-null
  // when the identical verdict was `none` — the tie is decided upstream.
  final identical = identicalVerdict?.action ?? IdenticalCallAction.none;
  final String text;
  final bool abort;
  switch (identical) {
    case IdenticalCallAction.abortRun:
      text = identicalVerdict!.text;
      abort = true;
    case IdenticalCallAction.injectNotice:
      text = identicalVerdict!.text;
      abort = false;
    case IdenticalCallAction.none:
      final poll = pollVerdict?.action ?? PollGuardAction.none;
      if (poll == PollGuardAction.none) return null;
      text = pollVerdict!.text;
      abort = poll == PollGuardAction.abortRun;
  }
  if (abort) {
    final stop = await finishWithoutStream(
      currentContext,
      emit,
      terminalMessage(config.model, StopReason.error, text),
    );
    newMessages.add(stop);
    return await _terminalRunMessages(
          stop,
          newMessages,
          currentContext.messages,
          strippedLedgers,
          config.finalizeGate,
          emit,
        ) ??
        newMessages;
  }
  await injectPendingMessages(
    [UserMessage.text(text)],
    emit,
    currentContext,
    newMessages,
  );
  return null;
}

/// Executes the assistant [message]'s tool calls (or fails them all when the
/// message was truncated by the token limit), appending the results to the
/// context and [newMessages]. Returns the results and whether tool turns
/// continue.
Future<ResultsHasMore> _runToolCallPhase(
  Context currentContext,
  AssistantMessage message,
  AgentLoopConfig currentConfig,
  ToolExecutor toolExecutor,
  CancelToken? cancelToken,
  AgentEventSink emit,
  List<Message> newMessages, {
  required bool Function() canInterruptForSteering,
}) {
  // The soft-yield token for this phase (see [currentYieldToken]): the first
  // steering arrival — in-process queue notification or the external probe's
  // slow poll — asks yield-aware long-running tools to finish early WITHOUT
  // stopping their work, so the user's message is delivered at the upcoming
  // step boundary instead of after the whole tool call.
  //
  // gh-2623 (AC3): the yield is gated on the steering cap — when the
  // steering budget is exhausted, a USER steering arrival must not
  // background a foreground tool for a message that cannot be delivered
  // this run (the boundary poll keeps it queued). A cap-exempt system
  // notice still yields: notices deliver without burning the budget.
  final yieldSource = CancelTokenSource();
  final notificationSub = currentConfig.steeringNotifications?.listen((_) {
    if (canInterruptForSteering()) {
      yieldSource.cancel('steering message arrived');
    }
  });
  Timer? probeTimer;
  final probe = currentConfig.hasPendingSteering;
  if (probe != null) {
    probeTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        if (await probe() && canInterruptForSteering()) {
          yieldSource.cancel('external steering message pending');
        }
      } on Object {
        // A probe failure must never break the tool phase.
      }
    });
    // Issue #1923 (app-binding pending-timer leak): the periodic probe
    // must not outlive the RUN. The whenComplete below only fires when
    // the phase settles; a run cancelled while a tool call is still
    // settling (esc mid-tool, a session torn down under a hung executor)
    // left the timer armed to the end of time. A run-token cancel tears
    // the probe down with the run.
    unawaited(
      cancelToken?.onCancel.then((_) {
        probeTimer = probeTimer?..cancel();
      }),
    );
  }
  return runZoned(
    () => _executeToolCallPhase(
      currentContext,
      message,
      currentConfig,
      toolExecutor,
      cancelToken,
      emit,
      newMessages,
    ),
    zoneValues: {yieldTokenZoneKey: yieldSource.token},
  ).whenComplete(() async {
    await notificationSub?.cancel();
    probeTimer?.cancel();
  });
}

Future<ResultsHasMore> _executeToolCallPhase(
  Context currentContext,
  AssistantMessage message,
  AgentLoopConfig currentConfig,
  ToolExecutor toolExecutor,
  CancelToken? cancelToken,
  AgentEventSink emit,
  List<Message> newMessages,
) async {
  final toolCalls = message.content.whereType<ToolCall>().toList();

  final toolResults = <ToolResultMessage>[];
  var hasMoreToolCalls = false;
  if (toolCalls.isNotEmpty) {
    // A "length" stop means the output was cut off by the token limit, so
    // every tool call in the message may carry truncated arguments. Fail
    // them all instead of executing potentially borked calls.
    final batch = message.stopReason == StopReason.length
        ? await failToolCallsFromTruncatedMessage(
            toolCalls,
            emit,
            config: currentConfig,
          )
        : await executeToolCalls(
            currentContext,
            message,
            toolCalls,
            currentConfig,
            toolExecutor,
            cancelToken,
            emit,
          );
    toolResults.addAll(batch.messages);
    hasMoreToolCalls = !batch.terminate;

    for (final result in toolResults) {
      currentContext.messages.add(result);
      newMessages.add(result);
    }
  }
  return (results: toolResults, hasMore: hasMoreToolCalls);
}

Future<List<Message>> _steeringMessages(AgentLoopConfig config) async {
  return await config.getSteeringMessages?.call() ?? const <Message>[];
}

/// Block structure of one outbound request message (F3): bounded full
