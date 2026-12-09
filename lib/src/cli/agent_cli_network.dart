// Best-effort device-network presence wiring for the CLI facade: attach
// the session-presence lifecycle to the subagent manager, route device DMs
// through the same mailbox the steering path drains, and keep the busy
// flag on the presence overlay.
//
// A facade library importing `agent_cli.dart`, so the functions reach the
// class's public/@internal surface with no other change.
library;

import 'package:meta/meta.dart';

import '../messaging/agent_message.dart';
import '../network/connector/dm_trace.dart';
import '../logging/log_level.dart';
import 'network_presence.dart';

import 'agent_cli.dart';

/// The session side's `[dm-trace]` formatter (docs/dm-tracing.md): one
/// instance for the library, every session-side hop line (`side=cli`) goes
/// through [AgentCliDmTrace._logDmTrace] into fa.log.
final _dmTrace = DmTrace();

extension AgentCliDmTrace on AgentCli {
  /// One `[dm-trace]` line into fa.log through the CLI's diagnostic logger
  /// (`messaging` category): `side=cli session=<short session id>` ride
  /// every line so the daemon's and the relay's lines join on the msgId.
  @internal
  void logDmTrace(DmHop hop, String msgId, Map<String, Object?> fields) {
    logDiagnostic(
      _dmTrace.line(
        hop,
        msgId: msgId,
        fields: {'side': 'cli', 'session': logSid, ...fields},
      ),
      category: LogCategory.messaging,
    );
  }

  /// `ageMs` since a fabric message's ISO `sentAt` (the DM's wire `ts` for
  /// network mail); null when unparseable.
  @internal
  int? dmAgeMs(String sentAt) => _dmTrace.ageMs(DateTime.tryParse(sentAt));
}

/// Best-effort device-network presence: an unavailable relay must never
/// block or fail a local coding session. No exception text is printed here
/// because transport errors may contain the single-use-ticket dial URL.
/// Internal: shared across the agent_cli facade files.
Future<void> startNetworkPresenceFor(AgentCli cli) async {
  final presence = cli.config.networkPresence;
  final session = cli.session;
  final sessionId = session?.cachedId;
  if (presence == null || sessionId == null || sessionId.isEmpty) return;
  final manager = cli.subagentManager;
  if (presence case final CliNetworkSessionWakeTarget wakeTarget) {
    wakeTarget.wakeLauncher = cli.mailboxWakeLauncher;
  }
  final mailbox = manager.mailboxOf(manager.selfId);
  manager.networkDmGateway = (address, message) =>
      _sendNetworkDmReply(cli, address: address, text: message.text);
  try {
    await presence.startSession(
      CliNetworkSession(
        sessionId: sessionId,
        mailboxPrefix: manager.mailboxPrefix,
        dmSink: (dm) => _deliverNetworkDm(cli, dm, mailbox: mailbox),
        onNotice: (message) =>
            cli.io.writeln(cli.style.dim('[network] $message')),
        // Friendly title/cwd ride the live presence overlay even before
        // the persisted catalog rediscovers this session (owner: named
        // session rendered as `CLI · <uuid>` on the app's device page).
        displayName: await session?.resolveSessionName(),
        cwd: cli.env.cwd,
      ),
    );
  } on Object {
    cli.logDiagnostic('network presence unavailable (start failed)');
  }
}

/// Writes one authenticated network DM into the SAME mailbox drained by the
/// existing externalSteeringSource/idle-wake path. No agent invocation or new
/// wake loop belongs here: kind:user mail already resets the inbox policy and
/// the regular watcher supplies both mid-run steering and idle wake.
Future<void> _deliverNetworkDm(
  AgentCli cli,
  CliNetworkDm dm, {
  required String mailbox,
}) async {
  final manager = cli.subagentManager;
  final messaging = manager.messaging;
  if (messaging == null) {
    throw StateError('network DM mailbox is unavailable');
  }
  // Keep the durable route in the fabric message for restart safety, but
  // give the model a short directory alias instead of a multi-line token.
  manager.registerNetworkDmPeer(name: dm.senderLabel, address: dm.replyAddress);
  final mail = dm.mail;
  await messaging.send(
    AgentMessage(
      id: networkDmMailboxMessageId(mail.envelope),
      fromId: dm.replyAddress,
      toId: mailbox,
      text: mail.text,
      sentAt: mail.envelope.ts,
      hops: 0,
      kind: AgentMessageKind.user,
      fromName: 'network DM · ${dm.senderLabel}',
    ),
  );
}

Future<void> _sendNetworkDmReply(
  AgentCli cli, {
  required String address,
  required String text,
}) async {
  final sender = cli.config.networkPresence;
  if (sender is! CliNetworkDmReplySender) {
    throw StateError(
      'network DM replies are unavailable: this CLI has no device DM gateway',
    );
  }
  try {
    final watch = Stopwatch()..start();
    final msgId = await (sender as CliNetworkDmReplySender).sendNetworkDmReply(
      address: address,
      text: text,
    );
    // The session's half of `send_rpc` (the daemon's half names the minted
    // id and the recipient in connector.log): here the loopback RPC's own
    // round trip, so a slow or timed-out send is attributable per side.
    cli.logDmTrace(DmHop.sendRpc, msgId, {'ms': watch.elapsedMilliseconds});
  } on FormatException catch (error) {
    throw StateError(error.message);
  }
}

/// Internal: shared across the agent_cli facade files.
Future<void> stopNetworkPresenceFor(AgentCli cli) async {
  try {
    await cli.config.networkPresence?.stop();
  } on Object {
    cli.logDiagnostic('network presence unavailable (stop failed)');
  } finally {
    cli.subagentManager.networkDmGateway = null;
  }
}

/// Internal: shared across the agent_cli facade files.
@internal
void updateNetworkPresenceBusyFor(AgentCli cli) {
  try {
    cli.config.networkPresence?.setBusy(cli.isBusy);
  } on Object {
    // A telemetry row is never allowed to break the heartbeat.
  }
}
