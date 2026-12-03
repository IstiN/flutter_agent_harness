/// The upstream device-socket client of the machine connector (contract
/// `docs/fa_network_connector.md` §4): the hello handshake, reconnect
/// backoff, ping/pong liveness and the ack-after-write seam — over an
/// injectable [ConnectorTransport].
///
/// Rules encoded from §4 (plus the fa_network backend phase-A notes):
/// - dial `?ticket=<single-use, 60 s TTL>` minted by the injectable
///   [DeviceTicketProvider] (deviceToken-scoped);
/// - on open the client sends `hello` (deviceId + local roster digest,
///   deviceToken riding the payload) and waits for `hello_ok` referencing
///   the hello's `msgId`; the server then sends the roster snapshot (one
///   frame per user network) and redelivers unacked mail in seq order —
///   the client surfaces all of that on [inbound];
/// - reconnect backoff 1 s → 30 s with jitter ([upstreamBackoff]); resume
///   by the same (deviceId, deviceToken) pair;
/// - `ping`/`pong` every ~20 s ([upstreamPingInterval]) are APPLICATION
///   frames: the client NEVER uses socket read-timeouts to wait for quiet
///   (cancelling a read closes the connection — coder/websocket behavior
///   the backend agent field-tested); half-open drops are the server's job
///   at ~45 s;
/// - a second successful dial under ONE device used to DISPLACE the first
///   socket server-side; since fa_network a0d92b6 the ESTABLISHED socket
///   stays and the DUPLICATE dial is closed with WS status
///   [duplicateDialCloseCode] (the client treats a plain close as before,
///   the 4001 with a floor — see below).
///   The attempt counter therefore resets ONLY after the link stayed up for
///   [upstreamStableWindow] (≥ 30 s): N clients fighting over one device
///   ping-pong, but their reconnects climb the ladder (1 s, 2 s, 4 s … 30 s)
///   instead of dialing once a second each (production eviction storm);
/// - a throttle refusal on the way to the socket — 429 / `throttled` on the
///   ticket mint or on the upgrade itself ([ConnectorThrottleSignal]) —
///   counts as a failed attempt and waits the server's `Retry-After` when
///   it sent one, else the jittered ladder;
/// - a drop the peer closed with [duplicateDialCloseCode] (another socket
///   of this device is alive: the server keeps the ESTABLISHED one and
///   refuses to fight) waits at least [duplicateDialBackoff] — never a
///   fast redial — and the ladder is NOT reset (short-lived link);
///   [duplicateDialConflictStreak] such closes inside
///   [duplicateDialConflictWindow] are a diagnosed device identity conflict
///   ([ConnectorIdentityConflict]: another machine holds this device id) —
///   the retry floor then climbs [identityConflictBackoff] (5 → 60 s) and
///   the diagnosis is logged once per escalation, surfaced on
///   [ConnectorUpstreamClient.identityConflict] for `fa connector status`;
/// - `acknowledge` writes the ack frame only after the caller has written
///   the mailbox (connector's rule); while offline the ack is dropped and
///   the server's redelivery gives the connector another chance.
///
/// Pure Dart: no `dart:io`, no Flutter.
library;

import 'dart:async';
import 'dart:convert' show jsonEncode, utf8;
import 'dart:math' show Random;

import 'dm_trace.dart';
import 'envelope.dart';
import 'presence_engine.dart'
    show
        ConnectorClock,
        ConnectorTimer,
        ConnectorTimers,
        SystemClock,
        SystemTimers;
import 'rate_backoff.dart';

/// One live upstream connection (decoded envelopes both ways).
abstract interface class ConnectorSocket {
  /// Inbound frames. The stream completing (done or error) means the
  /// connection is gone — the client reconnects through its transport.
  /// Consumers MUST NOT gate reads on timeouts.
  Stream<NetworkEnvelope> get frames;

  /// Whether the connection can still carry outbound frames.
  bool get isOpen;

  /// Writes one envelope.
  Future<void> send(NetworkEnvelope envelope);

  /// Closes the connection; idempotent.
  Future<void> close();
}

/// The peer's WebSocket close status, for [ConnectorSocket]s that can see
/// one — the non-breaking seam the duplicate-dial rule reads
/// ([duplicateDialCloseCode]): a socket implements it in addition, the one
/// place that looks is [peerCloseCodeOf], so existing implementers stay as
/// they are. The client reads [closeCode] AFTER the frames stream
/// completed: the IO adapter answers `WebSocket.closeCode`, which
/// `dart:io` assigns when the close frame arrives, before it closes its
/// stream — null when no close frame arrived (abnormal drop) or none was
/// sent (`dart:io` reports 1005 "no status received" for a code-less
/// close frame).
abstract interface class ConnectorCloseInfo {
  /// The WebSocket close status code the peer sent; null when unknown.
  int? get closeCode;

  /// The WebSocket close reason text the peer sent (≤123 bytes by the
  /// WebSocket framing); null when the close frame carried none or no
  /// close frame arrived (an abnormal drop).
  String? get closeReason;
}

/// The peer's close status of [socket] when it can see one (it implements
/// [ConnectorCloseInfo] — the IO socket and its duplex do); null for every
/// other socket. Spelled as an object pattern: Dart does not promote an
/// interface type to an unrelated interface type on `is`, so an `is` check
/// followed by `.closeCode` does not compile.
int? peerCloseCodeOf(Object? socket) => switch (socket) {
  ConnectorCloseInfo(:final closeCode) => closeCode,
  _ => null,
};

/// The peer's close reason of [socket] when it can see one, spelled like
/// [peerCloseCodeOf]; null for every other socket.
String? peerCloseReasonOf(Object? socket) => switch (socket) {
  ConnectorCloseInfo(:final closeReason) => closeReason,
  _ => null,
};

/// Dials the device WS (`GET /ws?ticket=<...>`): the only network operation
/// of the pure core. Implementations throw when the server is unreachable
/// or rejects the upgrade; the client treats any throw as "not connected"
/// and retries with backoff.
abstract interface class ConnectorTransport {
  /// Opens one socket to [url] authorizing with [ticket]; throws when the
  /// endpoint refuses the upgrade (the client retries with backoff).
  Future<ConnectorSocket> dial(Uri url, String ticket);
}

/// Mints a single-use device WS ticket (TTL 60 s) — the injectable stand-in
/// for `POST /api/ws-ticket` authenticated with the deviceToken.
typedef DeviceTicketProvider = Future<String> Function();

/// Link state surfaced for hosts (honest, never a half-state).
enum ConnectorLinkState {
  /// Not connected (initial, after a drop, or after [ConnectorUpstreamClient.stop]).
  disconnected,

  /// A dial is in flight.
  connecting,

  /// Dialed; hello sent, waiting for hello_ok (+ roster snapshot).
  handshaking,

  /// Welcomed by the server; sends deliver live.
  connected,
}

/// Reconnect backoff ladder (contract §4): 1 s doubling, capped at 30 s.
/// The cap also bounds the shift math: a server down for days must not
/// overflow. The actual wait is [upstreamRetryDelay] (jitter).
Duration upstreamBackoff(int attempt) {
  final clamped = attempt < 1 ? 1 : attempt;
  return Duration(seconds: 1 << (clamped - 1) > 30 ? 30 : 1 << (clamped - 1));
}

/// How long a link must stay connected before it counts as STABLE and the
/// attempt counter resets. Longer than the ladder cap's minimum (half of
/// 30 s with equal jitter), so an eviction ping-pong — where every link is
/// displaced well inside this window — can never reset.
const upstreamStableWindow = Duration(seconds: 30);

/// WS close status fa_network sends when a dial duplicates an ESTABLISHED
/// device socket (same deviceId, a0d92b6): the established socket keeps the
/// device, so a client seeing it must not fight for the device.
const duplicateDialCloseCode = 4001;

/// The wait floor after [duplicateDialCloseCode]: another socket of this
/// device is alive, and the server sweeps a zombie one by ping-ghost
/// within ~45 s — a faster redial only burns a ticket (30/min/member).
/// Applied through [upstreamRetryDelay], so the jittered ladder step wins
/// when it is longer (max(ladder, 5 s)).
const duplicateDialBackoff = Duration(seconds: 5);

/// Consecutive [duplicateDialCloseCode] closes, each inside
/// [duplicateDialConflictWindow] of the first, that diagnose a device
/// identity conflict ([ConnectorIdentityConflict]): a relay closing our
/// dial four times in a row within a minute is not sweeping one zombie —
/// another machine holds an enrolled identity for this `deviceId` and
/// keeps its socket (2026-12-03 incident: a cloned
/// `~/.fah/network/device.json` on a second Mac; this machine was silently
/// off the network, redialing every 5 s forever).
const duplicateDialConflictStreak = 4;

/// The window the [duplicateDialConflictStreak] closes must fall in: four
/// 4001s spread over an hour are zombies swept one by one (the relay sweeps
/// a silent one within ~45 s), four inside a minute is one live holder.
const duplicateDialConflictWindow = Duration(seconds: 60);

/// The retry steps while [ConnectorUpstreamClient.identityConflict] is set,
/// indexed by escalation: 5 s at the diagnosing close
/// ([duplicateDialConflictStreak]), then 10, 20, 40 and 60 s from then on.
/// A known cause needs no exponential guess — the daemon keeps checking
/// whether the other machine let go at a pace that burns at most one
/// ws-ticket a minute instead of twelve.
const identityConflictBackoffSteps = <Duration>[
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
  Duration(seconds: 40),
  Duration(seconds: 60),
];

/// The conflict retry step for [streak] consecutive duplicate-dial closes:
/// [identityConflictBackoffSteps] from [duplicateDialConflictStreak] on,
/// capped at the last step; [Duration.zero] below the diagnosis (the plain
/// [duplicateDialBackoff] floor applies).
Duration identityConflictBackoff(int streak) {
  final step = streak - duplicateDialConflictStreak;
  if (step < 0) return Duration.zero;
  final last = identityConflictBackoffSteps.length - 1;
  return identityConflictBackoffSteps[step > last ? last : step];
}

/// A diagnosed device identity conflict — what
/// [ConnectorUpstreamClient.identityConflict] reports once
/// [duplicateDialConflictStreak] consecutive [duplicateDialCloseCode]
/// closes landed inside [duplicateDialConflictWindow]: ANOTHER machine
/// holds an enrolled socket for this [deviceId], the relay keeps the
/// ESTABLISHED one and closes every dial from here. Nothing is wrong on
/// this machine: the daemon stays up and retries on [identityConflictBackoff]
/// until that machine gives the identity up; [summary] says exactly that.
final class ConnectorIdentityConflict {
  /// Builds the diagnosis for the current streak.
  const ConnectorIdentityConflict({
    required this.deviceId,
    required this.streak,
    required this.since,
  });

  /// The device id both machines enrolled as (this client's `deviceId`).
  final String deviceId;

  /// Consecutive duplicate-dial closes counted so far (≥
  /// [duplicateDialConflictStreak]); every further 4001 raises it by one.
  final int streak;

  /// When the streak began — its first 4001, on the client's clock.
  final DateTime since;

  /// The retry step this streak prescribes ([identityConflictBackoff]).
  Duration get backoff => identityConflictBackoff(streak);

  /// Whether this diagnosis moves [backoff] up a step from [previous] (null
  /// = the first diagnosis): the client logs [summary] then and only then —
  /// one line per escalation, never one per dial.
  bool escalatesOver(ConnectorIdentityConflict? previous) =>
      previous == null || backoff > previous.backoff;

  /// The one-line diagnosis and remediation, printed verbatim by
  /// `fa connector status` / `fa network status` and logged once per
  /// escalation: the fix belongs on the machine that must NOT keep this
  /// identity — log out there (its cloned `device.json` stops holding the
  /// socket) and sign in again to enroll under a new identity.
  String get summary =>
      'device identity conflict: another machine holds device $deviceId '
      '($streak consecutive 4001 since ${rfc3339Timestamp(since)}) — on the '
      'machine that must NOT keep this identity run: '
      'fa network logout && fa network login';

  @override
  String toString() => summary;
}

/// The wait before attempt [attempt] of the reconnect loop: the jittered
/// [upstreamBackoff] step, or the server's `Retry-After` when it asked for
/// longer (a throttle hint is a floor, never a shortcut).
Duration upstreamRetryDelay(
  int attempt,
  double jitterFraction, {
  Duration? retryAfter,
  Duration Function(int attempt) backoff = upstreamBackoff,
}) {
  final ladder = withEqualJitter(backoff(attempt), jitterFraction);
  if (retryAfter == null || retryAfter <= ladder) return ladder;
  return retryAfter;
}

/// Thrown by [ConnectorUpstreamClient.send] while the link is not ready —
/// mail belongs in the offline outbox, not in a silently-dropped send.
final class ConnectorOfflineException implements Exception {
  const ConnectorOfflineException(this.message);

  /// Human-readable reason.
  final String message;

  @override
  String toString() => message;
}

/// The upstream client state machine: dial → hello → hello_ok (+ roster) →
/// connected, with 20 s application-level pings and 1 s → 30 s reconnect
/// backoff. Mail routing/dedup/ordering live in the mux and outbox layers.
final class ConnectorUpstreamClient {
  /// Builds a client for [url]. [ticketProvider] mints a fresh single-use
  /// ticket per dial; [deviceId]/[deviceToken] are the resume pair (§4);
  /// [rosterDigest] supplies the local roster digest for the hello (null
  /// allowed — fresh devices). [clock]/[timers] are the presence-engine
  /// seams (tests drive fake timers); [handshakeTimeout] bounds the wait
  /// for hello_ok (a completer timeout, never a socket read timeout).
  ConnectorUpstreamClient({
    required this.url,
    required ConnectorTransport transport,
    required this.ticketProvider,
    required this.deviceId,
    this.deviceToken,
    this.rosterDigest,
    this.backoff = upstreamBackoff,
    this.pingInterval = upstreamPingInterval,
    this.handshakeTimeout = const Duration(seconds: 10),
    this.stableWindow = upstreamStableWindow,
    double Function()? jitterFraction,
    ConnectorClock? clock,
    ConnectorTimers? timers,
    this.idFactory = defaultIdFactory,
    this.dialReason,
    this.traceSide,
    this.onLog,
  }) : _jitterFraction = jitterFraction ?? Random().nextDouble,
       _clock = clock ?? const SystemClock(),
       _timers = timers ?? const SystemTimers() {
    _transport = transport;
  }

  /// Liveness period (contract §4: ~20 s; the server drops half-open
  /// connections that stop answering).
  static const upstreamPingInterval = Duration(seconds: 20);

  /// The dial URL (`ws://host/ws`; the ticket is folded in per dial).
  final Uri url;
  late final ConnectorTransport _transport;
  final DeviceTicketProvider ticketProvider;

  /// Stable device id (§1) — the hello carries it.
  final String deviceId;

  /// Opaque bearer issued at enroll; resume credential (§4). Never logged.
  final String? deviceToken;

  /// Local roster digest provider for the hello payload.
  final String? Function()? rosterDigest;

  /// Reconnect backoff schedule (injectable: tests shrink it).
  final Duration Function(int attempt) backoff;

  /// Liveness ping period.
  final Duration pingInterval;

  /// How long the client waits for hello_ok before dropping the socket.
  final Duration handshakeTimeout;

  /// Uptime after which a link is STABLE: the attempt counter (and with it
  /// the reconnect ladder) resets only then, never on the hello_ok itself.
  final Duration stableWindow;

  /// Jitter source for the reconnect ladder (tests inject a fixed value).
  final double Function() _jitterFraction;

  /// Frame id factory (injectable for tests).
  final IdFactory idFactory;

  /// Why this client dials, as the `upstream_open` trace line's `reason`
  /// (null = the daemon's own link): the one-shot roster read of a CLI
  /// process marks its throwaway link `one_shot_fallback` — a hello+resume
  /// the relay sees from a device whose daemon is stopped.
  final String? dialReason;

  /// The `side=` label of every `[dm-trace]` line this client emits
  /// (docs/dm-tracing.md): the daemon host sets it once, the CLI session's
  /// own presence passes `cli`, the app `app`. Null = `daemon`, the SDK's
  /// primary embedder.
  final String? traceSide;

  /// Soft diagnostics sink (null = drop).
  void Function(String message)? onLog;

  final ConnectorClock _clock;
  final ConnectorTimers _timers;

  ConnectorLinkState _state = ConnectorLinkState.disconnected;
  final _stateChanges = StreamController<ConnectorLinkState>.broadcast();
  final _inbound = StreamController<NetworkEnvelope>.broadcast();
  StreamSubscription<NetworkEnvelope>? _framesSubscription;
  ConnectorSocket? _socket;
  ConnectorTimer? _pingTimer;
  ConnectorTimer? _reconnectTimer;
  ConnectorTimer? _handshakeTimer;
  ConnectorTimer? _stableTimer;
  Completer<NetworkEnvelope>? _helloWait;
  bool _running = false;
  int _attempt = 0;

  /// Consecutive [duplicateDialCloseCode] closes of the running streak; the
  /// first one's instant on [_clock] bounds [duplicateDialConflictWindow].
  int _duplicateDialStreak = 0;
  DateTime? _duplicateDialFirstSeenAt;

  /// Set once the streak reached [duplicateDialConflictStreak] inside the
  /// window; null before, and again after any hello_ok or non-4001 close.
  ConnectorIdentityConflict? _identityConflict;

  /// One `upstream_close` trace per link: onError→onDone both report
  /// the same drop, the second report must not double-log it.
  bool _closeTracedForLink = false;
  int _dialGeneration = 0;
  NetworkEnvelope? _lastRoster;

  /// The `[dm-trace]` formatter (docs/dm-tracing.md) on the client's own
  /// clock, so link ages and ack RTTs ride the same (fake-able) time seam
  /// as the backoff ladder.
  late final _trace = DmTrace(now: _clock.now);
  DateTime? _startedAt;
  DateTime? _connectedAt;
  DateTime? _lostAt;
  Duration? _lastRetryDelay;

  /// Mail `msgId` → when its frame went out on the socket (the `ack_rx`
  /// RTT reference). Bounded: a link-long history is all an ack needs.
  final _sentAt = <String, DateTime>{};
  static const _sentAtWindow = 256;

  /// Serialized size of the hello the current dial sent (the relay's
  /// read-limit post-mortem: `upstream_open helloBytes`).
  int? _lastHelloBytes;

  /// Presence frames sent on the current link — only the first is traced
  /// (`frame_tx kind=presence`): the heartbeat repeats the same size every
  /// 20 s, and the connect-time frame is the one that lands within the
  /// relay's post-dial window.
  int _linkPresenceFrames = 0;

  /// Set when the frames stream ended WHILE the hello was in flight — the
  /// peer (or the network) dropped the handshake; read by the handshake
  /// failure path to attribute `upstream_close who=`.
  bool _handshakeDroppedByPeer = false;

  /// The current link state.
  ConnectorLinkState get state => _state;

  /// Fires on every link-state transition.
  Stream<ConnectorLinkState> get stateChanges => _stateChanges.stream;

  /// True when the handshake completed — sends deliver live.
  bool get isReady => _state == ConnectorLinkState.connected;

  /// Consecutive connect cycles that never reached a stable link — the
  /// reconnect ladder index (test seam); resets after [stableWindow] uptime.
  int get attempts => _attempt;

  /// Consecutive [duplicateDialCloseCode] closes of the current streak
  /// (test seam; 0 after a hello_ok, any non-4001 close or a fresh
  /// [start]) — the raw counter behind [identityConflict].
  int get duplicateDialStreak => _duplicateDialStreak;

  /// The diagnosed identity conflict ([ConnectorIdentityConflict]) while
  /// [duplicateDialStreak] consecutive 4001s landed inside
  /// [duplicateDialConflictWindow]; null while the duplicate dials are
  /// still indistinguishable from a swept zombie. While set, the retry
  /// floor is [identityConflictBackoff] and the daemon's healthz says
  /// `link=conflict`; any hello_ok or non-4001 close clears it.
  ConnectorIdentityConflict? get identityConflict => _identityConflict;

  /// Every inbound frame — hello_ok, roster snapshots/patches, mail,
  /// presence, ack, wake_hint, pong — in arrival order. Control frames
  /// (hello_ok, ping) are handled internally AND surfaced here.
  Stream<NetworkEnvelope> get inbound => _inbound.stream;

  /// The most recent roster snapshot frame, or null before one arrives.
  NetworkEnvelope? get lastRoster => _lastRoster;

  /// Starts the connect loop. Idempotent.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    // A fresh start is a new link history: stop/start must not inherit the
    // old ladder position.
    _attempt = 0;
    _lastRetryDelay = null;
    _startedAt = _clock.now();
    _lostAt = null;
    _clearDuplicateDialStreak();
    _dial();
  }

  /// Clean stop: closes the socket, cancels every timer, disconnects. The
  /// server deregisters the machine immediately on a clean close (§5).
  /// Idempotent.
  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _dialGeneration++;
    _closeTracedForLink = false;
    _cancelTimers();
    _helloWait = null;
    if (_connectedAt != null) {
      _traceClose(who: 'client', reason: 'stop', closeCode: null);
    }
    await _teardownSocket();
    _transition(ConnectorLinkState.disconnected);
  }

  /// Writes [envelope] to the live socket. Throws
  /// [ConnectorOfflineException] when the link is not ready — callers
  /// (the composition root) queue mail in the offline outbox instead.
  Future<void> send(NetworkEnvelope envelope) async {
    final socket = _socket;
    if (!isReady || socket == null || !socket.isOpen) {
      throw ConnectorOfflineException(
        'upstream not ready (${_state.wireLabel}): '
        'queue in the offline outbox instead of sending',
      );
    }
    await socket.send(envelope);
    _traceFrameTx(envelope);
  }

  /// Writes the ack frame for a DELIVERED inbound mail frame (refId =
  /// [msgId]) — the connector calls this only after the local sink write
  /// (§3 ack-after-write). While offline the ack is dropped: the server
  /// redelivers the mail after resume and the connector acks then.
  void acknowledge(String msgId) {
    if (!isReady) {
      onLog?.call('ack deferred while offline (server will redeliver): $msgId');
      return;
    }
    unawaited(
      send(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.ack,
          msgId: idFactory(),
          refId: msgId,
          ts: rfc3339Timestamp(_clock.now()),
        ),
      ).catchError((Object error) {
        onLog?.call('ack write failed (server will redeliver): $msgId');
      }),
    );
  }

  /// Closes the inbound/state streams (after [stop]).
  void dispose() {
    _stateChanges.close();
    _inbound.close();
  }

  void _dial() {
    if (!_running) return;
    _dialGeneration++;
    _closeTracedForLink = false;
    final generation = _dialGeneration;
    _transition(ConnectorLinkState.connecting);
    unawaited(() async {
      String ticket;
      try {
        ticket = await ticketProvider();
      } on Object catch (error) {
        onLog?.call('ticket provider failed${_throttleLabel(error)}: $error');
        _retry(generation, retryAfter: _retryAfterOf(error));
        return;
      }
      ConnectorSocket socket;
      try {
        socket = await _transport.dial(
          url.replace(
            queryParameters: {...url.queryParameters, 'ticket': ticket},
          ),
          ticket,
        );
      } on Object catch (error) {
        onLog?.call('dial failed${_throttleLabel(error)}: $error');
        _retry(generation, retryAfter: _retryAfterOf(error));
        return;
      }
      if (!_running || generation != _dialGeneration) {
        await socket.close();
        return;
      }
      _socket = socket;
      _framesSubscription = socket.frames.listen(
        _onFrame,
        onDone: () => _onSocketGone(generation, 'socket closed'),
        onError: (Object error) => _onSocketGone(generation, '$error'),
      );
      final hello = _buildHello();
      _lastHelloBytes = _wireBytes(hello);
      try {
        await _runHandshake(socket, hello, generation);
      } on Object {
        return;
      }
      _helloWait = null;
      _handshakeTimer?.cancel();
      _handshakeTimer = null;
      // A welcome proves this machine holds the device: the duplicate-dial
      // streak (and any diagnosed conflict) belongs to the previous link.
      _clearDuplicateDialStreak();
      // NOT `_attempt = 0` here: a welcome says nothing about the link
      // surviving — the stable-window timer below owns the reset.
      _armStableWindow(generation);
      _pingTimer = _timers.periodic(pingInterval, () {
        final live = _socket;
        if (live == null || !isReady) return;
        unawaited(
          live
              .send(
                NetworkEnvelope(
                  kind: NetworkEnvelopeKind.ping,
                  msgId: idFactory(),
                  ts: rfc3339Timestamp(_clock.now()),
                ),
              )
              .catchError((Object error) {
                onLog?.call('ping write failed: $error');
              }),
        );
      });
      _transition(ConnectorLinkState.connected);
      _traceOpen();
    }());
  }

  /// The `upstream_open` trace line: `attempt` is the ladder index,
  /// `afterMs` the time since the last loss (or start), `backoffMs` the
  /// retry delay that led here — the open half of the link timeline; failed
  /// dials keep their existing diagnostics. `reason` is the constructor's
  /// [dialReason] (e.g. `one_shot_fallback` for a roster read's throwaway
  /// link).
  void _traceOpen() {
    _connectedAt = _clock.now();
    final since = _lostAt ?? _startedAt;
    _traceLine(
      DmHop.upstreamOpen,
      fields: {
        'attempt': _attempt,
        'afterMs': since == null
            ? null
            : _clock.now().difference(since).inMilliseconds,
        'backoffMs': _lastRetryDelay?.inMilliseconds,
        'helloBytes': _lastHelloBytes,
        if (dialReason != null) 'reason': dialReason,
      },
    );
  }

  /// The `upstream_close` trace line (`code`, `reason`, `who`, and the
  /// link's `durationMs`) — the close half; [who] names the side that tore
  /// the link down (`server`: the peer or the network; `client`: our own
  /// stop or handshake give-up). [closeCode]/[closeReason] are the peer's
  /// WebSocket close pair when a close frame arrived.
  void _traceClose({
    required String who,
    required String reason,
    int? closeCode,
    String? closeReason,
  }) {
    if (_closeTracedForLink) return;
    _closeTracedForLink = true;
    final durationMs = _trace.ageMs(_connectedAt);
    _connectedAt = null;
    _lostAt = _clock.now();
    _linkPresenceFrames = 0;
    _traceLine(
      DmHop.upstreamClose,
      fields: {
        'who': who,
        'code': closeCode,
        // The peer's close reason text when its close frame carried one;
        // otherwise our own classification of the drop.
        'reason': closeReason ?? reason,
        'durationMs': durationMs,
      },
    );
  }

  /// `frame_tx` — the socket accepted the frame: `bytes` is the JSON wire
  /// size (the relay's read-limit post-mortem) and `linkAgeMs` how old the
  /// link was. Traced for the DM-bearing kinds (mail; the ack with the
  /// delivered id as `ref`), every hello (`kind=hello`, the dial-time
  /// frame the relay measures), and the FIRST presence frame of a link
  /// (`sessions` = its exposed-session count; the heartbeat repeats it).
  /// Mail ids are remembered for the `ack_rx` RTT.
  void _traceFrameTx(NetworkEnvelope envelope) {
    final kind = envelope.kind;
    final isMail = kind == NetworkEnvelopeKind.mail;
    final isAck = kind == NetworkEnvelopeKind.ack;
    final isHello = kind == NetworkEnvelopeKind.hello;
    final isFirstPresence =
        kind == NetworkEnvelopeKind.presence && _linkPresenceFrames++ == 0;
    if (!isMail && !isAck && !isHello && !isFirstPresence) return;
    if (isMail) {
      final msgId = envelope.msgId;
      _sentAt[msgId] = _clock.now();
      if (_sentAt.length > _sentAtWindow) _sentAt.remove(_sentAt.keys.first);
    }
    final sessions = envelope.payload['sessions'];
    _traceLine(
      DmHop.frameTx,
      msgId: envelope.msgId,
      fields: {
        'kind': kind.wireName,
        'bytes': _wireBytes(envelope),
        'linkAgeMs': _trace.ageMs(_connectedAt),
        if (isAck) 'ref': envelope.refId,
        if (sessions is List) 'sessions': sessions.length,
      },
    );
  }

  /// Serialized JSON wire size of [envelope] — what the IO adapter writes
  /// (`jsonEncode(envelope.toJson())` as UTF-8).
  static int _wireBytes(NetworkEnvelope envelope) =>
      utf8.encode(jsonEncode(envelope.toJson())).length;

  /// `ack_rx` — the relay's ack of a frame WE sent (refId = our msgId):
  /// `rttMs` since that frame's `frame_tx`. The contract today defines
  /// acks connector→server only; this stays silent until the relay sends
  /// them (docs/dm-tracing.md §Server side).
  void _traceAckRx(NetworkEnvelope envelope) {
    final refId = envelope.refId;
    if (refId == null) return;
    final sentAt = _sentAt.remove(refId);
    _traceLine(
      DmHop.ackRx,
      msgId: refId,
      fields: {
        'rttMs': sentAt == null
            ? null
            : _clock.now().difference(sentAt).inMilliseconds,
      },
    );
  }

  /// Every line of this client carries `side=<traceSide>` (docs/dm-tracing.md
  /// joins the three logs on it).
  void _traceLine(
    DmHop hop, {
    String msgId = '',
    Map<String, Object?> fields = const {},
  }) {
    onLog?.call(
      _trace.line(
        hop,
        msgId: msgId,
        fields: {'side': traceSide ?? 'daemon', ...fields},
      ),
    );
  }

  /// Builds the §4 hello envelope (deviceId + optional deviceToken +
  /// roster digest).
  NetworkEnvelope _buildHello() => NetworkEnvelope(
    kind: NetworkEnvelopeKind.hello,
    msgId: idFactory(),
    ts: rfc3339Timestamp(_clock.now()),
    payload: {
      'deviceId': deviceId,
      if (deviceToken != null) 'deviceToken': deviceToken,
      if (rosterDigest?.call() != null) 'rosterDigest': rosterDigest!(),
    },
  );

  /// Runs the hello → hello_ok handshake for [socket]; throws (and
  /// tears down + schedules a retry) on timeout, write failure, or a
  /// reply that is not hello_ok for our msgId.
  Future<void> _runHandshake(
    ConnectorSocket socket,
    NetworkEnvelope hello,
    int generation,
  ) async {
    _transition(ConnectorLinkState.handshaking);
    _helloWait = Completer<NetworkEnvelope>();
    _handshakeTimer = _timers.delayed(handshakeTimeout, () {
      final wait = _helloWait;
      if (wait != null && !wait.isCompleted) {
        wait.completeError(
          TimeoutException('no hello_ok within $handshakeTimeout'),
        );
      }
    });
    try {
      await socket.send(hello);
      _traceFrameTx(hello);
      final reply = await _helloWait!.future;
      if (reply.kind != NetworkEnvelopeKind.helloOk ||
          reply.refId != hello.msgId) {
        throw StateError(
          'unexpected handshake reply: ${reply.kind.wireName} '
          'refId=${reply.refId}',
        );
      }
    } on Object catch (error) {
      onLog?.call('handshake failed: $error');
      final retryAfter = _duplicateDialRetryAfter(socket);
      // The peer ended the stream under our hello (the relay's read-limit
      // kill lands here): who=server, not our own give-up.
      final droppedByPeer = _handshakeDroppedByPeer;
      _handshakeDroppedByPeer = false;
      _traceClose(
        who: droppedByPeer ? 'server' : 'client',
        reason: droppedByPeer ? 'handshake_dropped' : 'handshake_failed',
        closeCode: peerCloseCodeOf(socket),
        closeReason: peerCloseReasonOf(socket),
      );
      await _teardownSocket();
      _retry(generation, retryAfter: retryAfter);
      rethrow;
    }
  }

  void _onFrame(NetworkEnvelope envelope) {
    switch (envelope.kind) {
      case NetworkEnvelopeKind.ack:
        _traceAckRx(envelope);
      case NetworkEnvelopeKind.helloOk:
        final wait = _helloWait;
        if (wait != null && !wait.isCompleted) wait.complete(envelope);
      case NetworkEnvelopeKind.ping:
        // Application-level liveness: answer immediately, no read timeouts.
        if (_socket != null) {
          unawaited(
            _socket!
                .send(
                  NetworkEnvelope(
                    kind: NetworkEnvelopeKind.pong,
                    msgId: idFactory(),
                    refId: envelope.msgId,
                    ts: rfc3339Timestamp(_clock.now()),
                  ),
                )
                .catchError((Object error) {
                  onLog?.call('pong write failed: $error');
                }),
          );
        }
      case NetworkEnvelopeKind.roster:
        _lastRoster = envelope;
      default:
        break;
    }
    _inbound.add(envelope);
  }

  void _onSocketGone(int generation, String reason) {
    final wasHandshaking = _helloWait != null;
    if (wasHandshaking) {
      _handshakeDroppedByPeer = true;
      final wait = _helloWait;
      if (wait != null && !wait.isCompleted) {
        wait.completeError(StateError(reason));
      }
      return; // the handshake failure path tears down + retries
    }
    if (generation != _dialGeneration) return;
    onLog?.call('link lost: $reason');
    final closeCode = peerCloseCodeOf(_socket);
    _traceClose(
      who: 'server',
      reason: reason == 'socket closed' ? 'socket_closed' : 'socket_error',
      closeCode: closeCode,
      closeReason: peerCloseReasonOf(_socket),
    );
    final retryAfter = _duplicateDialRetryAfter(_socket);
    unawaited(_teardownSocket());
    _retry(generation, retryAfter: retryAfter);
  }

  /// Arms the stable-window reset: once this link has been `connected`
  /// for [stableWindow] it outlived any eviction ping-pong, so the next
  /// drop starts over from the bottom of the ladder.
  void _armStableWindow(int generation) {
    _stableTimer?.cancel();
    if (stableWindow <= Duration.zero) {
      _attempt = 0;
      return;
    }
    _stableTimer = _timers.delayed(stableWindow, () {
      _stableTimer = null;
      if (_running && generation == _dialGeneration && isReady) _attempt = 0;
    });
  }

  /// The server's `Retry-After` when [error] is a throttle refusal
  /// (429 / `throttled` on the ticket mint or the upgrade); null otherwise.
  static Duration? _retryAfterOf(Object error) =>
      error is ConnectorThrottleSignal ? error.retryAfter : null;

  /// The retry floor for a drop the peer closed with
  /// [duplicateDialCloseCode] — [duplicateDialBackoff] while the closes
  /// could still be a zombie being swept, [identityConflictBackoff] once
  /// the streak diagnosed [ConnectorIdentityConflict] ([_noteDuplicateDial]
  /// advances and logs it); null for every other close, which ends the
  /// streak (a plain drop, an abnormal one, a handshake give-up). Read
  /// after the frames stream completed and BEFORE the teardown drops the
  /// socket: the IO adapter's code is set by then (`dart:io` assigns
  /// `WebSocket.closeCode` before it closes its stream).
  Duration? _duplicateDialRetryAfter(ConnectorSocket? socket) {
    if (peerCloseCodeOf(socket) != duplicateDialCloseCode) {
      _clearDuplicateDialStreak();
      return null;
    }
    return _noteDuplicateDial();
  }

  /// Counts one [duplicateDialCloseCode] close (on [_clock]) and returns
  /// the retry floor. Below [duplicateDialConflictStreak] each close logs
  /// the per-dial duplicate line (the diagnostic that tells a duplicate
  /// device apart from an outage); from the diagnosis on, ONE line per
  /// escalation ([ConnectorIdentityConflict.summary]) — the per-dial line
  /// would repeat the same instruction every dial. The window applies only
  /// while diagnosing: a close that lands more than
  /// [duplicateDialConflictWindow] after the streak's first starts a new
  /// streak, but once the conflict is diagnosed every further 4001 counts.
  Duration _noteDuplicateDial() {
    final now = _clock.now();
    final firstSeen = _duplicateDialFirstSeenAt;
    if (firstSeen == null ||
        (_identityConflict == null &&
            now.difference(firstSeen) > duplicateDialConflictWindow)) {
      _duplicateDialStreak = 0;
      _duplicateDialFirstSeenAt = now;
    }
    _duplicateDialStreak++;
    if (_duplicateDialStreak < duplicateDialConflictStreak) {
      onLog?.call(
        'duplicate device connection ($duplicateDialCloseCode): the '
        'established socket keeps the device; retry in '
        '≥${duplicateDialBackoff.inSeconds} s',
      );
      return duplicateDialBackoff;
    }
    final previous = _identityConflict;
    final conflict = ConnectorIdentityConflict(
      deviceId: deviceId,
      streak: _duplicateDialStreak,
      since: _duplicateDialFirstSeenAt!,
    );
    _identityConflict = conflict;
    if (conflict.escalatesOver(previous)) onLog?.call(conflict.summary);
    return conflict.backoff;
  }

  /// Ends the duplicate-dial streak: a hello_ok (we hold the device) or a
  /// non-4001 close (the relay is not refusing us) proves no other machine
  /// is holding the identity; the next 4001 starts counting from zero.
  void _clearDuplicateDialStreak() {
    _duplicateDialStreak = 0;
    _duplicateDialFirstSeenAt = null;
    _identityConflict = null;
  }

  /// `' (throttled)'` for a throttle refusal — the diagnostic that tells an
  /// eviction storm apart from a server outage in the daemon log.
  static String _throttleLabel(Object error) =>
      error is ConnectorThrottleSignal ? ' (throttled)' : '';

  Future<void> _teardownSocket() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
    await _framesSubscription?.cancel();
    _framesSubscription = null;
    final socket = _socket;
    _socket = null;
    await socket?.close();
  }

  void _retry(int generation, {Duration? retryAfter}) {
    _attempt++;
    _transition(ConnectorLinkState.disconnected);
    if (!_running) return;
    _reconnectTimer?.cancel();
    final delay = upstreamRetryDelay(
      _attempt,
      _jitterFraction(),
      retryAfter: retryAfter,
      backoff: backoff,
    );
    _lastRetryDelay = delay;
    _reconnectTimer = _timers.delayed(delay, () {
      _reconnectTimer = null;
      if (_running && generation == _dialGeneration) _dial();
    });
  }

  void _cancelTimers() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
  }

  void _transition(ConnectorLinkState next) {
    if (_state == next) return;
    _state = next;
    _stateChanges.add(next);
  }
}

extension on ConnectorLinkState {
  String get wireLabel => switch (this) {
    ConnectorLinkState.disconnected => 'disconnected',
    ConnectorLinkState.connecting => 'connecting',
    ConnectorLinkState.handshaking => 'handshaking',
    ConnectorLinkState.connected => 'connected',
  };
}
