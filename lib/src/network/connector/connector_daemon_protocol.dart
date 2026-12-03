// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Pure-Dart shared-connector wire protocol and state-file schema for the
/// single-per-machine Machine Connector daemon (`docs/fa_network_connector.md`
/// §3 / §10: one upstream WS per device multiplexing every local CLI session
/// and desktop app process over loopback).
///
/// Transport (`dart:io` HttpServer / WebSocket / pid probe) lives in
/// `lib/src/network/connector/connector_daemon_io.dart` (exported via
/// `lib/io.dart`). This file stays 100% pure Dart.
library;

import 'dart:convert';

import 'envelope.dart';
import 'upstream_client.dart'
    show ConnectorIdentityConflict, ConnectorLinkState;

/// Persisted discovery descriptor written to `~/.fah/network/connector.json`
/// (mode 0600) by the running Machine Connector daemon so any local `fa` CLI
/// or desktop app process can attach instead of opening a competing upstream
/// WebSocket for the same `deviceId`.
final class ConnectorDaemonState {
  const ConnectorDaemonState({
    required this.pid,
    required this.port,
    required this.token,
    required this.deviceId,
    required this.baseUrl,
    this.link,
    this.conflict,
  });

  /// OS process id of the running connector daemon.
  final int pid;

  /// Loopback TCP port bound on `127.0.0.1`.
  final int port;

  /// Per-launch ephemeral bearer token authenticating local clients.
  final String token;

  /// Enrolled `deviceId` served by this daemon.
  final String deviceId;

  /// Relay base URL this daemon is connected to (e.g. `https://network.fa1.dev`).
  final String baseUrl;

  /// Optional link diagnosis (`up` / `down` / `conflict` — the live value
  /// is the daemon's `/healthz`, [ConnectorDaemonHealth.link]); null in
  /// files written before the field existed.
  final ConnectorDaemonLink? link;

  /// Optional [ConnectorIdentityConflict.summary] sentence when [link] is
  /// [ConnectorDaemonLink.conflict]; null otherwise.
  final String? conflict;

  /// Loopback WebSocket URI for local clients.
  Uri get wsUri => Uri.parse('ws://127.0.0.1:$port/ws');

  /// Loopback healthz URI.
  Uri get healthzUri => Uri.parse('http://127.0.0.1:$port/healthz');

  Map<String, Object?> toJson() => {
    'pid': pid,
    'port': port,
    'token': token,
    'deviceId': deviceId,
    'baseUrl': baseUrl,
    'link': ?link?.wireLabel,
    'conflict': ?conflict,
  };

  /// Parses a persisted state JSON object; returns null on malformed input.
  static ConnectorDaemonState? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final pid = _positiveInt(raw['pid']);
    final port = _validPort(raw['port']);
    final token = _nonEmptyString(raw['token']);
    final deviceId = _nonEmptyString(raw['deviceId']);
    final baseUrl = _nonEmptyString(raw['baseUrl']);
    if (pid == null ||
        port == null ||
        token == null ||
        deviceId == null ||
        baseUrl == null) {
      return null;
    }
    return ConnectorDaemonState(
      pid: pid,
      port: port,
      token: token,
      deviceId: deviceId,
      baseUrl: baseUrl,
      link: ConnectorDaemonLink.tryParse(raw['link']),
      conflict: _nonEmptyString(raw['conflict']),
    );
  }

  static int? _positiveInt(Object? value) =>
      value is int && value > 0 ? value : null;

  static int? _validPort(Object? value) =>
      value is int && value > 0 && value <= 65535 ? value : null;

  static String? _nonEmptyString(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}

/// The daemon's upstream link as its `/healthz` reports it — the one-word
/// answer to "is this machine on the network?" that `fa connector status`
/// and `fa network status` print.
enum ConnectorDaemonLink {
  /// The upstream handshake completed: this device's sends deliver live.
  up('up'),

  /// Not connected (dialing, or waiting out the backoff) with no diagnosis.
  down('down'),

  /// Another machine holds this device id ([ConnectorDaemonHealth.conflict]
  /// says which and what to do); the daemon stays up, paced on
  /// [identityConflictBackoff] — it is running, just not on the network.
  conflict('conflict');

  /// Creates the link state with its persisted wire label.
  const ConnectorDaemonLink(this.value);

  /// The wire label (`up` / `down` / `conflict`) — a declared field, never
  /// the identifier's `.name` (a rename must not change what is persisted).
  final String value;

  /// The wire label (compat alias of [value]).
  String get wireLabel => value;

  /// Parses a wire label; null for anything else, including the absent
  /// field of a daemon that predates it.
  static ConnectorDaemonLink? tryParse(Object? value) => switch (value) {
    'up' => up,
    'down' => down,
    'conflict' => conflict,
    _ => null,
  };

  @override
  String toString() => 'ConnectorDaemonLink.$value';
}

/// The `/healthz` payload of a running Machine Connector daemon — what
/// [ConnectorDaemonServer.health] builds on the daemon side and
/// `readConnectorDaemonHealth` parses on the CLI side (pure model).
/// `link`/`conflict` are optional: payloads from daemons that predate the
/// diagnosis parse with both null.
final class ConnectorDaemonHealth {
  /// Builds the payload.
  const ConnectorDaemonHealth({
    required this.pid,
    required this.deviceId,
    required this.phase,
    this.ok = true,
    this.port,
    this.sessions = 0,
    this.link,
    this.conflict,
  });

  /// Whether the daemon reports itself healthy (always true on a 200).
  final bool ok;

  /// OS process id of the daemon.
  final int pid;

  /// Loopback port, when the payload (or the reader) supplied it.
  final int? port;

  /// Enrolled device id the daemon serves.
  final String deviceId;

  /// The upstream link state name (`connected`, `handshaking`, …).
  final String phase;

  /// Local CLI sessions attached.
  final int sessions;

  /// The link diagnosis; null for a daemon that predates the field.
  final ConnectorDaemonLink? link;

  /// The [ConnectorIdentityConflict.summary] sentence while [link] is
  /// [ConnectorDaemonLink.conflict]; null otherwise.
  final String? conflict;

  /// What the status printers show as the link: the diagnosis, or the raw
  /// phase for an older daemon.
  String get linkLabel => link?.wireLabel ?? phase;

  /// Whether the daemon is running but another machine holds this device.
  bool get inConflict =>
      link == ConnectorDaemonLink.conflict && conflict != null;

  Map<String, Object?> toJson() => {
    'ok': ok,
    'pid': pid,
    'port': ?port,
    'deviceId': deviceId,
    'phase': phase,
    'sessions': sessions,
    'link': ?link?.wireLabel,
    'conflict': ?conflict,
  };

  /// Parses a `/healthz` body; null unless it names a live pid, a device
  /// and a phase (every unknown key, and the optional diagnosis, is
  /// tolerated — a payload from an older or newer daemon still reads).
  static ConnectorDaemonHealth? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final pid = raw['pid'];
    final deviceId = raw['deviceId'];
    final phase = raw['phase'];
    if (!_validCore(pid, deviceId, phase)) return null;
    final ok = raw['ok'];
    final sessions = raw['sessions'];
    return ConnectorDaemonHealth(
      ok: ok is bool ? ok : true,
      pid: pid as int,
      port: _optionalPort(raw['port']),
      deviceId: deviceId as String,
      phase: phase as String,
      sessions: sessions is int && sessions >= 0 ? sessions : 0,
      link: ConnectorDaemonLink.tryParse(raw['link']),
      conflict: _optionalConflict(raw['conflict']),
    );
  }

  /// The required core (pid, deviceId, phase) is well-typed and non-empty.
  static bool _validCore(Object? pid, Object? deviceId, Object? phase) =>
      pid is int &&
      pid > 0 &&
      deviceId is String &&
      deviceId.isNotEmpty &&
      phase is String &&
      phase.isNotEmpty;

  /// A loopback port in range, else null (older daemons omit it).
  static int? _optionalPort(Object? raw) =>
      raw is int && raw > 0 && raw <= 65535 ? raw : null;

  /// A non-empty conflict sentence, else null.
  static String? _optionalConflict(Object? raw) =>
      raw is String && raw.isNotEmpty ? raw : null;
}

/// The health [ConnectorDaemonLink] of a daemon whose upstream is in
/// [phase] with [conflict] diagnosed: `up` once the handshake completed
/// (a welcome clears the diagnosis), else `conflict` while another machine
/// holds the device, else `down`.
ConnectorDaemonLink connectorDaemonLinkFor({
  required ConnectorLinkState phase,
  ConnectorIdentityConflict? conflict,
}) => switch (phase) {
  ConnectorLinkState.connected => ConnectorDaemonLink.up,
  _ =>
    conflict == null ? ConnectorDaemonLink.down : ConnectorDaemonLink.conflict,
};

/// The `fa connector status` text for a daemon described by [state] whose
/// `/healthz` answered [health]: the running line (pid/port/device from the
/// state descriptor — a daemon in conflict IS running, it stays up and
/// keeps retrying), the link line, and the conflict sentence with its
/// remediation while the link is `conflict`.
List<String> connectorDaemonStatusLines(
  ConnectorDaemonState state,
  ConnectorDaemonHealth health,
) => [
  'fa connector: running (pid=${state.pid} port=${state.port} '
      'device=${state.deviceId})',
  'link: ${health.linkLabel}',
  if (health.inConflict) health.conflict!,
];

/// The `fa network status` connector lines (same contract as
/// [connectorDaemonStatusLines], the `fa network` wording): `running
/// (pid=… port=…) link=…` plus the conflict sentence, or `stopped` when
/// the daemon's `/healthz` did not answer.
List<String> networkStatusConnectorLines(ConnectorDaemonHealth? health) => [
  if (health == null)
    'connector: stopped'
  else ...[
    'connector: running (pid=${health.pid}'
        '${health.port == null ? '' : ' port=${health.port}'}) '
        'link=${health.linkLabel}',
    if (health.inConflict) health.conflict!,
  ],
];

/// Wire message types exchanged between the local Machine Connector daemon and
/// local CLI / desktop-app clients over `ws://127.0.0.1:<port>/ws`.
final class ConnectorDaemonWire {
  const ConnectorDaemonWire._();

  // Client → Daemon
  static const String registerSession = 'register_session';
  static const String unregisterSession = 'unregister_session';
  static const String setBusy = 'set_busy';
  static const String sendDmReply = 'send_dm_reply';
  static const String dmDeliverAck = 'dm_deliver_ack';
  static const String getRoster = 'get_roster';

  // Daemon → Client
  static const String dmDeliver = 'dm_deliver';
  static const String rpcResult = 'rpc_result';
  static const String rosterEvent = 'roster_event';
  static const String presenceEvent = 'presence_event';
  static const String noticeEvent = 'notice_event';

  /// Encodes a client→daemon request or notification frame.
  static String encode(Map<String, Object?> payload) => jsonEncode(payload);

  /// Decodes a JSON object frame; returns null on invalid JSON / non-object.
  static Map<String, Object?>? tryDecode(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      return {
        for (final MapEntry(:key, :value) in decoded.entries) '$key': value,
      };
    } on FormatException {
      return null;
    }
  }

  /// Serializes an inbound DM delivery payload for a local client session.
  static Map<String, Object?> encodeDmDeliver({
    required String deliveryId,
    required String sessionId,
    required NetworkEnvelope envelope,
    required String text,
    required String senderLabel,
    required String replyAddress,
    String? senderPubkey,
    bool threaded = false,
  }) => {
    'type': dmDeliver,
    'deliveryId': deliveryId,
    'sessionId': sessionId,
    'envelope': envelope.toJson(),
    'text': text,
    'senderLabel': senderLabel,
    'replyAddress': replyAddress,
    'senderPubkey': ?senderPubkey,
    'threaded': threaded,
  };
}
