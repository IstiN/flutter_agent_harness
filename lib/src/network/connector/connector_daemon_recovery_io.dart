// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// On-demand recovery of the single-per-machine Machine Connector daemon
/// (the `ensureConnectorDaemonRunning` composition boundary): return the
/// healthy daemon when one is up, otherwise bring one up.
///
/// Lives in the IO layer (dart:io process spawn + loopback probes) and
/// behind injectable seams — the executable resolver, the detached spawn,
/// the probe budget and the sleep — so tests never spawn a process and,
/// critically, never LOAD a `bin/` file into a coverage trace (bin/ code
/// is untested by construction; a bin/ file in the merged lcov scores its
/// uncovered high-CC functions against the CRAP ratchet, gh-2605 rework).
/// Exported only from `lib/io.dart` — never from the pure core barrel.
library;

import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import 'connector_autostart_backfill_io.dart';
import 'connector_daemon_io.dart';
import 'connector_daemon_protocol.dart' show ConnectorDaemonState;

/// Ensures the single per-machine `fa connector run` daemon is alive, spawning
/// a detached background instance when none is running, and returns its state.
///
/// gh-2605: when [autostartBackfill] is supplied it runs BEFORE the direct
/// spawn — the managed launchd/systemd install (a legacy pre-#2592
/// enrollment's missing upgrade migration) starts the managed daemon
/// itself, so a healthy one makes the direct child unnecessary. Every
/// failure degrades through the unchanged bounded spawn + state/health
/// recovery; the healthy fast path stays effect-free.
@internal
Future<ConnectorDaemonState?> ensureConnectorDaemonRunning({
  required String homeDirectory,
  required String deviceId,
  String? Function()? resolveExe,
  ConnectorAutostartBackfill? autostartBackfill,
  FutureOr<void> Function(String executable)? spawnDetached,
  Duration probeBudget = const Duration(seconds: 5),
  Future<void> Function(Duration duration)? sleep,
}) async {
  final stateFile = connectorDaemonStateFile(homeDirectory);
  final pause =
      sleep ?? ((Duration duration) => Future<void>.delayed(duration));
  Future<ConnectorDaemonState?> probeUntilHealthy() async {
    final deadline = DateTime.now().add(probeBudget);
    while (DateTime.now().isBefore(deadline)) {
      await pause(const Duration(milliseconds: 120));
      final state = await readConnectorDaemonState(stateFile);
      if (state != null &&
          await probeConnectorDaemon(state, expectedDeviceId: deviceId)) {
        return state;
      }
    }
    return null;
  }

  // Healthy fast path: zero spawn, install, service-manager or stamp writes.
  final existing = await readConnectorDaemonState(stateFile);
  if (existing != null &&
      await probeConnectorDaemon(existing, expectedDeviceId: deviceId)) {
    return existing;
  }
  if (autostartBackfill != null) {
    AutostartBackfillResult? backfill;
    try {
      // Best-effort by contract (never throws); the guard keeps presence
      // recovery intact even against a seam bug.
      backfill = await autostartBackfill.ensureInstalled();
    } on Object {
      // Fall through to the direct spawn below.
    }
    // Only a service-managed definition can bring a managed daemon up —
    // on skip/failure the bounded legacy fallback starts immediately.
    if (backfill?.definitionManaged ?? false) {
      final managed = await probeUntilHealthy();
      if (managed != null) return managed;
    }
  }
  // `dart run` has no spawnable binary of its own: fall back to `fa` on
  // PATH (Process.start resolves it), as the mailbox wake does. The binary
  // layer supplies the compiled-executable resolver ([resolveExe]).
  final exe = resolveExe?.call() ?? 'fa';
  if (exe.isEmpty) return null;
  try {
    final spawn = spawnDetached;
    if (spawn != null) {
      await spawn(exe);
    } else {
      await Process.start(exe, const [
        'connector',
        'run',
      ], mode: ProcessStartMode.detached);
    }
  } on Object {
    return null;
  }
  // Wait briefly for the spawned daemon to bind loopback and write its state.
  return await probeUntilHealthy();
}
