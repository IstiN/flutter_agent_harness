/// `[dm-trace]` log lines — one per hop of a Device-DM frame (docs/dm-tracing.md).
///
/// Pure formatting over the connector stack's existing `onLog` seam:
/// nothing here touches IO. Every line carries the frame `msgId` so a
/// `grep <msgId>` across the CLI daemon log, the app log and the relay
/// log yields the full timeline of one message. Never log payload text,
/// key material or tokens — routing metadata only.
library;

/// Named hops of a Device-DM frame. A line without one of these is not a
/// trace line — keep the set closed so grep/regex consumers stay honest.
enum DmHop {
  // inbound (relay → local session)
  frameRx('frame_rx'),
  dedupDrop('dedup_drop'),
  echoDrop('echo_drop'),
  aclDrop('acl_drop'),
  inboxWrite('inbox_write'),
  inboxPickup('inbox_pickup'),
  runDeliver('run_deliver'),
  wakeLaunch('wake_launch'),

  // outbound (local session → relay)
  sendRpc('send_rpc'),
  frameTx('frame_tx'),
  outboxEnqueue('outbox_enqueue'),
  outboxDrain('outbox_drain'),

  // both directions
  ackTx('ack_tx'),
  ackRx('ack_rx'),
  upstreamOpen('upstream_open'),
  upstreamClose('upstream_close'),
  rosterPublish('roster_publish'),

  // app-only (DM chat status row)
  send('send'),
  status('status');

  const DmHop(this.label);
  final String label;
}

/// Formats `[dm-trace]` lines; [now] is injectable for tests.
class DmTrace {
  DmTrace({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  /// `[dm-trace] <ISO-8601 UTC ms> hop=<hop> msgId=<msgId> k=v …`.
  ///
  /// [fields] values are rendered verbatim after a `=`; null values are
  /// skipped (callers pass `ageMs: maybeAge` without branching).
  String line(
    DmHop hop, {
    required String msgId,
    Map<String, Object?> fields = const {},
  }) {
    final ts = _now().toUtc();
    final buf = StringBuffer('[dm-trace] ${_iso(ts)} hop=${hop.label} ');
    // msgId is sender-minted and only checked non-empty at the envelope
    // boundary: sanitize it like every other value so a crafted id cannot
    // inject fake hop tokens into the log.
    if (msgId.isNotEmpty) buf.write('msgId=${_plain(msgId)} ');
    fields.forEach((key, value) {
      if (value == null) return;
      buf.write('$key=${_plain(value.toString())} ');
    });
    return buf.toString().trimRight();
  }

  /// Convenience for the common "age since" field: null when [since] is
  /// null or in the future (clock skew never produces negative ages).
  int? ageMs(DateTime? since) {
    if (since == null) return null;
    final age = _now().difference(since).inMilliseconds;
    return age < 0 ? null : age;
  }

  static String _iso(DateTime t) {
    final y = t.year.toString().padLeft(4, '0');
    final mo = t.month.toString().padLeft(2, '0');
    final d = t.day.toString().padLeft(2, '0');
    final h = t.hour.toString().padLeft(2, '0');
    final mi = t.minute.toString().padLeft(2, '0');
    final s = t.second.toString().padLeft(2, '0');
    final ms = t.millisecond.toString().padLeft(3, '0');
    return '$y-$mo-${d}T$h:$mi:$s.${ms}Z';
  }

  /// Values never contain separators that would break `k=v k=v` parsing.
  static String _plain(String value) =>
      value.replaceAll(RegExp(r'[\s]+'), '_').replaceAll("'", '');
}
