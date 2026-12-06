import 'package:meta/meta.dart';
import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http; // the auto-update probe client
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/cli/network_commands.dart';
import 'package:flutter_agent_harness/src/network/connector/connector_daemon_recovery_io.dart';
import 'package:flutter_agent_harness/src/network/network_account_client.dart';
// The ONLY place the core CLI imports the hub client package: downstream
// forks that want a different or no hub client patch this import and the
// 'hub' case in `builtInPlugin`.
import 'fah_util.dart';
import 'fah_connector_log.dart';

/// `fa network` composition root: all host effects (home directory, HTTP,
/// loopback OAuth, hostname/platform and terminal output) are resolved here;
/// the command runner and clients remain pure and fakeable.
@internal
Future<int> runNetworkCommand(List<String> args) async {
  final httpClient = http.Client();
  // The one-shot roster fallback's `onLog` (docs/dm-tracing.md): its own
  // upstream dial — a hello+resume from a device whose daemon may be
  // stopped — lands in the daemon's connector.log as `upstream_open …
  // reason=one_shot_fallback`.
  final connectorLog = ConnectorFileLog(
    logPath: '${homeDir()}/.fah/logs/connector.log',
  );
  try {
    final store = FileNetworkCredentialStore(homeDir());
    final relayBaseUrl = networkRelayBaseUrl();
    final deviceClient = DeviceEnrollmentClient(httpClient: httpClient);
    final runner = NetworkCommandRunner(
      store: store,
      accountClient: NetworkAccountClient(
        baseUrl: _networkAuthBaseUrl(),
        httpClient: httpClient,
      ),
      deviceClient: deviceClient,
      relayBaseUrl: relayBaseUrl,
      deviceName: _networkDeviceName(),
      platform: Platform.operatingSystem,
      startReceiver: NetworkOAuthLoopback.bind,
      openUrl: (uri) => openNetworkAuthUrl(uri, onStatus: stdout.writeln),
      // Single upstream per machine: the daemon's cached roster when it
      // is alive for this device (zero upstream dials), else a direct read.
      rosterReader: () => readCliNetworkRoster(
        store: store,
        devices: deviceClient,
        baseUrl: relayBaseUrl,
        stateFile: connectorDaemonStateFile(homeDir()),
        onLog: connectorLog.write,
      ),
      // `fa network status`: the shared daemon's live /healthz (pid, port,
      // link, a device identity conflict's sentence) — null = stopped.
      connectorHealth: () =>
          readConnectorDaemonHealth(connectorDaemonStateFile(homeDir())),
      // gh-2592: the machine's connector daemon follows the account — a
      // per-user launchd agent / systemd unit keeps `fa connector run`
      // alive after login and across reboots; logout removes it.
      daemonLifecycle: (event) =>
          _followDaemonLifecycle(event, home: homeDir()),
      // gh-2605: the persisted autostart definition, read-only — what
      // launchd/systemd would start at the next login, distinct from the
      // live daemon's `connector:` line above.
      autostartStatus: () async {
        final autostart = ConnectorAutoStart(homeDirectory: homeDir());
        return networkAutostartStatusLine(
          autostart.serviceManager,
          installed: autostart.isInstalled,
        );
      },
      out: stdout.writeln,
      error: stderr.writeln,
    );
    return await runner.run(args);
  } finally {
    httpClient.close();
    await connectorLog.close();
  }
}

/// gh-2592: installs/stops the per-user service that keeps the connector
/// daemon alive. A `dart run` checkout has no compiled binary launchd or
/// systemd could start (neither searches PATH) → skipped with a line; the
/// on-demand spawn at every `fa` start still covers that case.
Future<void> _followDaemonLifecycle(
  NetworkDaemonEvent event, {
  required String home,
}) async {
  // Uninstalling needs no binary: a release-installed agent must not
  // survive `dart bin/fah.dart network logout` and respawn a daemon that
  // is no longer enrolled (review #2593).
  if (event == NetworkDaemonEvent.loggedOut) {
    final autostart = ConnectorAutoStart(homeDirectory: home);
    stdout.writeln('connector daemon: ${await autostart.stopAndUninstall()}');
    return;
  }
  final exe = wakeExecutable();
  if (exe == null) {
    stdout.writeln(
      'connector daemon: autostart skipped (no compiled fa to install; '
      'dart run starts it on demand)',
    );
    return;
  }
  final autostart = ConnectorAutoStart(
    homeDirectory: home,
    faExecutable: () => exe,
  );
  final result = switch (event) {
    NetworkDaemonEvent.enrolled => await autostart.installAndStart(),
    NetworkDaemonEvent.loggedOut => await autostart.stopAndUninstall(),
  };
  stdout.writeln('connector daemon: $result');
}

/// Restores device-only presence. Account access-token expiry deliberately
/// does not gate this: after the one-time enrollment, the deviceToken owns
/// ws-ticket + presence until logout/revocation.
@internal
Future<CliNetworkPresence?> restoreNetworkPresence({
  String? sessionRoot,
}) async {
  try {
    final store = FileNetworkCredentialStore(homeDir());
    final account = await store.readAccount();
    final device = await store.readDevice();
    if (account == null || device == null) return null;
    final baseUrl = networkRelayBaseUrl();
    final httpClient = http.Client();
    final devices = DeviceEnrollmentClient(httpClient: httpClient);
    // Connector start: proactively refresh the account token when its
    // expiry is missing/past/near so management REST calls never sign with
    // a dying token. Presence itself keeps riding the deviceToken (see the
    // comment above); a failed refresh stays quiet here because `fa network
    // status` and the next authenticated command surface the named login
    // fallback with the reason.
    try {
      await refreshNetworkAccountForUse(
        account: account,
        client: NetworkAccountClient(
          baseUrl: _networkAuthBaseUrl(),
          httpClient: httpClient,
        ),
        persist: store.writeAccount,
      );
    } on Object {
      // Best-effort: device presence does not depend on the account token.
    }
    final home = homeDir();
    // Single upstream per machine: the shared daemon when it is alive for
    // this device (spawned on demand — a mailbox-woken session takes this
    // same path), else the direct controller. Nothing else in bin/ builds
    // a presence source.
    final presence = await resolveCliNetworkPresence(
      stateFile: connectorDaemonStateFile(home),
      deviceId: device.deviceId,
      ensureDaemonRunning: () => ensureConnectorDaemonRunning(
        homeDirectory: home,
        deviceId: device.deviceId,
        resolveExe: wakeExecutable,
        // gh-2605: a pre-#2592 enrollment has no launchd/systemd definition
        // and no `fa network enroll` behind it — the on-demand recovery
        // backfills the per-user service (once per home + version) before
        // falling back to the unmanaged direct spawn.
        autostartBackfill: ConnectorAutostartBackfill(
          homeDirectory: home,
          resolveExecutable: wakeExecutable,
          packageVersion: fahPackageVersion,
        ),
      ),
      directController: () {
        final env = LocalExecutionEnv(cwd: Directory.current.path);
        final repo = JsonlSessionRepo(
          fs: env,
          sessionsRoot: sessionRoot ?? defaultSessionRoot(),
        );
        return directCliNetworkPresence(
          store: store,
          devices: devices,
          device: device,
          baseUrl: baseUrl,
          catalogStore: JsonlSessionCatalogStore(repo: repo),
        );
      },
    );
    // The shared client never uses the REST client; the direct controller
    // keeps it for its lifetime.
    if (presence is SharedConnectorPresenceClient) httpClient.close();
    return presence;
  } on Object {
    // Corrupt/unreadable local network state must not prevent local coding.
    // Commands remain available to repair it; no credential-bearing error or
    // upstream URL is echoed here.
    stderr.writeln(
      'fa: network presence unavailable; run fa network status to inspect',
    );
    return null;
  }
}

/// Internal: shared across the fah facade files.
@internal
String networkRelayBaseUrl() {
  final value = Platform.environment['FA_NETWORK_BASE_URL']?.trim();
  return value == null || value.isEmpty ? networkRelayProductionUrl : value;
}

String _networkAuthBaseUrl() {
  final value = Platform.environment['FA_NETWORK_AUTH_URL']?.trim();
  return value == null || value.isEmpty ? networkAuthProductionUrl : value;
}

String _networkDeviceName() {
  final override = Platform.environment['FA_NETWORK_DEVICE_NAME']?.trim();
  if (override != null && override.isNotEmpty) return override;
  try {
    final hostname = Platform.localHostname.trim();
    return hostname.isEmpty ? 'fa-cli' : hostname;
  } on Object {
    return 'fa-cli';
  }
}
