import 'package:meta/meta.dart';
import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http; // the auto-update probe client
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
// The ONLY place the core CLI imports the hub client package: downstream
// forks that want a different or no hub client patch this import and the
// 'hub' case in `builtInPlugin`.
import 'fah_util.dart';
import 'fah_network.dart';
import 'fah_connector_log.dart';

/// `fa connector run|status|stop` — single-per-machine Machine Connector daemon
/// (`docs/fa_network_connector.md` §3 / §10).
///
/// One daemon owns the single upstream WebSocket to `fa_network` for this
/// enrolled `deviceId` and multiplexes every local CLI session and desktop app
/// process over loopback (`~/.fah/network/connector.json`).
@internal
Future<int> runConnectorCommand(List<String> args) async {
  final verb = args.isEmpty ? 'status' : args.first;
  switch (verb) {
    case 'run':
      return _runConnectorDaemon(args.sublist(1));
    case 'status':
      return _connectorDaemonStatus();
    case 'stop':
      return _stopConnectorDaemon();
    default:
      stderr.writeln('usage: fa connector run|status|stop [--port N]');
      return 64;
  }
}

Future<int> _runConnectorDaemon(List<String> args) async {
  var port = 0;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--port' && i + 1 < args.length) {
      port = int.tryParse(args[++i]) ?? 0;
    }
  }
  final home = homeDir();
  // docs/dm-tracing.md: every daemon diagnostic and `[dm-trace]` line lands
  // in ~/.fah/logs/connector.log (append-only, best-effort — before this the
  // daemon passed NO onLog and discarded them all). stderr mirroring is
  // opt-in through FA_CONNECTOR_STDERR_LOGS.
  final log = ConnectorFileLog(
    logPath: '$home/.fah/logs/connector.log',
    mirrorToStderr: envFlagOn(Platform.environment['FA_CONNECTOR_STDERR_LOGS']),
  );
  final store = FileNetworkCredentialStore(home);
  final device = await store.readDevice();
  if (device == null) {
    stderr.writeln('fa connector: device not enrolled; run fa network enroll');
    return 1;
  }
  final stateFile = connectorDaemonStateFile(home);
  final lock = await tryAcquireConnectorDaemonLock(stateFile);
  if (lock == null) {
    final existing = await readConnectorDaemonState(stateFile);
    stdout.writeln(
      existing != null
          ? 'fa connector already running '
                '(pid=${existing.pid} port=${existing.port})'
          : 'fa connector already starting',
    );
    return 0;
  }

  final baseUrl = networkRelayBaseUrl();
  final httpClient = http.Client();
  final devices = DeviceEnrollmentClient(httpClient: httpClient);
  final env = LocalExecutionEnv(cwd: Directory.current.path);
  final repo = JsonlSessionRepo(fs: env, sessionsRoot: defaultSessionRoot());
  final host = MultiSessionConnectorHost(
    device: device,
    baseUrl: baseUrl,
    ticketProvider: () =>
        devices.wsTicket(baseUrl: baseUrl, deviceToken: device.deviceToken),
    transport: const IoConnectorTransport(),
    rosterClient: devices,
    catalogStore: JsonlSessionCatalogStore(repo: repo),
    dmKeyStore: store,
    wakeLauncher: ({required cwd, required sessionId, sessionName}) =>
        launchMailboxWake(
          env: env,
          cwd: cwd,
          sessionId: sessionId,
          sessionName: sessionName,
          wakeExecutable: wakeExecutable(),
        ),
    traceSide: 'daemon',
    onLog: log.write,
  );
  final done = Completer<void>();
  void requestShutdown() {
    if (!done.isCompleted) done.complete();
  }

  final server = ConnectorDaemonServer(
    host: host,
    stateFile: stateFile,
    port: port,
    onShutdownRequested: requestShutdown,
  );
  try {
    await server.start();
    stdout.writeln(
      'fa connector listening on 127.0.0.1:${server.boundPort} '
      '(pid=$pid device=${device.deviceId})',
    );
    log.write(
      'fa connector listening on 127.0.0.1:${server.boundPort} '
      '(pid=$pid device=${_devicePrefix(device.deviceId)})',
    );
    final sigInt = ProcessSignal.sigint.watch().listen(
      (_) => requestShutdown(),
    );
    final sigTerm = Platform.isWindows
        ? null
        : ProcessSignal.sigterm.watch().listen((_) => requestShutdown());
    await done.future;
    await sigInt.cancel();
    await sigTerm?.cancel();
  } finally {
    await server.stop();
    httpClient.close();
    try {
      await lock.unlock();
    } on Object {
      // Best-effort cleanup.
    }
    await lock.close().catchError((Object _) {});
    await log.close();
  }
  return 0;
}

/// Routing-metadata-only device prefix for the daemon log (never the full
/// id — same rule as the `[dm-trace]` lines).
String _devicePrefix(String deviceId) =>
    deviceId.length <= 8 ? deviceId : deviceId.substring(0, 8);

/// `fa connector status`: pid/port from the state descriptor, the live
/// link from `/healthz` (`up` / `down` / `conflict`) and, during a device
/// identity conflict, the sentence that names the other machine's fix. A
/// daemon in conflict is RUNNING — it stays up and keeps retrying — so
/// the first line never says `stopped` for it.
Future<int> _connectorDaemonStatus() async {
  final stateFile = connectorDaemonStateFile(homeDir());
  final state = await readConnectorDaemonState(stateFile);
  final health = state == null ? null : await probeConnectorDaemonHealth(state);
  if (state == null || health == null) {
    stdout.writeln('fa connector: stopped');
    return 1;
  }
  for (final line in connectorDaemonStatusLines(state, health)) {
    stdout.writeln(line);
  }
  return 0;
}

Future<int> _stopConnectorDaemon() async {
  final stateFile = connectorDaemonStateFile(homeDir());
  final state = await readConnectorDaemonState(stateFile);
  if (state == null || !await probeConnectorDaemon(state)) {
    stdout.writeln('fa connector: already stopped');
    return 0;
  }
  // Graceful HTTP shutdown first so Windows also retracts live agents and
  // cleans connector.json instead of hard-killing via TerminateProcess.
  final graceful = await requestConnectorDaemonShutdown(state);
  if (!graceful) Process.killPid(state.pid);
  stdout.writeln('fa connector: stopped (pid=${state.pid})');
  return 0;
}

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
  // PATH (Process.start resolves it), as the mailbox wake does.
  final exe = (resolveExe ?? wakeExecutable)() ?? 'fa';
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
