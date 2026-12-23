// Provider-phase steering interrupt (issue #1923 AC1): while the loop
// awaits a provider stream, steering had NO delivery path — the message
// queued invisibly until the submit returned (the #1916 857s stall, the
// owner's 2026-10-26 screenshot). This module makes the provider phase
// mirror the tool phase's yield: a steering arrival (in-process queue
// notification or the external probe) while the attempt is UNPRODUCTIVE
// cancels the attempt via a linked CancelToken, drains the pending
// steering, injects it into the rebuilt request, and resubmits.
//
// Unproductive (issue open question 1, card defaults):
// - zero bytes received → interrupt IMMEDIATELY on arrival;
// - bytes received → interrupt only once the stream has been silent for
//   `AgentLoopConfig.steeringStallWindow` (the existing stall window,
//   margin'd below the run-idle watchdog so the interrupt wins the race).
// A stream that keeps producing bytes is NEVER cancelled — steering keeps
// today's next-boundary semantics for healthy in-flight responses.
//
// A steering-cancel does NOT consume a retry attempt (open question 2
// default): the [SteeringInterruptFire] reason is deliberately outside the
// transient-retry ladder's resume class, and the loop's resubmit below is
// a plain `continue`, touching no retry/heal budget.

import 'package:meta/meta.dart';
import 'dart:async';

import '../cancel_token.dart';
import '../context.dart';
import '../types.dart';
import 'agent_loop.dart';
import 'agent_loop_image_recovery.dart';
import 'agent_loop_message_cap.dart';
import 'dart:math';
import 'dart:convert';
import 'image_recovery.dart' show ImagePayloadRecoveryState;
import '../compaction/working_set_snapshot.dart'
    show appendWorkingSetToSystemPrompt;
import '../model.dart';
import '../skills/operative_pins.dart'
    show
        defaultPinBudgetChars,
        injectOperativePinCarriers,
        operativePinConfig,
        operativePinNotice;
import '../trajectory/event_projection.dart' show textPayloadOf;
import '../trajectory/trajectory_blobs.dart';
import '../trajectory/trajectory_record.dart';
import 'image_registry.dart';
import 'tool_pairing.dart';

typedef AssistantMessageContextPair = (AssistantMessage, Context);
typedef ContextToolPairingRepairReportPair = (Context, ToolPairingRepairReport);

/// Internal: shared across the agent_loop facade files.
@internal
/// Per-event progress of one provider attempt: whether ANY event arrived
/// ("bytes") and when the last one landed. The steering-interrupt watch
/// reads it; `_consumeResponseStream` marks it.
final class StreamProgress {
  // Monotonic on purpose (bot r2 suggestion): the stall timers are
  // monotonic, so an NTP step between mark() and a timer callback must
  // not inflate or fire-early the silence math.
  final _sinceLastActivity = Stopwatch()..start();

  /// Whether the attempt received at least one stream event.
  bool sawBytes = false;

  /// Whether the steering-interrupt watch cancelled this attempt to
  /// deliver pending steering (issue #1923). The aborted terminal event
  /// such a cancel produces is self-inflicted, never a failure.
  bool steeringInterrupted = false;

  void mark() {
    sawBytes = true;
    _sinceLastActivity
      ..reset()
      ..start();
  }

  Duration get silence => _sinceLastActivity.elapsed;
}

/// The per-attempt steering-interrupt supervisor: listens for steering
/// arrivals and fires the interrupt by cancelling the RUN token's source
/// with [SteeringInterruptFire] when the attempt looks unproductive. The
/// run token stays THE token the provider call holds — the transient
/// ladder's watchdog-replay/reset-in-place contract (#1126/#1132/gh-1308)
/// is untouched, and a steering cancel never reaches its replay classes
/// (the resolver below owns it). One instance per attempt; [dispose]
/// always runs.
final class _SteeringYieldWatch {
  _SteeringYieldWatch({
    required this.config,
    this._runSource,
    this.canInterruptForSteering,
    this.interruptsDisarmed = false,
  }) : progress = StreamProgress();

  final AgentLoopConfig config;
  final CancelTokenSource? _runSource;
  final StreamProgress progress;

  /// gh-2623 Gate 1 (pre-fire guard): whether steering can still be
  /// DRAINED in this run. The loop supplies
  /// `steeringExtensions < maxSteeringTurns || a cap-exempt notice is
  /// pending`; when it answers false the watch stays INERT — an at-cap
  /// steering arrival never cancels an in-flight provider request, the
  /// attempt finishes normally and the undelivered steering stays queued
  /// for the next run (the cap doc's boundary-settle contract). Evaluated
  /// lazily at every fire path: the cap cannot change mid-attempt, but a
  /// cap-exempt notice can arrive mid-attempt and IS deliverable by an
  /// interrupt.
  final bool Function()? canInterruptForSteering;

  /// gh-2623 Gate 2 disarm: when true the watch arms NOTHING (no arrival
  /// listener, no probe timer, no stall watch) and can never cancel the
  /// run token. Set for the remainder of the streamed response after an
  /// empty-drain recovery (see [_resolveAttemptOutcome]) so an
  /// undrainable pending item cannot spin cancel/resubmit forever.
  final bool interruptsDisarmed;

  /// Whether the interrupt is allowed to fire right now.
  bool get _interruptAllowed =>
      !(interruptsDisarmed) && (canInterruptForSteering?.call() ?? true);

  StreamSubscription<void>? _sub;
  Timer? _probeTimer;
  Timer? _stallTimer;
  Timer? _decisionTimer;
  var _stallWatchArmed = false;

  /// Whether [dispose] ran. A disposed watch must NEVER touch the run
  /// token again: the token is the RUN's, it outlives this attempt's
  /// watch, and a late fire (an in-flight probe await, a deferred
  /// decision) would spuriously cancel the NEXT attempt or a tool phase
  /// (bot r1 blocker 2). Every fire path re-checks this.
  var _disposed = false;

  /// The run token the interrupt lands on (null source = a bare loop run
  /// without a source: the watch stays inert — the pre-#1923 semantics).
  CancelToken? get runToken => _runSource?.token;

  /// Whether the run latch was cancelled at all (any reason).
  bool get fired => runToken?.isCancelled ?? false;

  /// Whether the cancel was a STEERING interrupt (not a user abort or a
  /// watchdog fire riding the same token).
  bool get firedForSteering => runToken?.cancelReason is SteeringInterruptFire;

  /// Seconds of stall recorded at fire time (the AC4 notice's `Ns`).
  int get firedStallSeconds {
    final reason = runToken?.cancelReason;
    if (reason is! SteeringInterruptFire) return 0;
    return reason.duration?.inSeconds ?? 0;
  }

  /// Starts the steering listeners: the in-process arrival stream, plus
  /// the same 2s external probe cadence the tool phase uses. A run-token
  /// cancel tears the watch down with the run (the app-binding
  /// pending-timer lesson): a watchdog-resumed attempt is the ladder's
  /// business, never this watch's, and a hung attempt must not leave the
  /// probe timer armed past the run.
  void start() {
    // gh-2623 Gate 2 disarm: a watch riding the post-recovery resubmit
    // arms nothing — the pending item that fired the (now recovered)
    // interrupt is undrainable, and re-arming would spin the
    // cancel/resubmit loop the disarm exists to break.
    if (interruptsDisarmed) {
      if (runToken != null) {
        unawaited(runToken!.onCancel.then((_) => dispose()));
      }
      return;
    }
    _sub = config.steeringNotifications?.listen((_) => _onSteeringSignal());
    final probe = config.hasPendingSteering;
    if (probe != null) {
      _probeTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
        try {
          if (await probe()) _onSteeringSignal();
        } on Object {
          // A probe failure must never break the attempt.
        }
      });
    }
    if (runToken != null) {
      unawaited(runToken!.onCancel.then((_) => dispose()));
    }
  }

  /// A steering arrival: decide immediately — zero bytes means the submit
  /// never produced anything, so interrupt now; an already-silent stream
  /// (silence past the stall window) is unproductive, interrupt now;
  /// otherwise arm the one-shot stall watch that fires if the stream goes
  /// quiet for the window. A productive stream is never cancelled here.
  void _onSteeringSignal() {
    if (_disposed || fired) return;
    // gh-2623 Gate 1: at-cap steering (and any arrival while the
    // interrupt is disarmed) must not even arm the decision/stall
    // machinery — the in-flight request stays untouched.
    if (!_interruptAllowed) return;
    // The decision defers one macrotask: a stream whose first events are
    // already buffered in the response controller but not yet consumed
    // (events pushed and the steer landing in the same synchronous block
    // — deterministic fakes do exactly this) would otherwise read as
    // zero-byte. `await for` drains its microtasks before the deferred
    // timer runs, so buffered bytes count; a genuinely stalled connect
    // still reads zero-byte here. Cost: well under a millisecond of the
    // AC1 latency budget.
    _decisionTimer = Timer(Duration.zero, () {
      if (_disposed || fired) return;
      if (!progress.sawBytes) {
        _fire('steering arrived with no provider bytes yet');
        return;
      }
      final window = config.steeringStallWindow();
      if (window <= Duration.zero) return; // mid-stream interrupts disabled
      if (progress.silence >= window) {
        _fire('steering arrived on a stream silent for the stall window');
        return;
      }
      _armStallWatch();
    });
  }

  /// One-shot re-arming stall timer: fires the interrupt exactly when
  /// silence reaches the window; a byte in the meantime re-arms for the
  /// remaining budget. Exact timing, no polling.
  void _armStallWatch() {
    if (_stallWatchArmed) return;
    _stallWatchArmed = true;
    _rearmStallTimer();
  }

  void _rearmStallTimer() {
    _stallTimer?.cancel();
    // Re-read the provider per re-arm: a mid-run failover re-windows the
    // watchdog, and this timer must chase the window that is actually
    // armed (bot r2, thread PRRT_kwDOTXdlLc6wfxlV).
    final window = config.steeringStallWindow();
    final remaining = window - progress.silence;
    _stallTimer = Timer(
      remaining <= Duration.zero ? Duration.zero : remaining,
      () {
        if (fired) return;
        if (progress.silence >= window) {
          _fire('stream silent for the stall window after steering arrived');
        } else {
          _rearmStallTimer();
        }
      },
    );
  }

  void _fire(String detail) {
    final source = _runSource;
    // The disposed guard is load-bearing (bot r1 blocker 2): every path
    // here may resume after [dispose] (the probe's async await, a
    // decision timer that already left the gate) and the run token
    // outlives this watch.
    if (_disposed) return;
    if (source == null || source.token.isCancelled) return;
    // gh-2623 Gate 1: never cancel when steering cannot be drained in
    // this run (cap exhausted) or the interrupt is disarmed — a
    // self-inflicted abort must not exist (NoSelfInflictedAbortInvariant).
    if (!_interruptAllowed) return;
    _stallTimer?.cancel();
    progress.steeringInterrupted = true;
    source.cancel(
      SteeringInterruptFire(
        'steering interrupt: $detail '
        '(stalled ${progress.silence.inSeconds}s, '
        '${progress.sawBytes ? 'mid-stream' : 'zero bytes'})',
        progress.silence,
      ),
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    await _sub?.cancel();
    _probeTimer?.cancel();
    _stallTimer?.cancel();
    _decisionTimer?.cancel();
  }
}

/// The steering-interrupt resubmit: reports the AC4 notice, drains the
/// pending steering into the transcript (the same truthful
/// MessageStart/End pair the boundary injection emits — gh-1577) and hands
/// back the context the rebuilt request rides. The caller `continue`s the
/// attempt loop — no retry budget is touched.
Future<Context> _steeringInterruptResubmit(
  List<Message> steering,
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
  List<Message> newMessages,
  int stallSeconds,
) async {
  config.steeringInterruptNotice?.call(
    'steering queued — provider stalled $stallSeconds seconds, '
    'interrupting to deliver',
  );
  await injectPendingMessages(steering, emit, context, newMessages);
  config.steeringInterruptNotice?.call(
    'steering delivered into rebuilt request',
  );
  return context;
}

/// What the attempt loop does with one finished attempt: return
/// [turn] (the run path takes it), or adopt [context] as the new loop
/// context and RESUBMIT (a steering interrupt — never a retry), or adopt
/// the retry instruction's context and flags (a heal consumed its
/// one-shot). Extracted so the loop body stays under the CRAP ratchet.
///
/// The steering-interrupt path also RE-ARMS the run latch
/// (`CancelToken.reset`): the interrupt cancelled the run token with
/// [SteeringInterruptFire] to abort the unproductive submit, and the
/// resubmit is a fresh attempt of the SAME run — the latch re-opens in
/// place exactly like the ladder's watchdog replays (#1132 discipline),
/// keeping later user aborts and watchdog fires live. A cancel landing in
/// the microtask-scale reset window is dropped (the `reset` contract's
/// accepted sharp edge — the same class #1121 accepted for the watchdog
/// resume).
Future<AttemptOutcome> _resolveAttemptOutcome({
  required AttemptResult result,
  required _SteeringYieldWatch steer,
  required CancelToken? cancelToken,
  required Future<List<Message>> Function() drainSteering,
  required Context context,
  required AgentLoopConfig config,
  required AgentEventSink emit,
  required List<Message> newMessages,
}) async {
  switch (result) {
    case AttemptReturn():
      if (steer.firedForSteering) {
        final steering = await drainSteering();
        if (steering.isNotEmpty) {
          // Re-arm the latch BEFORE the resubmit (see the doc): the
          // interrupt abort owned the cancel; the fresh attempt rides a
          // live token again.
          cancelToken?.reset();
          return AttemptOutcome(
            context: await _steeringInterruptResubmit(
              steering,
              context,
              config,
              emit,
              newMessages,
              steer.firedStallSeconds,
            ),
          );
        }
        // gh-2623 Gate 2 (LostDrainRaceRecoveryInvariant): the abort was
        // SELF-INFLICTED and there is nothing to deliver — the queue was
        // concurrently drained, the guard filtered the message, or the
        // cap was reached between the signal and this drain. NEVER return
        // the aborted turn: reset the latch and resubmit the SAME context
        // with steering interrupts DISARMED for the remainder of this
        // streamed response (no zero-byte cancel/resubmit spin on the
        // undrainable pending item), zero AC4 notices, zero retry-budget
        // consumption. Queued steering still delivers at the next turn
        // boundary; the run settles stop there.
        cancelToken?.reset();
        return AttemptOutcome(
          context: context,
          steeringInterruptDisarmed: true,
        );
      }
      return AttemptOutcome(turn: result.turn);
    case AttemptRetry():
      // A steering fire that raced a heal retry must not leave the latch
      // cancelled into the retried attempt (bot r2 thread): the queued
      // steering still drains at the boundary — the retry just rides a
      // live token.
      if (steer.firedForSteering) cancelToken?.reset();
      return AttemptOutcome(
        context: result.nextContext,
        reliefUsed: result.reliefUsed,
        pairingHealed: result.pairingHealed,
      );
  }
}

/// Internal: shared across the agent_loop facade files.
@internal
/// The attempt loop's next action — see [_resolveAttemptOutcome]. `turn`
/// non-null ends the streamed response; otherwise [context] is adopted
/// (resubmit or heal retry) with the cross-attempt one-shot flags.
class AttemptOutcome {
  const AttemptOutcome({
    this.turn,
    this.context,
    this.reliefUsed,
    this.pairingHealed,
    this.steeringInterruptDisarmed,
  });

  final (AssistantMessage, Context)? turn;
  final Context? context;
  final bool? reliefUsed;
  final bool? pairingHealed;

  /// gh-2623 Gate 2: set on the empty-drain recovery resubmit — the
  /// rebuilt attempt (and every later attempt of this streamed response)
  /// runs with steering interrupts disarmed.
  final bool? steeringInterruptDisarmed;
}

// The streamed-response driver the interrupt watches own: moved here
// with the steering-yield work (issue #1923) so agent_loop.dart stays
// under the 2800-line gate.
/// Internal: shared across the agent_loop facade files.
@internal
/// Retries a degenerate-empty completion with the same context (bounded by
/// `config.maxEmptyRetries`; a blank answer never ends a run on the first
/// try). The retried messages stay in the transcript (truthful record) and
/// the gh-1577 hiccup policy lives in `agent_loop_empty_completion.dart`.
Future<AssistantMessageContextPair> retryDegenerateEmpty(
  AssistantMessage message,
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
  StreamFunction streamFunction,
  CancelToken? cancelToken, {
  required List<Message> newMessages,
  required Future<List<Message>> Function() drainSteering,
  CancelTokenSource? cancelTokenSource,
  bool Function()? canInterruptForSteering,
}) => retryEmptyCompletion(
  message,
  context,
  config,
  emit,
  streamFunction,
  cancelToken,
  newMessages: newMessages,
  drainSteering: drainSteering,
  cancelTokenSource: cancelTokenSource,
  canInterruptForSteering: canInterruptForSteering,
);

/// Internal: shared across the agent_loop facade files.
@internal
/// Streams one assistant response from the provider, emitting message
/// lifecycle events and keeping the partial message in [context.messages]
/// up to date (partial-first). Port of pi's `streamAssistantResponse`.
///
/// Issue #1923 AC1: each attempt runs under a steering-interrupt watch —
/// a steering arrival while the attempt is UNPRODUCTIVE (zero bytes, or
/// silent past `config.steeringStallWindow`) cancels it, drains the
/// pending steering via [drainSteering], injects it into the rebuilt
/// request (preserving the partial per existing abort semantics), and
/// resubmits WITHOUT consuming a retry attempt. Productive streams are
/// never cancelled — steering keeps its next-boundary semantics.
Future<AssistantMessageContextPair> streamAssistantResponse(
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
  StreamFunction streamFunction,
  CancelToken? cancelToken, {
  required List<Message> newMessages,
  required Future<List<Message>> Function() drainSteering,
  CancelTokenSource? cancelTokenSource,
  bool Function()? canInterruptForSteering,
}) async {
  // Issue #862: drain the armed corrective note once per streamed response
  // (not per built context) so a mid-turn retry re-attaches it.
  final misuseNote = config.toolMisuseBreaker?.drainPendingNote();
  // Hardening over pi: short-circuit an already-cancelled token instead of
  // relying on the provider to surface the abort as an error event.
  if (isCancelRequested(cancelToken)) {
    return await abortedTurn(context, config, emit);
  }
  try {
    return await _streamAssistantResponseInner(
      context,
      config,
      emit,
      streamFunction,
      cancelToken,
      newMessages: newMessages,
      drainSteering: drainSteering,
      cancelTokenSource: cancelTokenSource,
      misuseNote: misuseNote,
      canInterruptForSteering: canInterruptForSteering,
    );
  } finally {
    // gh-1934 review: a ladder pass arms its retry note right before the
    // retry build; if that build never streams (the run aborted or threw
    // between the arm and the rebuild), the stale one-shot claim must not
    // ride an unrelated later request of the session. Every consumed
    // note makes this a no-op.
    config.imageRecovery?.disarmNote();
  }
}

/// The attempt loop proper, beneath the recovery-note disarm guard.
Future<AssistantMessageContextPair> _streamAssistantResponseInner(
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
  StreamFunction streamFunction,
  CancelToken? cancelToken, {
  required List<Message> newMessages,
  required Future<List<Message>> Function() drainSteering,
  CancelTokenSource? cancelTokenSource,
  required String? misuseNote,
  bool Function()? canInterruptForSteering,
}) async {
  var reliefUsed = false;
  var pairingHealed = false;
  // gh-2623 Gate 2: once an empty-drain recovery resubmits, steering
  // interrupts stay DISARMED for the remainder of this streamed response
  // — the pending item that fired the recovered interrupt is undrainable,
  // and re-arming would spin cancel/resubmit forever.
  var steeringInterruptsDisarmed = false;
  // gh-1680: one-shot message-cap heal state; when armed, the next
  // rebuilt payload coalesces toward its target.
  final capState = CapHealState();
  // Issue #1750: one-shot image-cap heal state; the learned cap rides
  // the retried request build and latches for the run.
  final imageCapState = ImageCapHealState();
  // gh-1934: the bounded 413 image-payload recovery ladder; pass 1
  // halves the (provider, model)-keyed adaptive budget, pass 2 strips
  // all images, and the per-model consequences ride config.imageRecovery.
  final image413State = Image413RecoveryState();
  for (var attempt = 0; ; attempt++) {
    final steer = _SteeringYieldWatch(
      config: config,
      runSource: cancelTokenSource,
      canInterruptForSteering: canInterruptForSteering,
      interruptsDisarmed: steeringInterruptsDisarmed,
    );
    final progress = steer.progress;
    steer.start();
    AttemptResult result;
    try {
      result = await streamAttempt(
        context,
        config,
        emit,
        streamFunction,
        cancelToken,
        misuseNote: misuseNote,
        capState: capState,
        imageCapState: imageCapState,
        image413State: image413State,
        reliefUsed: reliefUsed,
        pairingHealed: pairingHealed,
        progress: progress,
      );
    } finally {
      await steer.dispose();
    }
    final outcome = await _resolveAttemptOutcome(
      result: result,
      steer: steer,
      cancelToken: cancelToken,
      drainSteering: drainSteering,
      context: context,
      config: config,
      emit: emit,
      newMessages: newMessages,
    );
    if (outcome.turn != null) return outcome.turn!;
    // Adopt and loop again: a steering-interrupt resubmit (deliberately
    // NOT counted as a retry attempt — issue #1923 open question 2
    // default: user-driven, not a failure) or a heal's one-shot retry.
    context = outcome.context!;
    if (outcome.reliefUsed != null) reliefUsed = outcome.reliefUsed!;
    if (outcome.pairingHealed != null) {
      pairingHealed = outcome.pairingHealed!;
    }
    if (outcome.steeringInterruptDisarmed != null) {
      steeringInterruptsDisarmed = outcome.steeringInterruptDisarmed!;
    }
  }
}

/// Internal: shared across the agent_loop facade files.
@internal
/// The mid-turn over-window guard (issue #387): tool outputs can balloon
/// one turn far past the model window (a 287k-token live context on a
/// 200k model was seen in the wild because compaction only runs at turn
/// boundaries). Stops BEFORE the request instead of silently sending a
/// context the model cannot fit — the run ends with a clear error, the
/// tool results stay in the session, and the post-run auto-compaction
/// (with its local-trim valve) shrinks the transcript for the next turn.
/// Only a GROSS overflow trips this (past the window itself): between the
/// compaction trigger (window - reserve) and the window, the normal
/// post-run compaction flow still owns the decision.
///
/// Issue #387 emergency relief: offers the host ONE synchronous
/// compaction over the live transcript before giving up. A non-null
/// result replaces the loop context (`retried`) and the request is
/// rebuilt and retried; null, a throw, or a still-over result keeps the
/// verbatim guard error. Bounded to one attempt — a tool result bigger
/// than the window fails fast here instead of looping.
typedef OverWindowGuardStep = ({
  /// The loop's live context after the guard (relief may have replaced
  /// it — adopt when [retried]).
  Context context,
  bool reliefUsed,
  bool retried,
  (AssistantMessage, Context)? terminal,
});

/// Internal: shared across the agent_loop facade files.
@internal
void drive(AgentEventStream stream, Future<void> run) {
  unawaited(
    run
        .then((_) => stream.end())
        // The loop converts provider/tool failures into events, so reaching
        // here means a loop bug; still close the stream rather than hang.
        .catchError((Object _) => stream.end()),
  );
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Emits and appends the queued steering/follow-up [pendingMessages] before
/// the next assistant response.
Future<void> injectPendingMessages(
  List<Message> pendingMessages,
  AgentEventSink emit,
  Context currentContext,
  List<Message> newMessages,
) async {
  for (final message in pendingMessages) {
    await emit(MessageStartEvent(message));
    await emit(MessageEndEvent(message));
    currentContext.messages.add(message);
    newMessages.add(message);
  }
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Whether the run was cancelled before its request went out.
bool isCancelRequested(CancelToken? cancelToken) =>
    cancelToken != null && cancelToken.isCancelled;

/// Internal: shared across the agent_loop facade files.
@internal
/// The already-cancelled turn: no request leaves the loop.
Future<AssistantMessageContextPair> abortedTurn(
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
) async {
  return (
    await finishWithoutStream(
      context,
      emit,
      terminalMessage(config.model, StopReason.aborted, 'Operation aborted'),
    ),
    context,
  );
}

/// Internal: shared across the agent_loop facade files.
@internal
/// A provider/runtime error thrown by the stream call itself becomes an
/// error turn, not a crash.
Future<AssistantMessageContextPair> providerErrorTurn(
  Context context,
  AgentLoopConfig config,
  AgentEventSink emit,
  Object error,
) async {
  return (
    await finishWithoutStream(
      context,
      emit,
      terminalMessage(config.model, StopReason.error, '$error'),
    ),
    context,
  );
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Builds the synthetic error turn for a provider stream that closed
/// without any terminal event (provider bug): keep the streamed partial
/// when one landed, otherwise synthesize an empty error message.
AssistantMessage streamEndedWithoutTerminal(
  AgentLoopConfig config,
  AssistantMessage? partial,
) {
  const errorText = 'Provider stream ended without a terminal event';
  return (partial ?? terminalMessage(config.model, StopReason.error, errorText))
      .copyWith(stopReason: StopReason.error, errorMessage: errorText);
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Applies the request-payload rewrites before a provider call: the
/// `transformContext` hook and the symmetric tool-pairing repair. Only the
/// request payload is rewritten, never the transcript. Returns the payload
/// plus what the pairing repair changed (empty when nothing did).
Future<ContextToolPairingRepairReportPair> buildRequestContext(
  Context context,
  AgentLoopConfig config,
  CancelToken? cancelToken, {
  String? misuseNote,
  int? capCoalesceTarget,
  int? imageCapOverride,
  ImagePayloadRecoveryState? recovery,
}) async {
  // pi applies transformContext (then convertToLlm) before each provider
  // call; only the request payload is rewritten, never the transcript.
  var requestContext = context;
  // gh-2458: the LIVE tool list rides every request — a mid-loop mount
  // (`others` → `ToolAvailabilityGate.apply` → `agent.state.tools`) must
  // be advertised by the NEXT request in the SAME run; the run-start
  // snapshot would keep the mounted tool invisible to the provider, so
  // the model can never emit its call. First rewrite, so every later
  // payload rewrite captures the fresh list.
  final liveTools = config.toolsProvider?.call();
  if (liveTools != null) {
    requestContext = Context(
      systemPrompt: requestContext.systemPrompt,
      messages: requestContext.messages,
      tools: liveTools,
    );
  }
  final transformContext = config.transformContext;
  if (transformContext != null) {
    requestContext = Context(
      systemPrompt: context.systemPrompt,
      messages: await transformContext(List.of(context.messages), cancelToken),
      // gh-2458 (review round 2): thread `requestContext.tools`, not the
      // run-start `context.tools` — the liveTools rewrite above may have
      // already swapped in the mounted list, and this rebuild must not
      // clobber it back to the snapshot.
      tools: requestContext.tools,
    );
  }
  // Session image registry (#171): unique history images ride once as
  // `[Image N]` carriers; every other occurrence becomes a text ref.
  // Payload-only rewrite — the transcript is never touched, and the
  // kill switch (`images.registry: false`) skips it entirely. Issue
  // #1750: the cap resolves per model (latched > perModel config >
  // catalog maxImages > the global maxPerRequest) so a request never
  // carries more unique images than the target model accepts. #1889:
  // the host-facing seam is the per-request report (one call per
  // build, zero drops included) — hosts aggregate + latch it into a
  // single user-facing notice; per-image detail stays on the debug
  // surface inside the same report.
  final rewritten = rewriteRequestImages(
    requestContext.messages,
    provider: config.model.provider,
    modelId: config.model.id,
    catalogMaxImages: config.model.maxImages,
    capOverride: imageCapOverride,
    recovery: recovery,
  );
  if (!identical(rewritten, requestContext.messages)) {
    requestContext = Context(
      systemPrompt: requestContext.systemPrompt,
      messages: rewritten,
      tools: requestContext.tools,
    );
  }
  requestContext = appendRecoveryNote(requestContext, recovery);
  // gh-1409: compaction-pinned skill operative lines ride every
  // post-boundary request as the verbatim carrier (AC2) — payload-only,
  // the transcript is never touched; the kill switch
  // (`operativePinConfig.enabled = false`) skips it entirely. Runs BEFORE
  // tool-pairing repair: the carrier is a standalone user message and can
  // never break a call/result run (it anchors outside them).
  if (config.operativeSkills.isNotEmpty && operativePinConfig.enabled) {
    // E9: the pin budget shrinks proportionally on tiny windows so pins
    // never crowd out the recent-token working set — an eighth of the
    // effective window, floored at 1024 chars (one 512-char line plus
    // envelope), capped at the configured budget.
    final window = effectiveContextWindow(
      config.model.contextWindow,
      config.contextWindowCap,
    );
    final budgetChars = min(
      operativePinConfig.budgetChars ?? defaultPinBudgetChars,
      // E9: at most an eighth of the effective window, floored at 1024
      // chars (one 512-char line plus envelope) — a large window keeps the
      // full default budget, a tiny one shrinks the pins proportionally.
      max(window ~/ 8, 1024),
    );
    final injected = injectOperativePinCarriers(
      requestContext.messages,
      skills: config.operativeSkills,
      budgetChars: budgetChars,
      onNotice: operativePinNotice,
    );
    if (!identical(injected, requestContext.messages)) {
      requestContext = Context(
        systemPrompt: requestContext.systemPrompt,
        messages: injected,
        tools: requestContext.tools,
      );
    }
  }
  // Broken tool pairing (orphan results at any position, displaced results,
  // duplicate ids, unanswered calls) makes providers hard-400 EVERY
  // subsequent request; repair the payload, never the transcript.
  // gh-1449: already-reported orphans drop silently; fresh ones are noted
  // once. gh-2270: the latch does NOT fire here — a built request can
  // still be terminal-refused (over-window) or thrown away pre-wire, and a
  // request that never streamed must not consume the one-shot. The keys
  // latch at delivery — the first stream event, in [streamAttempt].
  final repaired = repairToolPairing(
    requestContext.messages,
    reportedOrphanKeys: config.reportedOrphanKeys ?? const <String>{},
  );
  if (!identical(repaired.messages, requestContext.messages)) {
    requestContext = Context(
      systemPrompt: requestContext.systemPrompt,
      messages: repaired.messages,
      tools: requestContext.tools,
    );
  }
  // gh-1680: armed cap repair coalesces the payload; AC7 keeps the transcript untouched.
  requestContext = applyMessageCapCoalesceIfSet(
    requestContext,
    capCoalesceTarget,
  );
  // gh-1556: an armed session deadline rides every request payload as a
  // trailing `time-left:` line — a standalone user message, so it can
  // never break a call/result run (same seat as the misuse note below).
  // Payload-only: the transcript is never touched, and a null provider
  // result (deadline unset/cleared) keeps the request byte-for-byte.
  final budgetLine = config.budgetLineProvider?.call();
  if (budgetLine != null) {
    requestContext = Context(
      systemPrompt: requestContext.systemPrompt,
      messages: [...requestContext.messages, UserMessage.text(budgetLine)],
      tools: requestContext.tools,
    );
  }
  // Issue #862: an armed corrective note rides the NEXT request payload as
  // a trailing user message — visible to the model, never in the transcript.
  // Drained ONCE by the caller ([streamAssistantResponse], before the
  // attempt loop) and re-attached on every rebuild, so an over-window
  // retry cannot silently drop an already-armed note (issue #862 review).
  if (misuseNote != null) {
    requestContext = Context(
      systemPrompt: requestContext.systemPrompt,
      messages: [...requestContext.messages, UserMessage.text(misuseNote)],
      tools: requestContext.tools,
    );
  }
  // gh-2423 (C1): the agent's working set rides the SYSTEM channel of
  // every request — a suffix on the system prompt, decided LAST so every
  // rewrite above priced the static prompt and the request snapshot
  // captures what is really sent. Payload-only: no message, no record.
  final workingSet = await config.workingSetProvider?.call();
  if (workingSet != null) {
    final systemPrompt = appendWorkingSetToSystemPrompt(
      requestContext.systemPrompt,
      workingSet,
    );
    if (!identical(systemPrompt, requestContext.systemPrompt)) {
      requestContext = Context(
        systemPrompt: systemPrompt,
        messages: requestContext.messages,
        tools: requestContext.tools,
      );
    }
  }
  return (requestContext, repaired.report);
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Builds the outbound-request capture emitted with [ModelRequestEvent]
/// (issue #385): the cheap summary (message count/sizes, tool names,
/// bounded previews), the per-message block structure (F3), the full
/// system-prompt blob (F1), the complete tool-manifest blob (F2), and —
/// when [config.wireDump] is on — the RAW serialized request payload (F5;
/// hosts redact and cap before persisting).
ModelRequestEvent captureRequest(AgentLoopConfig config, Context context) {
  final messages = [
    for (final message in context.messages)
      TrajectoryRequestMessageSummary(
        role: message.role,
        // Unserializable arguments degrade to the placeholder instead of
        // throwing mid-loop (issue #385 E3: never a crash).
        chars: _safeJsonEncode(message.toJson()).length,
        preview: _requestPreview(message),
        blocks: _requestBlocksOf(message),
      ),
  ];
  final tools = context.tools ?? const <Tool>[];
  final prompt = context.systemPrompt;
  final promptBlob = prompt == null || prompt.isEmpty
      ? null
      : TrajectoryPromptBlob.of(prompt);
  final manifestBlob = tools.isEmpty
      ? null
      : TrajectoryToolManifestBlob.of(tools);
  return ModelRequestEvent(
    // gh-1073: the per-message detail is capped to the newest tail — an
    // unbounded summary of a 1000-message request is what grew the ledger
    // records to ~0.5 MB each.
    detail: capTrajectoryRequestDetail(
      TrajectoryRequestDetail(
        messageCount: messages.length,
        systemPromptChars: prompt?.length ?? 0,
        toolCount: tools.length,
        toolNames: [for (final tool in tools) tool.name],
        messages: messages,
        systemPromptHash: promptBlob?.hash,
        toolManifestHash: manifestBlob?.hash,
      ),
    ),
    promptBlob: promptBlob,
    manifestBlob: manifestBlob,
    rawWireDump: config.wireDump ? trajectoryWireDumpPayload(context) : null,
  );
}

/// Internal: shared across the agent_loop facade files.
@internal
/// The rename core of [_stampSessionUniqueToolCallIds] against a
/// caller-owned [used] set (mutated: every id, original or fresh,
/// registers). Shared by the final-message pass and the per-partial pass in
/// [_consumeResponseStream] so both produce the same ids for one stream.
AssistantMessage stampAgainstUsed(AssistantMessage message, Set<String> used) {
  var changed = false;
  final content = <ContentBlock>[];
  for (final block in message.content) {
    if (block is! ToolCall) {
      content.add(block);
      continue;
    }
    final renamed = _freshToolCallId(block, used);
    changed = changed || !identical(renamed, block);
    content.add(renamed);
  }
  return changed ? message.copyWith(content: content) : message;
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Collects every tool-call id visible in `messages[0, end)`: ids of calls
/// inside assistant messages and ids of the results answering them.
Set<String> transcriptToolCallIds(List<Message> messages, int end) {
  final used = <String>{};
  for (var i = 0; i < end; i++) {
    switch (messages[i]) {
      case AssistantMessage(:final content):
        for (final block in content) {
          if (block is ToolCall) used.add(block.id);
        }
      case ToolResultMessage(:final toolCallId):
        used.add(toolCallId);
      default:
        break;
    }
  }
  return used;
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Finalizes the streamed terminal event into the context. The finished
/// message's tool-call ids are first made session-unique (issue #85:
/// some providers emit per-run position counters like `bash_198` that reset
/// every run — ids are stamped against everything already in the transcript
/// so replay/trim/branch can never put duplicate ids into one request).
Future<AssistantMessage> finishStreamed(
  Context context,
  AgentEventSink emit,
  bool addedPartial,
  AssistantMessageEvent terminalEvent,
) async {
  var finalMessage = terminalEvent.partial;
  finalMessage = _stampSessionUniqueToolCallIds(
    finalMessage,
    context,
    skipLast: addedPartial,
  );
  if (addedPartial) {
    context.messages[context.messages.length - 1] = finalMessage;
  } else {
    context.messages.add(finalMessage);
    await emit(MessageStartEvent(finalMessage));
  }
  await emit(MessageEndEvent(finalMessage));
  return finalMessage;
}

/// Internal: shared across the agent_loop facade files.
@internal
/// Appends (or replaces the partial with) [message] and emits its lifecycle
/// events, for paths where no provider events flowed.
Future<AssistantMessage> finishWithoutStream(
  Context context,
  AgentEventSink emit,
  AssistantMessage message, {
  bool replaceLast = false,
}) async {
  if (replaceLast) {
    context.messages[context.messages.length - 1] = message;
  } else {
    context.messages.add(message);
    await emit(MessageStartEvent(message));
  }
  await emit(MessageEndEvent(message));
  return message;
}

/// Internal: shared across the agent_loop facade files.
@internal
AssistantMessage terminalMessage(
  Model model,
  StopReason stopReason,
  String errorMessage,
) {
  return AssistantMessage(
    content: const [],
    api: model.api,
    provider: model.provider,
    model: model.id,
    usage: Usage.zero,
    stopReason: stopReason,
    errorMessage: errorMessage,
    timestamp: DateTime.now(),
  );
}

/// Internal: shared across the agent_loop facade files.
@internal
Future<OverWindowGuardStep> overWindowGuardTurn(
  Context context,
  Context requestContext,
  AgentLoopConfig config,
  AgentEventSink emit,
  bool reliefUsed,
  CancelToken? cancelToken,
  int window,
  int tokens, {
  bool sendAnyway = false,
}) async {
  // `window`/`tokens` are computed synchronously by the caller (the same
  // accounting basis as the host's ctx meter and the compaction
  // threshold: transcript estimate PLUS the system-prompt / tool-schema
  // overhead when no provider-usage anchor prices them in — an
  // unanchored estimate otherwise undercounts every request by that
  // overhead — the "meter said 64% but the request was over-window"
  // mismatch).
  if (window <= 0 || tokens <= window) {
    return (
      context: context,
      reliefUsed: reliefUsed,
      retried: false,
      terminal: null,
    );
  }
  if (_reliefAvailable(reliefUsed, config)) {
    try {
      final relieved = await config.overWindowRelief!(context.messages);
      if (isCancelRequested(cancelToken)) {
        // Issue #1085: the relief tokens are linked to the run token —
        // a USER abort mid-relief cancels the compaction and lands
        // here. The run must end aborted, NOT with the guard error:
        // the guard error re-arms the host's auto-continuation funnel,
        // which would silently resume the task the user just stopped.
        return (
          context: context,
          reliefUsed: true,
          retried: false,
          terminal: await abortedTurn(context, config, emit),
        );
      }
      if (relieved != null) {
        // The relieved transcript becomes the loop's live context:
        // the retried request is built from it and every later turn
        // rides it (the tuple return hands it back to the host).
        return (
          context: Context(
            systemPrompt: context.systemPrompt,
            messages: relieved,
            tools: context.tools,
          ),
          reliefUsed: true,
          retried: true,
          terminal: null,
        );
      }
    } catch (_) {
      // A failed relief = no relief; the error below is the answer —
      // unless the failure WAS a cancellation (user abort mid-relief,
      // issue #1085): that must surface as aborted, never as the
      // guard error.
      if (isCancelRequested(cancelToken)) {
        return (
          context: context,
          reliefUsed: true,
          retried: false,
          terminal: await abortedTurn(context, config, emit),
        );
      }
    }
  }
  // gh-241 follow-up #5d (D5 — owner live test round 5): in the
  // soft-window regime the configured window is below what EVERY request
  // carries (fixed overhead + reserve); relief freed nothing; the
  // provider is the real limit — it accepted 108–123 % requests all
  // along. Stopping here ended a read-only turn in `stop=error`, exit 1:
  // an unsent request is worse than a slightly over one. The request
  // goes out as is.
  if (sendAnyway) {
    return (context: context, reliefUsed: true, retried: false, terminal: null);
  }
  return (
    context: context,
    reliefUsed: true,
    retried: false,
    terminal: (
      await finishWithoutStream(
        context,
        emit,
        terminalMessage(
          config.model,
          StopReason.error,
          '$contextWindowExhaustedMarker: the outgoing context is '
          '~$tokens tokens, '
          'the ${config.model.id} effective window is $window. The request '
          'was not sent. Auto-compaction runs next; if it keeps failing, '
          'run /compact or start a fresh session.',
        ),
      ),
      context,
    ),
  );
}

/// [jsonEncode] that never throws (cyclic/unserializable values degrade
/// to a placeholder).
String _safeJsonEncode(Object? value) {
  try {
    return jsonEncode(value);
  } catch (_) {
    return '[unserializable]';
  }
}

/// Bounded plain-text preview of a request message
/// (~[requestPreviewChars] characters).
String _requestPreview(Message message) {
  final text = switch (message) {
    UserMessage(:final content) => textPayloadOf(content),
    AssistantMessage(:final content) => textPayloadOf(content),
    ToolResultMessage(:final content) => textPayloadOf(content),
    _ => '',
  };
  return text.length <= requestPreviewChars
      ? text
      : '${text.substring(0, requestPreviewChars)}…';
}

/// Renames any [ToolCall] id of [message] that already appears in the
/// transcript (or twice within [message] itself) to `<id>_2`, `<id>_3`, ….
/// Ids are opaque to tools and providers echo them back verbatim, so only
/// generation changes. Collisions with ids the context never sees are
/// harmless; collisions inside one context are what break pairing.
AssistantMessage _stampSessionUniqueToolCallIds(
  AssistantMessage message,
  Context context, {
  required bool skipLast,
}) {
  if (!message.content.any((block) => block is ToolCall)) return message;
  final end = context.messages.length - (skipLast ? 1 : 0);
  return stampAgainstUsed(
    message,
    transcriptToolCallIds(context.messages, end),
  );
}

/// Returns [call] unchanged (registered in [used]) when its id is free,
/// otherwise renamed to the first free `<id>_2`, `<id>_3`, … which is then
/// registered too.
ToolCall _freshToolCallId(ToolCall call, Set<String> used) {
  if (!used.contains(call.id)) {
    used.add(call.id);
    return call;
  }
  var k = 2;
  var fresh = '${call.id}_$k';
  while (used.contains(fresh)) {
    k++;
    fresh = '${call.id}_$k';
  }
  used.add(fresh);
  return call.copyWith(id: fresh);
}

/// Whether the host's one-shot over-window relief is still on the table.
bool _reliefAvailable(bool reliefUsed, AgentLoopConfig config) =>
    !reliefUsed && config.overWindowRelief != null;

/// texts and `[image WxH]` markers per content block, in request order.
List<TrajectoryRequestMessageBlock> _requestBlocksOf(Message message) {
  final List<ContentBlock> blocks = switch (message) {
    UserMessage(:final content) =>
      content is String
          ? [TextContent(text: content)]
          : List<ContentBlock>.of(content as List<ContentBlock>),
    AssistantMessage(:final content) => content,
    ToolResultMessage(:final content) => content,
    _ => const <ContentBlock>[],
  };
  return trajectoryRequestBlocks(blocks);
}
