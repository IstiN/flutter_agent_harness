// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The coalescing rate limiter for `PATCH /api/devices/{deviceId}/roster`
/// — the ONE writer both roster hosts ([NetworkPresenceController] and
/// [MultiSessionConnectorHost]) share (contract
/// `docs/fa_network_connector.md` §5/§9).
///
/// Why it exists (production "eviction storm"): fa_network admits 60
/// roster PATCHes per minute per device, while N CLI processes on one
/// machine used to patch on a bare 500 ms debounce after every reconnect —
/// full-catalog bodies at ~120/min, 500+ HTTP 429s, with no 429 handling
/// anywhere. Rules encoded here:
/// - **budget**: two PATCHes of one device process never start closer than
///   [minInterval] (default [rosterPatchMinInterval], 2 s ⇒ ≤ 30/min, half
///   the server limit). Every page of a large catalog spends a slot.
/// - **coalescing**: [enqueue] merges entries by key (latest wins) behind a
///   [debounce] window, so bursts collapse into one PATCH.
/// - **no-op**: a row whose stable projection (every wire field except the
///   time-based `lastActivity`) matches what the server last accepted is
///   dropped before paging — the full snapshot every (even transient)
///   reconnect queues costs zero PATCHes when the catalog did not change;
///   activity drift rides the presence heartbeats instead.
/// - **throttle**: a 429 / `throttled` answer puts the refused batch back
///   (merged under newer pending changes — never dropped) and waits the
///   server's `Retry-After`, or a jittered exponential backoff
///   ([rosterThrottleBackoff]) when it sent none; a timer retries.
/// - **shutdown**: [close] cancels every timer; [flush] never waits out a
///   throttle cooldown, only the ≤ [minInterval] budget slot.
///
/// Pure Dart: no `dart:io`, no Flutter. Time rides the presence-engine
/// seams ([ConnectorClock]/[ConnectorTimers]) so the budget is unit-tested
/// as numbers on a fake clock.
library;

import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:math' show Random, min;

import '../../session/session_catalog.dart' show sessionCatalogRosterPageSize;
import 'device_api.dart';
import 'dm_trace.dart';
import 'presence_engine.dart'
    show
        ConnectorClock,
        ConnectorTimer,
        ConnectorTimers,
        SystemClock,
        SystemTimers;
import 'rate_backoff.dart';

/// Coalescing window between a change and its flush (the legacy
/// `rosterDebounce`): repeated changes inside it collapse into one PATCH.
const rosterPatchDebounce = Duration(milliseconds: 500);

/// Minimum spacing of two roster PATCHes from ONE device process: 2 s ⇒
/// ≤ 30/min, half of fa_network's 60/min/device limit, so sibling CLI
/// processes on the same enrolled device cannot drain the budget together.
const rosterPatchMinInterval = Duration(seconds: 2);

/// First step of the throttle backoff when a 429 carries no `Retry-After`.
const rosterThrottleBackoffBase = Duration(seconds: 5);

/// Ceiling of the throttle backoff (the server's window is one minute).
const rosterThrottleBackoffCap = Duration(seconds: 60);

/// Backoff after the [streak]-th (1-based) consecutive throttled PATCH:
/// [rosterThrottleBackoffBase] doubling up to [rosterThrottleBackoffCap],
/// with equal jitter.
Duration rosterThrottleBackoff(int streak, double jitterFraction) {
  final step = min((streak < 1 ? 1 : streak) - 1, 16);
  final nominal = Duration(
    milliseconds: rosterThrottleBackoffBase.inMilliseconds * (1 << step),
  );
  return withEqualJitter(
    nominal > rosterThrottleBackoffCap ? rosterThrottleBackoffCap : nominal,
    jitterFraction,
  );
}

/// The cooldown after the [streak]-th consecutive throttled PATCH: the
/// jittered ladder step, or the server's `Retry-After` when it asked for
/// LONGER. A throttle hint is a floor, never a shortcut (the rule of
/// `upstreamRetryDelay`): a zero or sub-ladder hint must not keep the
/// device patching at the full budget cadence under a continuous 429.
Duration rosterThrottleDelay(
  int streak,
  double jitterFraction, {
  Duration? retryAfter,
}) {
  final ladder = rosterThrottleBackoff(streak, jitterFraction);
  if (retryAfter == null || retryAfter <= ladder) return ladder;
  return retryAfter;
}

/// One serialized roster writer: pending agents/sessions by key, the
/// debounce timer, the budget/cooldown bookkeeping and the retry timer.
final class RosterPatchLimiter {
  /// Builds a limiter for one device. [client] null keeps it inert
  /// ([isEnabled] false — embedders without the REST projection).
  RosterPatchLimiter({
    required this.baseUrl,
    required this.deviceId,
    required this.deviceToken,
    this.client,
    this.debounce = rosterPatchDebounce,
    this.minInterval = rosterPatchMinInterval,
    double Function()? jitterFraction,
    ConnectorClock? clock,
    ConnectorTimers? timers,
    this.traceSide,
    this.onLog,
  }) : _jitter = jitterFraction ?? Random().nextDouble,
       _clock = clock ?? const SystemClock(),
       _timers = timers ?? const SystemTimers();

  /// fa_network REST root.
  final String baseUrl;

  /// The enrolled device whose roster is patched.
  final String deviceId;

  /// Device bearer — never logged.
  final String deviceToken;

  /// The roster REST client; null disables the limiter.
  final DeviceEnrollmentClient? client;

  /// Coalescing window for a burst of changes.
  final Duration debounce;

  /// Minimum spacing of two PATCHes (the per-device budget).
  final Duration minInterval;

  /// Soft diagnostics sink (null = drop); never receives secrets.
  final void Function(String message)? onLog;

  /// The `side=` label of the `roster_publish` trace line (the owning
  /// host's; null = `daemon`).
  final String? traceSide;

  final double Function() _jitter;
  final ConnectorClock _clock;
  final ConnectorTimers _timers;

  /// The component's `[dm-trace]` formatter (docs/dm-tracing.md) on the
  /// limiter's own clock.
  late final _trace = DmTrace(now: _clock.now);

  final _pendingAgents = <String, DeviceRosterAgent>{};
  final _pendingSessions = <String, DeviceRosterSession>{};

  /// Stable projections of the rows the server last ACCEPTED, per key —
  /// the no-op filter of `_takePendingPages`. Only a successful PATCH
  /// records here (a refused page stays pending and is compared again).
  final _publishedSessions = <String, String>{};
  final _publishedAgents = <String, String>{};
  final _budgetWaits = <void Function()>[];
  Future<void> _writes = Future<void>.value();
  ConnectorTimer? _debounceTimer;
  ConnectorTimer? _throttleRetryTimer;
  DateTime? _lastPatchAt;
  DateTime? _notBefore;
  int _throttleStreak = 0;
  int _patchCount = 0;
  bool _closed = false;

  /// Whether a roster client is wired (false ⇒ [enqueue] is a no-op).
  bool get isEnabled => client != null;

  /// PATCH requests sent so far, successful or refused (assertion seam).
  int get patchCount => _patchCount;

  /// Entries waiting for the next budget slot (assertion seam).
  int get pendingCount => _pendingAgents.length + _pendingSessions.length;

  /// Whether a refused PATCH put the device in a cooldown.
  bool get inThrottleCooldown =>
      _notBefore != null && _clock.now().isBefore(_notBefore!);

  /// Forgets the locally accepted no-op baseline. Called on every new
  /// upstream connection before the full-snapshot enqueue: the server's
  /// roster projection is in-memory and may have been rebuilt by a deploy
  /// while this process kept its own `_published*` maps. Without this reset
  /// the no-op filter suppresses the very rows the fresh server needs.
  void resetPublishedBaseline() {
    _publishedAgents.clear();
    _publishedSessions.clear();
  }

  /// Merges [agents]/[sessions] into the pending set (latest entry per
  /// agent name / session id wins) and schedules one debounced flush.
  void enqueue({
    List<DeviceRosterAgent> agents = const [],
    List<DeviceRosterSession> sessions = const [],
  }) {
    if (!isEnabled || _closed) return;
    for (final agent in agents) {
      _pendingAgents[agent.name] = agent;
    }
    for (final session in sessions) {
      _pendingSessions[session.id] = session;
    }
    _debounceTimer?.cancel();
    _debounceTimer = _timers.delayed(debounce, () {
      _debounceTimer = null;
      unawaited(flush());
    });
  }

  /// Drains the pending set as soon as the per-device budget allows — the
  /// stop-path/unregister seam: skips the debounce, waits at most one
  /// budget slot (≤ [minInterval]), and never waits out a throttle
  /// cooldown (the armed retry timer owns that). Serialized: at most one
  /// PATCH is in flight per limiter. Never throws.
  Future<void> flush() {
    if (_closed) return Future<void>.value();
    _debounceTimer?.cancel();
    _debounceTimer = null;
    final run = _writes.then((_) => _drain());
    _writes = run;
    return run;
  }

  /// Cancels the debounce, the throttle retry and any budget wait. Pending
  /// changes are dropped (the process is going away). Idempotent.
  void close() {
    if (_closed) return;
    _closed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _throttleRetryTimer?.cancel();
    _throttleRetryTimer = null;
    for (final finish in List.of(_budgetWaits)) {
      finish();
    }
  }

  Future<void> _drain() async {
    final client = this.client;
    if (client == null) return;
    while (!_closed && pendingCount > 0) {
      if (inThrottleCooldown) {
        _armThrottleRetry();
        return;
      }
      await _waitForBudget();
      if (_closed) return;
      final pages = _takePendingPages();
      if (!await _sendPages(client, pages)) return;
    }
  }

  /// Sends every page (one budget slot each); false = stop this drain —
  /// throttled (retry armed) or failed (left pending for the next trigger).
  Future<bool> _sendPages(
    DeviceEnrollmentClient client,
    List<RosterPatchPage> pages,
  ) async {
    for (var i = 0; i < pages.length; i++) {
      if (i > 0) {
        await _waitForBudget();
        if (_closed) {
          _mergeBack(pages, i);
          return false;
        }
      }
      try {
        _lastPatchAt = _clock.now();
        _patchCount++;
        await client.patchRoster(
          baseUrl: baseUrl,
          deviceId: deviceId,
          deviceToken: deviceToken,
          agents: pages[i].agents,
          sessions: pages[i].sessions,
        );
        _rememberPublished(pages[i]);
        _throttleStreak = 0;
        _tracePublish(pages[i]);
      } on Object catch (error) {
        _mergeBack(pages, i);
        return _onPatchRefused(error);
      }
    }
    return true;
  }

  /// The `roster_publish` trace line (`seq` = the PATCH number, the page's
  /// session/agent counts, `fp` = the page's stable-projection
  /// fingerprint, [rosterSnapshotFingerprint]) — one line per PATCH that
  /// the server accepted, so duplicate or reordered rows on the phone line
  /// up with what this device actually published (a repeat `fp` is a
  /// republish of the same rows; `seq` gaps are refused/failed PATCHes;
  /// consecutive `fp`s of ONE multi-page snapshot differ by construction —
  /// each page is a different id slice — which is not roster churn).
  void _tracePublish(RosterPatchPage page) {
    onLog?.call(
      _trace.line(
        DmHop.rosterPublish,
        msgId: '',
        fields: {
          'side': traceSide ?? 'daemon',
          'seq': _patchCount,
          'sessions': page.sessions.length,
          'agents': page.agents.length,
          'fp': rosterSnapshotFingerprint(page.sessions, agents: page.agents),
        },
      ),
    );
  }

  /// A refused PATCH: the refused remainder is already merged back under
  /// newer pending changes; a throttle starts the cooldown + retry, any
  /// other failure is best-effort and waits for the next change.
  bool _onPatchRefused(Object error) {
    if (error is! ConnectorThrottleSignal) {
      onLog?.call('device roster patch failed');
      return false;
    }
    _throttleStreak++;
    final delay = rosterThrottleDelay(
      _throttleStreak,
      _jitter(),
      retryAfter: error.retryAfter,
    );
    _notBefore = _clock.now().add(delay);
    onLog?.call(
      'device roster patch throttled (429); retrying in ${delay.inSeconds} s',
    );
    _armThrottleRetry();
    return false;
  }

  void _armThrottleRetry() {
    if (_closed || _throttleRetryTimer != null) return;
    final remaining = _notBefore?.difference(_clock.now()) ?? Duration.zero;
    _throttleRetryTimer = _timers.delayed(
      remaining < Duration.zero ? Duration.zero : remaining,
      () {
        _throttleRetryTimer = null;
        unawaited(flush());
      },
    );
  }

  /// Resolves when the next PATCH may start: the previous one is at least
  /// [minInterval] old. [close] finishes an open wait at once.
  Future<void> _waitForBudget() {
    final last = _lastPatchAt;
    final wait = last == null
        ? Duration.zero
        : last.add(minInterval).difference(_clock.now());
    if (wait <= Duration.zero) return Future<void>.value();
    final done = Completer<void>();
    ConnectorTimer? timer;
    void finish() {
      timer?.cancel();
      _budgetWaits.remove(finish);
      if (!done.isCompleted) done.complete();
    }

    _budgetWaits.add(finish);
    timer = _timers.delayed(wait, finish);
    return done.future;
  }

  /// Takes the pending set as PATCH pages. Rows whose stable projection
  /// equals the last accepted one are dropped first (the no-op filter: a
  /// `lastActivity`-only change never costs a PATCH); the remaining
  /// sessions then sort by id, so a page's membership depends only on
  /// WHICH rows changed — never on the catalog's recency order, which
  /// reshuffles with every transcript write — before chunking by
  /// [sessionCatalogRosterPageSize]; agents ride the first page. Empty
  /// when nothing is left to send.
  List<RosterPatchPage> _takePendingPages() {
    final agents = <DeviceRosterAgent>[
      for (final agent in _pendingAgents.values)
        if (_publishedAgents[agent.name] != _agentProjection(agent)) agent,
    ];
    final sessions = <DeviceRosterSession>[
      for (final session in _pendingSessions.values)
        if (_publishedSessions[session.id] != _sessionProjection(session))
          session,
    ]..sort((left, right) => left.id.compareTo(right.id));
    final skipped =
        _pendingAgents.length +
        _pendingSessions.length -
        agents.length -
        sessions.length;
    _pendingAgents.clear();
    _pendingSessions.clear();
    if (skipped > 0) {
      onLog?.call(
        'device roster no-op: $skipped unchanged rows not re-patched',
      );
    }
    if (agents.isEmpty && sessions.isEmpty) return const [];
    if (sessions.isEmpty) return [RosterPatchPage(agents, const [])];
    return [
      for (
        var start = 0;
        start < sessions.length;
        start += sessionCatalogRosterPageSize
      )
        RosterPatchPage(
          start == 0 ? agents : const [],
          sessions.sublist(
            start,
            (start + sessionCatalogRosterPageSize).clamp(0, sessions.length),
          ),
        ),
    ];
  }

  /// Records the stable projections of a page the server accepted: the
  /// no-op baseline for those keys until a later row differs from it.
  void _rememberPublished(RosterPatchPage page) {
    for (final agent in page.agents) {
      _publishedAgents[agent.name] = _agentProjection(agent);
    }
    for (final session in page.sessions) {
      _publishedSessions[session.id] = _sessionProjection(session);
    }
  }

  /// Puts the unsent pages [from].. back into the pending set WITHOUT
  /// overriding newer changes enqueued meanwhile (those win).
  void _mergeBack(List<RosterPatchPage> pages, int from) {
    for (final page in pages.skip(from)) {
      for (final agent in page.agents) {
        _pendingAgents.putIfAbsent(agent.name, () => agent);
      }
      for (final session in page.sessions) {
        _pendingSessions.putIfAbsent(session.id, () => session);
      }
    }
  }
}

/// One `PATCH …/roster` request body.
final class RosterPatchPage {
  /// Builds a page.
  const RosterPatchPage(this.agents, this.sessions);

  /// Agent rows of this page.
  final List<DeviceRosterAgent> agents;

  /// Session rows of this page.
  final List<DeviceRosterSession> sessions;
}

/// Short stable fingerprint of a published session-id set (FNV-1a, 32-bit
/// hex, order-insensitive) — compares two id sets without logging the ids
/// themselves.
String rosterFingerprint(Iterable<String> ids) =>
    _fnv1aHex((ids.toList()..sort()).join(','));

/// Stable fingerprint of a PATCH page — the `fp=` of the `roster_publish`
/// trace line: a digest (FNV-1a, 32-bit hex) of the rows' STABLE
/// projection — sessions sorted by id with state/networks/title/snippet/
/// path/cwd, agents sorted by name with state/exposed/dmPub — and
/// EXCLUDES the time-based `lastActivity`. The same page content yields
/// the same `fp` however the catalog was ordered or whenever the rows were
/// last active; a rename, state flip or add/remove yields a new one.
String rosterSnapshotFingerprint(
  Iterable<DeviceRosterSession> sessions, {
  Iterable<DeviceRosterAgent> agents = const [],
}) {
  final sessionLines = [
    for (final session
        in sessions.toList()
          ..sort((left, right) => left.id.compareTo(right.id)))
      's:${_sessionProjection(session)}',
  ];
  final agentLines = [
    for (final agent
        in agents.toList()
          ..sort((left, right) => left.name.compareTo(right.name)))
      'a:${_agentProjection(agent)}',
  ];
  return _fnv1aHex([...sessionLines, ...agentLines].join('\n'));
}

/// The stable projection of a roster session row: its wire JSON minus
/// `lastActivity` — the one field that drifts with every transcript write
/// (the presence heartbeat carries it, so a PATCH for it alone is waste).
String _sessionProjection(DeviceRosterSession session) =>
    jsonEncode(session.toJson()..remove('lastActivity'));

/// The stable projection of a roster agent row (every field is stable).
String _agentProjection(DeviceRosterAgent agent) => jsonEncode(agent.toJson());

/// FNV-1a, 32-bit, lowercase hex, zero-padded to 8 chars.
String _fnv1aHex(String text) {
  var hash = 0x811c9dc5;
  for (final byte in text.codeUnits) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
