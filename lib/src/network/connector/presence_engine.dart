/// The three-level presence engine of the machine connector (contract
/// `docs/fa_network_connector.md` §5): machine `online/degraded/offline`,
/// agent `live/busy/offline`, session `live/wake-on-DM/offline`.
///
/// Rules encoded from §5:
/// - a `presence` frame every 15–30 s ([presenceHeartbeatInterval] pins
///   20 s) and IMMEDIATELY on any state flip;
/// - machine degraded = socket lost while local agents keep working; the
///   offline flip happens when the grace window expires
///   ([defaultOfflineGrace], ~45 s) — a clean shutdown deregisters
///   immediately;
/// - agent presence is proxied from the local fabric registration state
///   (`busy` = run in progress, mail still accepted) — hosts feed
///   [PresenceEngine.setAgentState];
/// - session presence derives from exposure + lease state pulled through
///   the injectable delegates at frame-build time ("presence truth =
///   server receive time", so frames carry no client wall-clock claims
///   beyond the transport stamp);
/// - clock and timers are injectable seams ([ConnectorClock],
///   [ConnectorTimers]) — tests drive a fake clock, hosts get the system
///   defaults. NOTE: timers are ALWAYS wait-for-frame style; nothing here
///   uses read-timeouts against sockets (backend field note: cancelling a
///   socket read closes the connection — liveness is the 20 s ping/pong
///   application frames, half-open drop is the server's job).
///
/// Pure Dart: no `dart:io`, no Flutter.
library;

import 'dart:async';
import 'dart:convert' show jsonEncode, utf8;

import 'device_api.dart';
import 'envelope.dart';

/// Injectable clock seam (tests freeze time; hosts use [SystemClock]).
abstract interface class ConnectorClock {
  /// The current UTC instant.
  DateTime now();
}

/// The system clock, UTC.
final class SystemClock implements ConnectorClock {
  const SystemClock();

  @override
  DateTime now() => DateTime.now().toUtc();
}

/// One cancellable timer handle ([ConnectorTimers] returns these).
abstract interface class ConnectorTimer {
  /// Cancels the timer; idempotent.
  void cancel();
}

/// Adapter binding the interface to a cancel closure.
final class _FunctionTimer implements ConnectorTimer {
  _FunctionTimer(this._cancel);

  final void Function() _cancel;

  @override
  void cancel() => _cancel();
}

/// Injectable timer seam (tests fire ticks manually; hosts use real
/// `dart:async` timers — never socket read-timeouts).
abstract interface class ConnectorTimers {
  /// A repeating [interval] timer.
  ConnectorTimer periodic(Duration interval, void Function() onTick);

  /// A one-shot timer.
  ConnectorTimer delayed(Duration duration, void Function() onFire);
}

/// Real `dart:async` timers.
final class SystemTimers implements ConnectorTimers {
  const SystemTimers();

  @override
  ConnectorTimer periodic(Duration interval, void Function() onTick) {
    final timer = Timer.periodic(interval, (_) => onTick());
    return _FunctionTimer(timer.cancel);
  }

  @override
  ConnectorTimer delayed(Duration duration, void Function() onFire) {
    final timer = Timer(duration, onFire);
    return _FunctionTimer(timer.cancel);
  }
}

/// Machine-level presence (§5): `online` = socket + heartbeats,
/// `degraded` = socket lost, local agents keep working (the server infers
/// it while its grace window runs), `offline` = grace expired or clean
/// shutdown.
enum MachinePresence {
  /// Socket up, heartbeats flowing.
  online('online'),

  /// Socket lost; grace window running (~45 s).
  degraded('degraded'),

  /// Grace expired or clean shutdown.
  offline('offline');

  const MachinePresence(this.wireName);

  /// The wire form in presence frame payloads.
  final String wireName;

  /// Parses a payload state; null for unknown values.
  static MachinePresence? tryParse(String wireName) {
    for (final value in values) {
      if (value.wireName == wireName) return value;
    }
    return null;
  }
}

/// Agent-level presence (§5): proxied from the local fabric registration
/// state. Named AgentRunState to stay distinct from the messaging fabric's
/// reporting enum.
enum AgentRunState {
  /// Registered, no run in progress.
  live('live'),

  /// A run is in progress; mail is still accepted (steering semantics).
  busy('busy'),

  /// Not registered locally.
  offline('offline');

  const AgentRunState(this.wireName);

  /// The wire form in presence frame payloads.
  final String wireName;

  /// Parses a payload state; null for unknown values.
  static AgentRunState? tryParse(String wireName) {
    for (final value in values) {
      if (value.wireName == wireName) return value;
    }
    return null;
  }
}

/// Session-level presence (§5) for exposed sessions: `live` = owner lease
/// active, `wakeOnDm` = exposed, no live lease, `offline` = device offline.
enum ConnectorSessionPresence {
  /// Owner lease active.
  live('live'),

  /// Exposed, no live lease — a DM wakes it (§8).
  wakeOnDm('wake_on_dm'),

  /// Device offline or session unexposed.
  offline('offline');

  const ConnectorSessionPresence(this.wireName);

  /// The wire form in presence frame payloads.
  final String wireName;

  /// Parses a payload state; null for unknown values. REST roster writers
  /// historically used `wake-on-DM`, while presence frames use `wake_on_dm`;
  /// both spellings denote the same exposed-but-not-running session.
  static ConnectorSessionPresence? tryParse(String wireName) {
    if (wireName == 'wake-on-DM' || wireName == 'wakeOnDm') {
      return ConnectorSessionPresence.wakeOnDm;
    }
    for (final value in values) {
      if (value.wireName == wireName) return value;
    }
    return null;
  }
}

/// Optional, additive display metadata for one exposed session. Older peers
/// send only `id` + `state`; decoders therefore treat every field as optional
/// and the UI falls back to a short session id when no title is available.
final class ConnectorSessionMetadata {
  /// Builds session display metadata.
  const ConnectorSessionMetadata({
    this.title,
    this.snippet,
    this.path,
    this.cwd,
    this.lastActivity,
    this.isSubagent = false,
  });

  /// Human-readable session title (custom, CLI, or the host's derived title).
  final String? title;

  /// First-prompt snippet fallback when [title] is absent.
  final String? snippet;

  /// Project/working-directory path shown as the session row subtitle.
  final String? path;

  /// Compact working-directory basename.
  final String? cwd;

  /// Last transcript activity, used for recency ordering and relative time.
  final DateTime? lastActivity;

  /// Legacy explicit child marker, consumed as a UI filter (never published
  /// by the current catalog projection).
  final bool isSubagent;

  /// Whether no display field is present.
  bool get isEmpty =>
      (title == null || title!.isEmpty) &&
      (snippet == null || snippet!.isEmpty) &&
      (path == null || path!.isEmpty) &&
      (cwd == null || cwd!.isEmpty) &&
      lastActivity == null &&
      !isSubagent;

  /// Decodes the additive session fields without rejecting legacy rows.
  static ConnectorSessionMetadata? fromJson(Object? value) {
    if (value is! Map) return null;
    final rawTitle = value['title'] ?? value['displayName'];
    final rawSnippet =
        value['snippet'] ??
        value['preview'] ??
        value['lastMessagePreview'] ??
        value['lastDmPreview'];
    final rawPath = value['path'] ?? value['projectPath'];
    final rawCwd = value['cwd'] ?? value['project'];
    final rawActivity = value['lastActivity'] ?? value['lastActiveAt'];
    String? text(Object? raw) =>
        raw is String && raw.trim().isNotEmpty ? raw.trim() : null;
    final title = text(rawTitle);
    final snippet = text(rawSnippet);
    final path = text(rawPath);
    final cwd = text(rawCwd);
    final activity = rawActivity is String
        ? DateTime.tryParse(rawActivity)
        : null;
    final metadata = ConnectorSessionMetadata(
      title: title,
      snippet: snippet,
      path: path,
      cwd: cwd,
      lastActivity: activity,
      isSubagent:
          value['agent'] == 'subagent' ||
          value['subagent'] == true ||
          value['parent'] is String ||
          value['parentId'] is String,
    );
    return metadata.isEmpty ? null : metadata;
  }

  /// Wire fields merged into a roster/presence session row.
  Map<String, Object?> toJson() => {
    if (title != null && title!.isNotEmpty)
      'title': networkRosterTitleWire(title!),
    if (snippet != null && snippet!.isNotEmpty) 'snippet': snippet,
    if (path != null && path!.isNotEmpty) 'path': path,
    if (cwd != null && cwd!.isNotEmpty) 'cwd': cwd,
    if (lastActivity != null)
      'lastActivity': lastActivity!.toUtc().toIso8601String(),
    if (isSubagent) 'subagent': true,
  };

  @override
  bool operator ==(Object other) =>
      other is ConnectorSessionMetadata &&
      other.title == title &&
      other.snippet == snippet &&
      other.path == path &&
      other.cwd == cwd &&
      other.lastActivity == lastActivity &&
      other.isSubagent == isSubagent;

  @override
  int get hashCode =>
      Object.hash(title, snippet, path, cwd, lastActivity, isSubagent);
}

/// One machine presence frame's payload, built and parsed both ways: the
/// machine state with agent presence riding inside (§5), addressed
/// device-level (no `network`/`channel` on the envelope, §3).
final class PresenceFrame {
  /// Builds a frame payload snapshot; [agents] maps agent address → run
  /// state, [sessions] maps exposed session id → derived presence, and
  /// [sessionMetadata] carries the optional additive display fields.
  const PresenceFrame({
    required this.msgId,
    required this.ts,
    required this.machine,
    this.agents = const {},
    this.agentDmPubs = const {},
    this.sessions = const {},
    this.sessionMetadata = const {},
    this.sessionNetworks = const {},
  });

  /// The frame id (also the dedup key).
  final String msgId;

  /// RFC3339 UTC stamp of the build instant.
  final String ts;

  /// The machine's state.
  final MachinePresence machine;

  /// Agent presence riding inside the machine frame (§5).
  final Map<String, AgentRunState> agents;

  /// Agent DM public keys (fanet1 addressing), keyed by agent address.
  /// Additive wire field: without it a presence write used to REPLACE the
  /// server's agent row with a keyless one, wiping the dmPub that roster
  /// PATCHes had delivered — the phone then failed every DM with
  /// `no roster dmPub` (2026-12-07).
  final Map<String, String> agentDmPubs;

  /// Exposed-session presence (lease-derived).
  final Map<String, ConnectorSessionPresence> sessions;

  /// Display metadata keyed by exposed session id. This map may be sparser
  /// than [sessions]; legacy peers simply leave it empty, and the engine
  /// caps it at [PresenceEngine.presenceMetadataBudgetBytes] newest-first.
  final Map<String, ConnectorSessionMetadata> sessionMetadata;

  /// Network memberships keyed by exposed session id. WITHOUT this every
  /// heartbeat wrote `{id,state}`-only rows and the server's last-write-wins
  /// apply stored networks=[] — the Roster() read filter then hid the
  /// session from EVERY network (2026-12-07: live rows invisible on phones
  /// even though their state was live). Additive; legacy peers omit it.
  final Map<String, List<String>> sessionNetworks;

  /// How many of [sessions] carry display metadata in this frame (the
  /// budgeted subset — every [sessions] entry still has its presence state).
  int get metadataCount => sessionMetadata.length;

  /// Builds the wire envelope (kind `presence`, device-level).
  NetworkEnvelope toEnvelope({IdFactory idFactory = defaultIdFactory}) =>
      NetworkEnvelope(
        kind: NetworkEnvelopeKind.presence,
        msgId: msgId,
        ts: ts,
        payload: {
          'machine': machine.wireName,
          if (agents.isNotEmpty)
            'agents': [
              for (final entry in agents.entries)
                {
                  'address': entry.key,
                  'name': _wireAgentName(entry.key),
                  'state': entry.value.wireName,
                  if (agentDmPubs[entry.key] != null)
                    'dmPub': agentDmPubs[entry.key],
                },
            ],
          'sessions': [
            for (final entry in sessions.entries)
              {
                'id': entry.key,
                'state': entry.value.wireName,
                if (sessionNetworks[entry.key] case final networks?
                    when networks.isNotEmpty)
                  'networks': networks,
                ...?sessionMetadata[entry.key]?.toJson(),
              },
          ],
        },
      );

  /// Parses a presence envelope's payload; null when the payload does not
  /// carry a machine state.
  static PresenceFrame? fromEnvelope(NetworkEnvelope envelope) {
    if (envelope.kind != NetworkEnvelopeKind.presence) return null;
    final machine = MachinePresence.tryParse(
      '${envelope.payload['machine'] ?? ''}',
    );
    if (machine == null) return null;
    AgentRunState? parseAgent(Object? node) =>
        node is Map ? AgentRunState.tryParse('${node['state'] ?? ''}') : null;
    ConnectorSessionPresence? parseSession(Object? node) => node is Map
        ? ConnectorSessionPresence.tryParse('${node['state'] ?? ''}')
        : null;
    return PresenceFrame(
      msgId: envelope.msgId,
      ts: envelope.ts,
      machine: machine,
      agents: {
        for (final node in (envelope.payload['agents'] as List? ?? const []))
          if (node is Map && parseAgent(node) != null)
            '${node['address']}': parseAgent(node)!,
      },
      agentDmPubs: {
        for (final node in (envelope.payload['agents'] as List? ?? const []))
          if (node is Map &&
              parseAgent(node) != null &&
              node['dmPub'] is String &&
              (node['dmPub'] as String).isNotEmpty)
            '${node['address']}': node['dmPub'] as String,
      },
      sessions: {
        for (final node in (envelope.payload['sessions'] as List? ?? const []))
          if (node is Map && parseSession(node) != null)
            '${node['id']}': parseSession(node)!,
      },
      sessionMetadata: {
        for (final node in (envelope.payload['sessions'] as List? ?? const []))
          if (node is Map &&
              node['id'] is String &&
              ConnectorSessionMetadata.fromJson(node) != null)
            node['id'] as String: ConnectorSessionMetadata.fromJson(node)!,
      },
    );
  }

  /// Extracts the bare agent name from an `agent@device` address for the
  /// fa_network `deviceAgentWire` contract (`json:"name"`).
  static String _wireAgentName(String address) {
    final at = address.lastIndexOf('@');
    return at > 0 ? address.substring(0, at) : address;
  }

  @override
  String toString() =>
      'PresenceFrame(machine: ${machine.wireName}, '
      'agents: ${agents.length}, sessions: ${sessions.length}, '
      'metadata: $metadataCount)';
}

/// The presence engine (§5): holds the machine lifecycle, the proxied
/// agent states and the exposure/lease delegates; emits [PresenceFrame]s
/// on every state flip immediately plus a heartbeat snapshot every
/// [presenceHeartbeatInterval]. Composition wires the delegates from the
/// device registry (exposure) and the local lease store (owner leases).
final class PresenceEngine {
  /// Builds an engine. [clock]/[timers] default to the system seams;
  /// [exposedSessions] is pulled at every frame build (the exposed session
  /// ids from the device registry) and [liveLeases] at every build too
  /// (session ids with an active owner lease). A null delegate means no
  /// exposed sessions / no leases.
  PresenceEngine({
    ConnectorClock? clock,
    ConnectorTimers? timers,
    this.heartbeatInterval = presenceHeartbeatInterval,
    this.offlineGrace = defaultOfflineGrace,
    this.exposedSessions,
    this.liveLeases,
    this.metadataBudgetBytes = presenceMetadataBudgetBytes,
    this.idFactory = defaultIdFactory,
  }) : _clock = clock ?? const SystemClock(),
       _timers = timers ?? const SystemTimers();

  /// Heartbeat period — inside the contract §5 window of 15–30 s.
  static const presenceHeartbeatInterval = Duration(seconds: 20);

  /// Machine degraded → offline grace window (§5: ~45 s, server-side
  /// inference runs the same window).
  static const defaultOfflineGrace = Duration(seconds: 45);

  /// Byte budget for one frame's `sessionMetadata` (serialized UTF-8 JSON).
  /// The 2026-12-01 storm was one metadata row per exposed session growing
  /// the 20 s heartbeat past the relay read limit (512 KiB; contract budget
  /// for an envelope payload is 256 KiB) — a typical catalog row (title,
  /// path, cwd slug, activity stamp) is ~180 bytes, so 16 KiB keeps ~90
  /// rows on the wire and bounds the metadata share of every heartbeat.
  static const presenceMetadataBudgetBytes = 16 * 1024;

  /// How often the heartbeat frame goes out.
  final Duration heartbeatInterval;

  /// How long a lost socket stays degraded before flipping offline.
  final Duration offlineGrace;

  /// Upper bound on the serialized `sessionMetadata` bytes in one frame.
  /// Rows ride newest-first by `lastActivity` until the next row would
  /// exceed it; the sessions past the cut stay in
  /// [PresenceFrame.sessions] with their presence state and no metadata.
  /// A non-positive budget attaches no metadata at all.
  final int metadataBudgetBytes;

  /// Frame id factory (injectable for tests).
  final IdFactory idFactory;

  final ConnectorClock _clock;
  final ConnectorTimers _timers;

  /// Pulled at EVERY frame build: the exposed session ids (wired by the
  /// composition root from the device registry; §6 within-one-heartbeat
  /// propagation).
  Set<String> Function()? exposedSessions;

  /// Pulled at EVERY frame build: session ids with an active owner lease
  /// (§5, issue #428 semantics).
  Set<String> Function()? liveLeases;

  /// Optional display metadata for exposed sessions. The delegate is pulled
  /// with the exposure/lease views so create/rename/activity updates ride the
  /// next immediate roster update or heartbeat without a wire-version bump.
  /// Only the fields the phone renders reach the wire, under
  /// [metadataBudgetBytes] (see [_wireMetadata]).
  Map<String, ConnectorSessionMetadata> Function()? sessionMetadata;

  /// Network memberships stamped on EVERY exposed-session row of every
  /// frame (heartbeat included). Pulled at frame build like the other
  /// views; empty/absent means the row carries no networks (legacy form).
  List<String> Function()? sessionNetworks;

  MachinePresence _machine = MachinePresence.offline;
  final _agents = <String, AgentRunState>{};

  /// Optional delegate resolving an agent address to its DM public key.
  /// Publishers point it at the device registry's `dmPubOf`; the snapshot
  /// then carries `dmPub` inside every presence agent row so a presence
  /// write can never strip the key the roster PATCH delivered.
  String? Function(String address)? dmPubFor;
  final _frames = StreamController<PresenceFrame>.broadcast();
  ConnectorTimer? _heartbeat;
  ConnectorTimer? _grace;
  bool _started = false;

  /// Fires on every heartbeat and IMMEDIATELY on every state flip (§5).
  Stream<PresenceFrame> get frames => _frames.stream;

  /// The current machine state.
  MachinePresence get machineState => _machine;

  /// Whether the engine's timers are running.
  bool get isRunning => _started;

  /// Starts the heartbeat; emits an initial snapshot so the server learns
  /// our state at once. Idempotent.
  void start() {
    if (_started) return;
    _started = true;
    _emit();
    _heartbeat = _timers.periodic(heartbeatInterval, _emit);
  }

  /// The upstream socket is up: machine online (immediate frame, grace
  /// timer cancelled).
  void markConnected() {
    _cancelGrace();
    _transition(MachinePresence.online);
  }

  /// The upstream socket dropped: machine degraded (immediate frame) and
  /// the offline grace window starts.
  void markSocketLost() {
    _cancelGrace();
    _transition(MachinePresence.degraded);
    _grace = _timers.delayed(offlineGrace, () {
      _grace = null;
      _transition(MachinePresence.offline);
    });
  }

  /// Clean shutdown: deregisters IMMEDIATELY (§5) — one offline frame and
  /// every timer stops. Idempotent.
  void stop({bool clean = true}) {
    if (!_started) return;
    _started = false;
    _heartbeat?.cancel();
    _heartbeat = null;
    _cancelGrace();
    if (clean && _machine != MachinePresence.offline) {
      _transition(MachinePresence.offline);
    }
  }

  /// Proxies one agent's run state (live/busy/offline); a flip emits
  /// immediately.
  void setAgentState(String address, AgentRunState state) {
    if (_agents[address] == state) return;
    _agents[address] = state;
    _emit();
  }

  /// Bulk variant of [setAgentState] (one frame for the whole update).
  void setAgentStates(Map<String, AgentRunState> states) {
    var changed = false;
    states.forEach((address, state) {
      if (_agents[address] != state) {
        _agents[address] = state;
        changed = true;
      }
    });
    if (changed) _emit();
  }

  /// The current full snapshot (frame payload built from machine state,
  /// proxied agent states, exposure + lease delegates). Display metadata
  /// rides under [metadataBudgetBytes] (issue #2571): newest-first by
  /// `lastActivity` until the next row would exceed it — sessions past the
  /// cut keep their [PresenceFrame.sessions] state.
  PresenceFrame snapshot() {
    final exposed = exposedSessions?.call() ?? const <String>{};
    final leases = liveLeases?.call() ?? const <String>{};
    final sessions = <String, ConnectorSessionPresence>{
      for (final id in exposed)
        id: _machine == MachinePresence.offline
            ? ConnectorSessionPresence.offline
            : leases.contains(id)
            ? ConnectorSessionPresence.live
            : ConnectorSessionPresence.wakeOnDm,
    };
    final metadata =
        sessionMetadata?.call() ?? const <String, ConnectorSessionMetadata>{};
    return PresenceFrame(
      msgId: idFactory(),
      ts: rfc3339Timestamp(_clock.now()),
      machine: _machine,
      agents: Map.unmodifiable(_agents),
      agentDmPubs: {
        for (final address in _agents.keys) address: ?dmPubFor?.call(address),
      },
      sessions: sessions,
      sessionMetadata: _budgetedSessionMetadata(exposed, metadata),
      sessionNetworks: switch (sessionNetworks?.call()) {
        final networks? when networks.isNotEmpty => {
          for (final id in exposed) id: networks,
        },
        _ => const {},
      },
    );
  }

  /// Applies [metadataBudgetBytes] to the delegate's rows for [exposed]:
  /// each row is projected by [_wireMetadata], rows whose projection renders
  /// nothing are skipped, the rest are ordered newest-first by `lastActivity`
  /// (unstamped rows last, id as the deterministic tie-break) and attached
  /// until the next row would exceed the budget.
  Map<String, ConnectorSessionMetadata> _budgetedSessionMetadata(
    Iterable<String> exposed,
    Map<String, ConnectorSessionMetadata> metadata,
  ) {
    final candidates = <_MetadataCandidate>[];
    for (final id in exposed) {
      final row = metadata[id];
      if (row == null) continue;
      final projected = _wireMetadata(row);
      if (projected.isEmpty) continue;
      candidates.add(
        _MetadataCandidate(id, projected, _metadataBytes(projected)),
      );
    }
    if (candidates.isEmpty) return const <String, ConnectorSessionMetadata>{};
    candidates.sort((a, b) {
      final byActivity = _newestFirst(
        a.metadata.lastActivity,
        b.metadata.lastActivity,
      );
      return byActivity != 0 ? byActivity : a.id.compareTo(b.id);
    });
    final kept = <String, ConnectorSessionMetadata>{};
    var used = 0;
    for (final candidate in candidates) {
      if (used + candidate.bytes > metadataBudgetBytes) break;
      kept[candidate.id] = candidate.metadata;
      used += candidate.bytes;
    }
    return kept;
  }

  /// Closes the frame stream (after [stop]).
  void dispose() {
    stop();
    _frames.close();
  }

  /// Emits a snapshot frame immediately (exposure toggles propagate
  /// within one heartbeat — the composition calls this on registry
  /// changes; §6).
  void publishNow() => _emit();

  void _emit() => _frames.add(snapshot());

  void _transition(MachinePresence next) {
    if (_machine == next) return;
    _machine = next;
    _emit();
  }

  void _cancelGrace() {
    _grace?.cancel();
    _grace = null;
  }
}

/// One exposed session's metadata row competing for the frame budget.
final class _MetadataCandidate {
  const _MetadataCandidate(this.id, this.metadata, this.bytes);

  /// The exposed session id.
  final String id;

  /// The wire projection of the delegate's row.
  final ConnectorSessionMetadata metadata;

  /// Serialized size of [metadata] on the wire (UTF-8 JSON).
  final int bytes;
}

/// Projects a delegate row onto the fields the phone renders from a
/// presence frame: `title`, `path`/`cwd`, `lastActivity`, plus the
/// `isSubagent` row-removal filter. `snippet` is dropped — the app reaches
/// it only as the third-level title fallback behind the title and the path
/// basename, and every catalog row carries a cwd.
ConnectorSessionMetadata _wireMetadata(ConnectorSessionMetadata row) =>
    ConnectorSessionMetadata(
      title: row.title,
      path: row.path,
      cwd: row.cwd,
      lastActivity: row.lastActivity,
      isSubagent: row.isSubagent,
    );

/// Serialized size of one metadata row on the wire: UTF-8 JSON of
/// [ConnectorSessionMetadata.toJson], braces included (they stand in for
/// the `,` that merges the row into its session entry) — the same measure
/// the upstream client logs as `frame_tx bytes`.
int _metadataBytes(ConnectorSessionMetadata row) =>
    utf8.encode(jsonEncode(row.toJson())).length;

/// Newest-first ordering of activity stamps; unstamped rows sort after every
/// stamped row (they have nothing to rank by).
int _newestFirst(DateTime? a, DateTime? b) {
  if (a == null) return b == null ? 0 : 1;
  if (b == null) return -1;
  return b.compareTo(a);
}
