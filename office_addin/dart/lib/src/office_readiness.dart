// OfficeReadinessCoordinator (gh-2653): the consumer tool surface for the
// outlook.* family is gated on a REAL `Office.onReady` — never advertised
// before the host can serve it, never left permanently unusable after a
// failed handshake.
//
// State machine (one coordinator per memoized Office bridge — parent and
// every AgentService.clone() share it through `forApi`):
//
// | pending / retrying | NO Outlook tool registered or advertised; success
// |                    | installs the family, failure enters `unavailable`.
// | ready              | normal on/mutable Outlook toggle.
// | unavailable        | content-free status; explicit Retry starts ONE new
// |                    | bounded attempt (single-flight).
//
// Invariants: zero automatic retries; at most one attempt in flight; the
// 60-second per-attempt ceiling (injectable for tests); generation tokens
// make a late old completion, a double-click, or a disposed coordinator
// inert. This class owns READINESS only — registry installation stays with
// the app shell, which observes `changes`.
library;

import 'dart:async';

import 'office_api.dart';

/// Readiness states of the shared Office bridge (see the library comment).
enum OfficeReadinessState { pending, retrying, ready, unavailable }

/// Content-free status lines for the consumer surfaces (Settings and the
/// agent-facing prompt suffix). Tool names and coded diagnostics only —
/// never keys, mail content, attachment bytes, or arguments.
const officeReadinessPendingNote =
    'Waiting for Office… (mail tools install once Office.onReady fires)';
const officeReadinessUnavailableNote =
    'Office mail unavailable. Check the Office.js CDN/network, then Retry.';

/// Transient note for the gh-2680 `ready-without-registry-install`
/// mismatch: the handshake completed but a consumer's registry install
/// has not landed (yet). Content-free — the family name and the
/// recovering action only; the reconcile path installs in the same
/// session and the note disappears on the next prompt rebuild.
const officeReadinessInstallingNote =
    'Office is ready; the outlook.* mail tools are being installed for '
    'this session…';

final class OfficeReadinessCoordinator {
  // ignore: prefer_initializing_formals — private field, public named param.
  OfficeReadinessCoordinator({
    required OfficeApi api,
    this.attemptCeiling = const Duration(seconds: 60),
    // ignore: prefer_initializing_formals — private field, public named param
  }) : _api = api;

  /// One coordinator per memoized Office bridge: the app shell passes the
  /// SAME api instance to every AgentService (create + clone), so every
  /// consumer observes the same readiness state machine.
  static final Expando<OfficeReadinessCoordinator> _perApi =
      Expando<OfficeReadinessCoordinator>();

  static OfficeReadinessCoordinator forApi(OfficeApi api) =>
      _perApi[api] ??= OfficeReadinessCoordinator(api: api);

  final OfficeApi _api;

  /// Per-attempt ceiling (the production `Office.onReady` race already
  /// bounds itself at 60 s inside the js adapter; this ceiling additionally
  /// bounds every facade implementation, including test fakes).
  final Duration attemptCeiling;

  OfficeReadinessState _state = OfficeReadinessState.pending;
  bool _started = false;
  bool _disposed = false;

  /// Content-free attempts counter (gh-2680 diagnostics): how many bounded
  /// handshake attempts this coordinator has STARTED (the initial `start()`
  /// plus every accepted Retry). Counts only — never arguments, errors, or
  /// mail content — so the Settings/diagnostic surfaces can report "the
  /// stage and how many tries" without leaking anything.
  int _attemptsStarted = 0;

  /// Monotonic attempt token: a completion from an older attempt (or from
  /// before dispose) must never mutate newer state.
  int _generation = 0;

  final _changes = StreamController<OfficeReadinessState>.broadcast();

  OfficeReadinessState get state => _state;

  bool get isReady => _state == OfficeReadinessState.ready;

  /// Content-free count of bounded handshake attempts started so far
  /// (gh-2680 diagnostics). See [_attemptsStarted].
  int get attemptsStarted => _attemptsStarted;

  /// Broadcast of every state transition (pending → ready, pending →
  /// unavailable, unavailable → retrying → ready/unavailable).
  Stream<OfficeReadinessState> get changes => _changes.stream;

  /// Observes the boot handshake (issue #202 keeps it early and
  /// non-blocking — this rides the SAME memoized future the boot started).
  /// Idempotent: the first call wins, later calls are no-ops. Fire the
  /// observation and keep going — callers never await it.
  void start() {
    if (_started || _disposed) return;
    _started = true;
    _runAttempt();
  }

  /// The explicit Retry gesture. Returns false when no new attempt may
  /// start: an attempt already in flight (pending/retrying — single-flight,
  /// at most one in flight), already ready (the family never duplicates),
  /// or the coordinator is disposed.
  bool retry() {
    if (_disposed || !_started) return false;
    if (_state == OfficeReadinessState.pending ||
        _state == OfficeReadinessState.retrying ||
        _state == OfficeReadinessState.ready) {
      return false;
    }
    _transition(OfficeReadinessState.retrying);
    _runAttempt();
    return true;
  }

  /// Stops the coordinator: later completions (even of the in-flight
  /// attempt) never transition it again. Nothing is unregistered — a
  /// disposed service simply never installs.
  void dispose() {
    _disposed = true;
  }

  void _runAttempt() {
    _attemptsStarted++;
    final generation = ++_generation;
    unawaited(_observe(generation));
  }

  Future<void> _observe(int generation) async {
    try {
      await _api.onReady().timeout(attemptCeiling);
    } on Object {
      if (generation != _generation || _disposed) return;
      _transition(OfficeReadinessState.unavailable);
      return;
    }
    if (generation != _generation || _disposed) return;
    _transition(OfficeReadinessState.ready);
  }

  void _transition(OfficeReadinessState next) {
    if (_state == next) return;
    _state = next;
    if (!_changes.isClosed) {
      _changes.add(next);
    }
  }
}
