// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The `fa connector run` log sink (docs/dm-tracing.md §"Where it lands"):
/// the daemon's `onLog` seam → `~/.fah/logs/connector.log`, append-only.
/// A standalone bin library (not a part of fah.dart) so the appender is
/// importable from test/bin_connector_log_test.dart — the same shape as
/// fah_boot_restore.dart.
///
/// Rules:
/// - `[dm-trace]` lines carry their own ISO-8601 UTC ms stamp (DmTrace) and
///   are written verbatim; every other line gets one stamped prefix so the
///   file is still sortable by time.
/// - Best-effort: a failed open/write/close never throws into the daemon.
///   A sink that failed is dropped and the next line retries the open.
/// - stderr mirroring is opt-in (`FA_CONNECTOR_STDERR_LOGS`): the daemon
///   normally runs detached, and the TUI stays clean.
library;

import 'dart:io';

/// Whether an env flag is ON: set to anything but the empty string, `0`,
/// `false`, `no`, `off` (case-insensitive, whitespace-trimmed).
bool envFlagOn(String? value) {
  final raw = value?.trim().toLowerCase();
  if (raw == null || raw.isEmpty) return false;
  return !const {'0', 'false', 'no', 'off'}.contains(raw);
}

/// ISO-8601 UTC with milliseconds (`2026-12-01T14:16:59.123Z`) — the same
/// shape the `[dm-trace]` lines carry, so one log stays uniform.
String isoUtcMs(DateTime time) {
  final t = time.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-'
      '${two(t.day)}T${two(t.hour)}:${two(t.minute)}:'
      '${two(t.second)}.${t.millisecond.toString().padLeft(3, '0')}Z';
}

/// Opens [path] for appending (the production sink seam).
IOSink _appendSink(String path) => File(path).openWrite(mode: FileMode.append);

DateTime _systemNow() => DateTime.now().toUtc();

/// Append-only file sink behind the daemon's `onLog`. See the library docs.
final class ConnectorFileLog {
  /// Builds the sink for [logPath]. [now] and [open] are seams (tests).
  ConnectorFileLog({
    required this.logPath,
    this.mirrorToStderr = false,
    DateTime Function()? now,
    IOSink Function(String path)? open,
  }) : _now = now ?? _systemNow,
       _open = open ?? _appendSink;

  /// The log file (its parent directory is created on the first line).
  final String logPath;

  /// Also write every line to stderr (opt-in via `FA_CONNECTOR_STDERR_LOGS`).
  final bool mirrorToStderr;

  final DateTime Function() _now;
  final IOSink Function(String path) _open;
  IOSink? _sink;
  bool _closed = false;

  /// Appends [line]. Never throws.
  void write(String line) {
    if (_closed) return;
    if (mirrorToStderr) {
      try {
        stderr.writeln(line);
      } on Object {
        // stderr is a mirror; losing it never loses the file copy.
      }
    }
    final sink = _sink ?? _openQuietly();
    if (sink == null) return;
    final stamped = line.startsWith('[dm-trace]')
        ? line
        : '${isoUtcMs(_now())} $line';
    try {
      sink.writeln(stamped);
    } on Object {
      _drop(sink);
    }
  }

  /// Flushes and closes the file (daemon shutdown). Never throws.
  Future<void> close() async {
    _closed = true;
    final sink = _sink;
    _sink = null;
    if (sink == null) return;
    try {
      await sink.close();
    } on Object {
      // Best-effort flush.
    }
  }

  /// Opens the sink, creating the log directory; null (and quiet) on
  /// failure — the next line retries.
  IOSink? _openQuietly() {
    try {
      File(logPath).parent.createSync(recursive: true);
      final sink = _open(logPath);
      // A write error surfaces through `done` (IOSink contract); without a
      // listener it would be an unhandled async error that kills the
      // daemon. Mark the sink dead instead so the next line reopens.
      sink.done.then((_) {}, onError: (Object _) => _drop(sink));
      _sink = sink;
      return sink;
    } on Object {
      _sink = null;
      return null;
    }
  }

  void _drop(IOSink sink) {
    if (identical(_sink, sink)) _sink = null;
  }
}
