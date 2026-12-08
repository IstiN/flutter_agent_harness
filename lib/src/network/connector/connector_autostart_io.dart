// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// `dart:io` autostart for the single-per-machine Machine Connector daemon
/// (issue #2592, the 2026-12-03 incident): after `fa network login` the
/// machine must be on the network by ITSELF, so the daemon is registered
/// with the user's service manager — it starts at login and is kept alive:
///
/// * macOS: `~/Library/LaunchAgents/dev.fa.connector.plist` (launchd,
///   `KeepAlive` + `RunAtLoad`; stdout/stderr → `~/.fah/logs/connector.log`,
///   the file `fa connector run` already writes since #2569). Loaded with
///   `launchctl bootstrap gui/<uid>`; a loaded agent is left alone.
/// * Linux: `~/.config/systemd/user/fa-connector.service` +
///   `systemctl --user enable --now`. Without a systemd user session (WSL
///   without systemd, containers, SSH without `pam_systemd`) the result is
///   [AutoStartUnsupported] — nothing is written.
/// * Windows and everything else: [AutoStartUnsupported].
///
/// Every effect goes through injectable seams — a `Process.run`-shaped
/// runner, the `fa` executable resolver, the uid resolver, the sleep used
/// by the launchd retry and the `isMacOS`/`isLinux` platform pair — so unit
/// tests never spawn a process or touch the real home directory. Exported
/// only from `lib/io.dart` — never from the pure core barrel.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// `Process.run`-shaped process seam: runs [executable] with [arguments]
/// and returns the exit code plus both output streams. Implementations are
/// not expected to throw — [ConnectorAutoStart] still catches everything
/// (a missing binary surfaces as a [ProcessException]).
typedef ConnectorProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments);

/// Resolves the `fa` executable whose path is baked into the autostart
/// definition. Default: `Platform.resolvedExecutable` (the installed bundle
/// re-executes itself; a source checkout passes the VM + `bin/fah.dart`
/// through [FaExecutableArgsResolver]).
typedef FaExecutableResolver = String Function();

/// Resolves the arguments that precede `connector run` when the resolved
/// `fa` executable needs a launcher (source checkout:
/// `[<repo>/bin/fah.dart]` for `dart bin/fah.dart connector run`).
/// Default: none.
typedef FaExecutableArgsResolver = List<String> Function();

/// Resolves the uid owning the login session (the `<uid>` of the launchd
/// `gui/<uid>` domain). Default: `id -u` through the process runner.
typedef UidResolver = Future<String?> Function();

/// The user service manager that owns the daemon lifecycle on this host.
enum AutoStartServiceManager {
  /// macOS launchd (`~/Library/LaunchAgents`, `gui/<uid>` domain).
  launchd,

  /// Linux systemd user instance (`~/.config/systemd/user`).
  systemd,
}

/// Outcome of [ConnectorAutoStart.installAndStart] /
/// [ConnectorAutoStart.stopAndUninstall]. Sealed: every caller switches
/// over the five cases exhaustively. The methods never throw — every
/// failure is encoded here.
sealed class AutoStartResult {
  /// Const for the subclasses.
  const AutoStartResult();

  /// True when launchd owns the daemon lifecycle after this call (the
  /// `dev.fa.connector` agent is loaded in `gui/<uid>`).
  bool get managedByLaunchd => false;

  /// True when a systemd user unit owns the daemon lifecycle after this
  /// call (`fa-connector.service` enabled and started).
  bool get managedBySystemd => false;

  /// `launchd` or `systemd` when a service manager owns the daemon, null
  /// otherwise.
  AutoStartServiceManager? get serviceManager => null;

  /// Plain-words line for a CLI status/summary.
  @override
  String toString() => 'AutoStartResult';
}

/// The autostart definition was written (or updated) and the daemon was
/// started through the service manager.
final class AutoStartInstalled extends AutoStartResult {
  /// Const; [definitionChanged] tells whether the plist/unit file content
  /// differed from what was on disk (false: the file was already current).
  const AutoStartInstalled(
    this.serviceManager, {
    required this.definitionChanged,
  });

  @override
  final AutoStartServiceManager serviceManager;

  /// Whether the on-disk definition was rewritten by this call.
  final bool definitionChanged;

  @override
  bool get managedByLaunchd =>
      serviceManager == AutoStartServiceManager.launchd;

  @override
  bool get managedBySystemd =>
      serviceManager == AutoStartServiceManager.systemd;

  @override
  String toString() =>
      'installed ($serviceManager, definition '
      '${definitionChanged ? 'updated' : 'unchanged'})';
}

/// The service manager already had the daemon loaded and the on-disk
/// definition was current — nothing was restarted.
/// The already-loaded managed daemon was explicitly restarted, for example
/// after `fa update` replaced its executable without changing the plist.
final class AutoStartRestarted extends AutoStartResult {
  /// Const.
  const AutoStartRestarted(this.serviceManager);

  @override
  final AutoStartServiceManager serviceManager;

  @override
  bool get managedByLaunchd =>
      serviceManager == AutoStartServiceManager.launchd;

  @override
  bool get managedBySystemd =>
      serviceManager == AutoStartServiceManager.systemd;

  @override
  String toString() => 'restarted ($serviceManager)';
}

final class AutoStartAlreadyRunning extends AutoStartResult {
  /// Const.
  const AutoStartAlreadyRunning(this.serviceManager);

  @override
  final AutoStartServiceManager serviceManager;

  @override
  bool get managedByLaunchd =>
      serviceManager == AutoStartServiceManager.launchd;

  @override
  bool get managedBySystemd =>
      serviceManager == AutoStartServiceManager.systemd;

  @override
  String toString() => 'already running ($serviceManager)';
}

/// The autostart definition was removed and the daemon unloaded.
final class AutoStartUninstalled extends AutoStartResult {
  /// Const; [wasInstalled] is false when there was nothing to remove
  /// (the call is idempotent).
  const AutoStartUninstalled({required this.wasInstalled});

  /// Whether a definition file existed before this call.
  final bool wasInstalled;

  @override
  String toString() =>
      wasInstalled ? 'uninstalled' : 'not installed (nothing to remove)';
}

/// This host has no supported user service manager ([reason] says which
/// one is missing); nothing was written and no daemon was started.
final class AutoStartUnsupported extends AutoStartResult {
  /// Const.
  const AutoStartUnsupported(this.reason);

  /// One-line, plain-words explanation.
  final String reason;

  @override
  String toString() => 'unsupported: $reason';
}

/// The service manager refused (non-zero exit, missing binary, unwritable
/// file). [error] carries the command, exit code and stderr. The daemon
/// may still be runnable by hand with `fa connector run`.
final class AutoStartFailed extends AutoStartResult {
  /// Const.
  const AutoStartFailed(this.error);

  /// One-line diagnosis: command, exit code, stderr (never a stack trace).
  final String error;

  @override
  String toString() => 'failed: $error';
}

/// The read-only `fa network status` row for the persisted autostart
/// definition (gh-2605): what launchd/systemd WOULD start at the next
/// login — never a claim that the service is running (the live daemon has
/// its own `connector:` line) and never a version-stamp payload. `manager`
/// null = unsupported host.
String networkAutostartStatusLine(
  AutoStartServiceManager? manager, {
  required bool installed,
}) => switch ((manager, installed)) {
  (AutoStartServiceManager.launchd, true) =>
    'autostart: launchd ${ConnectorAutoStart.launchdLabel}',
  (AutoStartServiceManager.systemd, true) =>
    'autostart: systemd ${ConnectorAutoStart.systemdUnitName}',
  (AutoStartServiceManager.launchd, false) ||
  (AutoStartServiceManager.systemd, false) => 'autostart: not installed',
  (null, _) => 'autostart: unsupported',
};

/// Registers the Machine Connector daemon (`fa connector run`) with the
/// user's service manager so it starts at login and is restarted whenever
/// it exits. Platform effects are all behind seams — see the library docs.
///
/// Idempotent by design (the `fa network login` path calls it on every
/// login): an unchanged definition file is not rewritten and a loaded
/// agent is not re-bootstrapped; a CHANGED definition (e.g. `fa` moved
/// after an upgrade) is reloaded so the running daemon follows it.
final class ConnectorAutoStart {
  /// Builds the handle for the daemon's home [homeDirectory] (`~`).
  ///
  /// Seams (all optional, all resolved eagerly so a test can pass fakes
  /// for every effect):
  /// * [runProcess] — `Process.run`-shaped runner (default [Process.run]);
  /// * [faExecutable] / [faExecutableArgs] — what `ProgramArguments`
  ///   starts (default `Platform.resolvedExecutable`, no prefix args);
  /// * [uidResolver] — login-session uid (default `id -u` through
  ///   [runProcess]);
  /// * [sleep] — the pause between `launchctl bootstrap` retries
  ///   (default [Future.delayed]);
  /// * [isMacOS] / [isLinux] — platform pair (default [Platform]).
  ConnectorAutoStart({
    required this.homeDirectory,
    ConnectorProcessRunner? runProcess,
    this._faExecutable,
    this._faExecutableArgs,
    this._uidResolver,
    Future<void> Function(Duration)? sleep,
    bool? isMacOS,
    bool? isLinux,
  }) : _runProcess = runProcess ?? Process.run,
       _sleep = sleep ?? Future<void>.delayed,
       _isMacOS = isMacOS ?? Platform.isMacOS,
       _isLinux = isLinux ?? Platform.isLinux;

  /// The daemon's home directory — every path this class writes lives
  /// under it.
  final String homeDirectory;

  /// launchd label (and the plist file stem).
  static const String launchdLabel = 'dev.fa.connector';

  /// systemd user unit name (and the unit file name).
  static const String systemdUnitName = 'fa-connector.service';

  /// How many times `launchctl bootstrap` is attempted when launchd
  /// answers with a transient error right after a `bootout`.
  static const int bootstrapAttempts = 3;

  /// Pause between those attempts.
  static const Duration bootstrapRetryDelay = Duration(milliseconds: 300);

  /// launchd's stderr for the errors worth retrying: EIO "Input/output
  /// error" (5) and EAGAIN "Resource temporarily unavailable" (35) — the
  /// "old instance still going away" answers right after a `bootout`.
  static const List<String> _transientLaunchdErrors = [
    'Input/output error',
    'Resource temporarily unavailable',
  ];

  final ConnectorProcessRunner _runProcess;
  final FaExecutableResolver? _faExecutable;
  final FaExecutableArgsResolver? _faExecutableArgs;
  final UidResolver? _uidResolver;
  final Future<void> Function(Duration) _sleep;
  final bool _isMacOS;
  final bool _isLinux;

  /// The daemon log both service managers redirect stdout/stderr into —
  /// the same file `fa connector run` appends its diagnostics to.
  File get logFile => File('$homeDirectory/.fah/logs/connector.log');

  /// `~/Library/LaunchAgents/dev.fa.connector.plist` under [homeDirectory].
  File get launchdPlist =>
      File('$homeDirectory/Library/LaunchAgents/$launchdLabel.plist');

  /// `~/.config/systemd/user/fa-connector.service` under [homeDirectory].
  File get systemdUnitFile =>
      File('$homeDirectory/.config/systemd/user/$systemdUnitName');

  /// The service manager this host uses, null when unsupported — the
  /// platform pair alone decides (no process is spawned).
  AutoStartServiceManager? get serviceManager {
    if (_isMacOS) return AutoStartServiceManager.launchd;
    if (_isLinux) return AutoStartServiceManager.systemd;
    return null;
  }

  /// Whether the autostart definition file exists on disk. Never throws.
  bool get isInstalled => serviceManager == AutoStartServiceManager.launchd
      ? launchdPlist.existsSync()
      : serviceManager == AutoStartServiceManager.systemd
      ? systemdUnitFile.existsSync()
      : false;

  /// What the service manager executes: `[faExecutable, ...faExecutableArgs,
  /// 'connector', 'run']` — one argument per array item, so paths with
  /// spaces need no shell quoting.
  List<String> get programArguments => [
    _faExecutable?.call() ?? Platform.resolvedExecutable,
    ...?_faExecutableArgs?.call(),
    'connector',
    'run',
  ];

  /// The launchd agent definition for this host (the exact bytes written
  /// to [launchdPlist]): `KeepAlive` + `RunAtLoad`, stdout/stderr appended
  /// to [logFile], `ProcessType` Background.
  String buildLaunchdPlist() {
    final args = programArguments
        .map(_xml)
        .map((a) => '    <string>$a</string>');
    return '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0">\n'
        '<dict>\n'
        '  <key>Label</key>\n'
        '  <string>$launchdLabel</string>\n'
        '  <key>ProgramArguments</key>\n'
        '  <array>\n'
        '${args.join('\n')}\n'
        '  </array>\n'
        '  <key>KeepAlive</key>\n'
        '  <true/>\n'
        '  <key>RunAtLoad</key>\n'
        '  <true/>\n'
        '  <key>ProcessType</key>\n'
        '  <string>Background</string>\n'
        '  <key>StandardOutPath</key>\n'
        '  <string>${_xml(logFile.path)}</string>\n'
        '  <key>StandardErrorPath</key>\n'
        '  <string>${_xml(logFile.path)}</string>\n'
        '</dict>\n'
        '</plist>\n';
  }

  /// The systemd user unit for this host (the exact bytes written to
  /// [systemdUnitFile]): `Restart=always`, stdout/stderr appended to
  /// [logFile], installed into `default.target`. `ExecStart` items are
  /// C-style quoted for systemd's command parser; the `append:` log paths
  /// go in verbatim — systemd does not unquote `StandardOutput=`.
  String buildSystemdUnit() {
    return '[Unit]\n'
        'Description=fa Machine Connector daemon (keeps this machine on '
        'the fa network)\n'
        'After=network-online.target\n'
        'Wants=network-online.target\n'
        '\n'
        '[Service]\n'
        'Type=simple\n'
        'ExecStart=${programArguments.map(_unitQuote).join(' ')}\n'
        'Restart=always\n'
        'RestartSec=10\n'
        'StandardOutput=append:${logFile.path}\n'
        'StandardError=append:${logFile.path}\n'
        '\n'
        '[Install]\n'
        'WantedBy=default.target\n';
  }

  /// Writes the autostart definition (skipped when unchanged) and starts
  /// the daemon through the service manager. Idempotent — see the class
  /// docs. Never throws.
  Future<AutoStartResult> installAndStart() async {
    try {
      switch (serviceManager) {
        case AutoStartServiceManager.launchd:
          return await _installLaunchd();
        case AutoStartServiceManager.systemd:
          return await _installSystemd();
        case null:
          return const AutoStartUnsupported(
            'connector autostart is available on macOS (launchd) and Linux '
            '(systemd --user) only',
          );
      }
    } on Object catch (e) {
      return AutoStartFailed('autostart setup failed: $e');
    }
  }

  /// Unloads the daemon from the service manager and removes the autostart
  /// definition. Idempotent: nothing installed → [AutoStartUninstalled]
  /// with `wasInstalled: false`. Never throws.
  Future<AutoStartResult> stopAndUninstall() async {
    try {
      switch (serviceManager) {
        case AutoStartServiceManager.launchd:
          return await _uninstallLaunchd();
        case AutoStartServiceManager.systemd:
          return await _uninstallSystemd();
        case null:
          return const AutoStartUnsupported(
            'connector autostart is available on macOS (launchd) and Linux '
            '(systemd --user) only',
          );
      }
    } on Object catch (e) {
      return AutoStartFailed('autostart removal failed: $e');
    }
  }

  /// Whether the service manager currently has the daemon loaded/active
  /// (`launchctl print gui/<uid>/dev.fa.connector`, `systemctl --user
  /// is-active`). False on unsupported hosts and on any error. Never
  /// throws — a probe for `fa connector status`.
  Future<bool> isServiceActive() async {
    try {
      switch (serviceManager) {
        case AutoStartServiceManager.launchd:
          final uid = await _resolveUid();
          if (uid == null) return false;
          return (await _launchctlPrint('gui/$uid')).ok;
        case AutoStartServiceManager.systemd:
          return (await _systemctl('is-active')).ok;
        case null:
          return false;
      }
    } on Object {
      return false;
    }
  }

  /// Restarts an installed AND currently active managed daemon after its
  /// executable was replaced. Returns null when there is no managed active
  /// service (an intentionally stopped daemon stays stopped); failures are
  /// values, never exceptions.
  Future<AutoStartResult?> restartIfActive() async {
    try {
      switch (serviceManager) {
        case AutoStartServiceManager.launchd:
          return await _restartLaunchdIfActive();
        case AutoStartServiceManager.systemd:
          return await _restartSystemdIfActive();
        case null:
          return null;
      }
    } on Object catch (e) {
      return AutoStartFailed('connector restart failed: $e');
    }
  }

  /// launchd branch of [restartIfActive]: kickstart the loaded agent.
  Future<AutoStartResult?> _restartLaunchdIfActive() async {
    if (!isInstalled) return null;
    final uid = await _resolveUid();
    if (uid == null) {
      return const AutoStartFailed(
        'cannot resolve the login session uid for connector restart',
      );
    }
    final domain = 'gui/$uid';
    if (!(await _launchctlPrint(domain)).ok) return null;
    final restart = await _run('launchctl', [
      'kickstart',
      '-k',
      '$domain/$launchdLabel',
    ]);
    if (restart.ok) {
      return const AutoStartRestarted(AutoStartServiceManager.launchd);
    }
    return AutoStartFailed(
      'launchctl kickstart -k $domain/$launchdLabel failed '
      '(exit ${restart.exitCode}): ${restart.describeError()}',
    );
  }

  /// systemd branch of [restartIfActive]: restart the user unit.
  Future<AutoStartResult?> _restartSystemdIfActive() async {
    if (!isInstalled) return null;
    if (!(await _systemctl('is-active')).ok) return null;
    final restart = await _systemctl('restart');
    if (restart.ok) {
      return const AutoStartRestarted(AutoStartServiceManager.systemd);
    }
    return AutoStartFailed(
      'systemctl --user restart $systemdUnitName failed '
      '(exit ${restart.exitCode}): ${restart.describeError()}',
    );
  }

  // ── launchd ────────────────────────────────────────────────────────────

  Future<AutoStartResult> _installLaunchd() async {
    final notAbsolute = _executableNotAbsolute();
    if (notAbsolute != null) return AutoStartFailed(notAbsolute);
    final uid = await _resolveUid();
    if (uid == null) {
      return const AutoStartFailed(
        'cannot resolve the login session uid (`id -u` failed)',
      );
    }
    final domain = 'gui/$uid';
    final plist = launchdPlist;
    final changed = await _writeIfChanged(plist, buildLaunchdPlist());
    final loaded = await _launchctlPrint(domain);
    if (loaded.ok && !changed) {
      return const AutoStartAlreadyRunning(AutoStartServiceManager.launchd);
    }
    // Unload first (ignored when nothing is loaded) so a changed plist is
    // re-read — `bootstrap` alone never reloads a loaded service.
    await _run('launchctl', ['bootout', domain, plist.path]);
    for (var attempt = 1; ; attempt++) {
      final r = await _run('launchctl', ['bootstrap', domain, plist.path]);
      if (r.ok) {
        return AutoStartInstalled(
          AutoStartServiceManager.launchd,
          definitionChanged: changed,
        );
      }
      if ((await _launchctlPrint(domain)).ok) {
        // A concurrent installer (another `fa network login`) won the
        // race — the agent IS loaded, which is the goal.
        return const AutoStartAlreadyRunning(AutoStartServiceManager.launchd);
      }
      final text = '${r.stderrText} ${r.stdoutText}';
      final transient =
          attempt < bootstrapAttempts &&
          (_transientLaunchdErrors.any(text.contains));
      if (!transient) {
        return AutoStartFailed(
          'launchctl bootstrap $domain ${plist.path} failed: '
          '${r.describeError()}',
        );
      }
      // Right after a bootout launchd can answer EIO/EAGAIN while the old
      // instance is still going away — retry.
      await _sleep(bootstrapRetryDelay);
    }
  }

  Future<AutoStartResult> _uninstallLaunchd() async {
    final plist = launchdPlist;
    final existed = plist.existsSync();
    // Failure is fine: nothing loaded, already gone — or the uid could not
    // be resolved at all (then the agent dies with the next login anyway).
    final uid = await _resolveUid();
    if (uid != null) {
      await _run('launchctl', ['bootout', 'gui/$uid', plist.path]);
    }
    if (existed) await plist.delete();
    return AutoStartUninstalled(wasInstalled: existed);
  }

  Future<_Run> _launchctlPrint(String domain) =>
      _run('launchctl', ['print', '$domain/$launchdLabel']);

  // ── systemd ────────────────────────────────────────────────────────────

  /// Markers `systemctl --user` prints when there is no systemd user
  /// session to talk to (not a failure of ours — unsupported, like macOS
  /// without launchd).
  static const List<String> _noUserSessionMarkers = [
    'Failed to connect to bus',
    'No medium found',
    'System has not been booted with systemd',
    'Transport endpoint is not connected',
    'DBUS_SESSION_BUS_ADDRESS',
  ];

  Future<AutoStartResult> _installSystemd() async {
    final notAbsolute = _executableNotAbsolute();
    if (notAbsolute != null) return AutoStartFailed(notAbsolute);
    // Probe BEFORE writing: without a user session nothing may be left
    // behind (WSL without systemd, containers, SSH without pam_systemd).
    final active = await _systemctl('is-active');
    final noSession = _noUserSession(active);
    if (noSession != null) return AutoStartUnsupported(noSession);
    final wasActive = active.ok;
    final existed = systemdUnitFile.existsSync();
    final changed = await _writeIfChanged(systemdUnitFile, buildSystemdUnit());
    if (wasActive && !changed) {
      return const AutoStartAlreadyRunning(AutoStartServiceManager.systemd);
    }
    if (changed) await _systemctl('daemon-reload', withUnit: false);
    final enable = await _systemctl('enable', extra: ['--now']);
    final enableOutcome = await _enableOutcome(
      enable,
      changed: changed,
      existed: existed,
    );
    if (enableOutcome != null) return enableOutcome;
    final restartOutcome = await _restartIfChanged(
      changed: changed,
      wasActive: wasActive,
    );
    if (restartOutcome != null) return restartOutcome;
    return AutoStartInstalled(
      AutoStartServiceManager.systemd,
      definitionChanged: changed,
    );
  }

  /// `enable --now` that found no user session after all (the unit just
  /// created is removed) or failed; null when it went through.
  Future<AutoStartResult?> _enableOutcome(
    _Run enable, {
    required bool changed,
    required bool existed,
  }) async {
    final refused = _noUserSession(enable);
    if (refused != null) {
      // The probe passed but `enable` found no session after all — do not
      // leave a unit behind that nothing can ever start.
      if (changed && !existed) await _deleteQuietly(systemdUnitFile);
      return AutoStartUnsupported(refused);
    }
    if (!enable.ok) {
      return AutoStartFailed(
        'systemctl --user enable --now $systemdUnitName failed '
        '(exit ${enable.exitCode}): ${enable.describeError()}',
      );
    }
    return null;
  }

  /// A changed definition on an active unit needs a restart; null when
  /// nothing is to do or the restart went through.
  Future<AutoStartResult?> _restartIfChanged({
    required bool changed,
    required bool wasActive,
  }) async {
    if (!(changed && wasActive)) return null;
    final restart = await _systemctl('restart');
    if (restart.ok) return null;
    return AutoStartFailed(
      'systemctl --user restart $systemdUnitName failed '
      '(exit ${restart.exitCode}): ${restart.describeError()}',
    );
  }

  Future<AutoStartResult> _uninstallSystemd() async {
    final unit = systemdUnitFile;
    final existed = unit.existsSync();
    // Failures are fine: no session, nothing enabled, already stopped.
    await _systemctl('disable', extra: ['--now']);
    if (existed) await unit.delete();
    await _systemctl('daemon-reload', withUnit: false);
    return AutoStartUninstalled(wasInstalled: existed);
  }

  /// `systemctl --user <verb> [extra…] [fa-connector.service]` —
  /// `daemon-reload` takes no unit ([withUnit] false).
  Future<_Run> _systemctl(
    String verb, {
    List<String> extra = const [],
    bool withUnit = true,
  }) => _run('systemctl', [
    '--user',
    verb,
    ...extra,
    if (withUnit) systemdUnitName,
  ]);

  /// The unsupported reason when [r] says "no systemd user session", null
  /// when it is a normal outcome.
  String? _noUserSession(_Run r) {
    if (r.ok) return null;
    if (r.result == null) {
      return 'systemctl --user is not available on this host: '
          '${r.errorText}';
    }
    final text = '${r.stderrText} ${r.stdoutText}';
    for (final marker in _noUserSessionMarkers) {
      if (text.contains(marker)) {
        return 'no systemd user session on this host '
            '(systemctl --user: ${r.describeError()})';
      }
    }
    return null;
  }

  // ── shared ─────────────────────────────────────────────────────────────

  /// Null when [programArguments] starts with an absolute path — what both
  /// launchd (`ProgramArguments`) and systemd (`ExecStart`) require, since
  /// neither searches the user's PATH; otherwise the failure text.
  String? _executableNotAbsolute() {
    final exe = programArguments.first;
    if (exe.startsWith('/')) return null;
    return 'the fa executable must be an absolute path for the service '
        'manager (resolved "$exe"); install fa or pass a resolver that '
        'returns the full path';
  }

  /// Best-effort removal of a definition file this call created.
  Future<void> _deleteQuietly(File file) async {
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException {
      // Nothing more to do — the caller already reports the real problem.
    }
  }

  Future<String?> _resolveUid() async {
    final injected = _uidResolver;
    if (injected != null) return injected();
    final r = await _run('id', ['-u']);
    final text = r.stdoutText.trim();
    return r.ok && int.tryParse(text) != null ? text : null;
  }

  /// Runs through the seam; never throws (an exception becomes a _Run
  /// with [result] null and [error] set).
  Future<_Run> _run(String executable, List<String> arguments) async {
    try {
      return _Run.withResult(
        await _runProcess(executable, arguments),
        executable,
        arguments,
      );
    } on Object catch (e) {
      return _Run.withError(e, executable, arguments);
    }
  }

  /// Writes [content] to [file] (atomic tmp+rename), creating parents.
  /// False when the file already held exactly [content].
  Future<bool> _writeIfChanged(File file, String content) async {
    String existing;
    try {
      existing = await file.readAsString();
    } on FileSystemException {
      existing = '';
    }
    if (existing == content) return false;
    await file.parent.create(recursive: true);
    final name = file.uri.pathSegments.last;
    final tmp = File('${file.parent.path}/.$name.tmp');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(file.path);
    return true;
  }

  static String _xml(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  /// systemd `ExecStart=` quoting: bare when plain, C-style `"…"` when
  /// it has whitespace or the quoting characters themselves.
  ///
  /// `%` is doubled first: systemd expands `%n`-style specifiers inside
  /// `ExecStart` even when the word is quoted, so a path containing `%`
  /// would otherwise be rewritten at start (review #2593).
  static String _unitQuote(String s) {
    final escaped = s.replaceAll('%', '%%');
    if (RegExp(r'^[A-Za-z0-9@%+=:,./\-_]+$').hasMatch(escaped)) return escaped;
    return '"${escaped.replaceAll('\\', r'\\').replaceAll('"', r'\"')}"';
  }
}

/// One process-runner outcome: either a [ProcessResult] or the thrown
/// [error] — so callers branch on `ok`/`exitCode` and never on exceptions.
final class _Run {
  _Run.withResult(ProcessResult this.result, this.executable, this.arguments)
    : error = null;

  _Run.withError(Object this.error, this.executable, this.arguments)
    : result = null;

  final ProcessResult? result;
  final Object? error;
  final String executable;
  final List<String> arguments;

  bool get ok => result != null && result!.exitCode == 0;

  int? get exitCode => result?.exitCode;

  String get stdoutText => _text(result?.stdout);

  String get stderrText => _text(result?.stderr);

  String get errorText => error == null ? '' : '$error';

  /// `<exe> <args…> (exit N): <stderr or exception>` — one line.
  String describeError() {
    final cmd = [executable, ...arguments].join(' ');
    final detail = errorText.isNotEmpty
        ? errorText
        : (stderrText.isNotEmpty ? stderrText : stdoutText).trim();
    return '$cmd (exit ${exitCode ?? 'signal'}): ${_oneLine(detail)}';
  }

  static String _text(Object? stream) {
    if (stream == null) return '';
    if (stream is String) return stream;
    if (stream is List<int>) return utf8.decode(stream, allowMalformed: true);
    return '$stream';
  }

  static String _oneLine(String s) {
    final flat = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 300 ? flat : '${flat.substring(0, 300)}…';
  }
}
