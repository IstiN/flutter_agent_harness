// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Unit tests for the connector autostart (issue #2592, the 2026-12-03
/// incident): the launchd plist / systemd user unit bytes, the
/// `launchctl`/`systemctl` command sequences, idempotency, removal, the
/// unsupported platforms and the failure paths — everything through the
/// process-runner seam, so nothing is ever spawned and only a temporary
/// home directory is touched.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  late Directory home;
  late _FakeRunner runner;
  late List<Duration> sleeps;

  /// Detached daemon spawns (`fa connector run` on Windows) recorded by the
  /// injected spawner — never a real process.
  late List<(String, List<String>)> spawns;

  setUp(() async {
    home = await Directory.systemTemp.createTemp('fa_autostart_test_');
    runner = _FakeRunner();
    sleeps = [];
    spawns = [];
  });

  tearDown(() async {
    // Every spawned command must have been scripted — a stray call means
    // the sequence under test changed.
    expect(runner.unexpected, isEmpty);
    if (home.existsSync()) await home.delete(recursive: true);
  });

  /// The handle under test with every effect faked.
  ConnectorAutoStart autostart({
    String fa = '/usr/local/bin/fa',
    List<String> Function()? faArgs,
    bool isMacOS = true,
    bool isLinux = false,
    bool isWindows = false,
    String? uid = '501',
    bool resolveUidWithId = false,
    Object? spawnError,
  }) => ConnectorAutoStart(
    homeDirectory: home.path,
    runProcess: runner.run,
    faExecutable: () => fa,
    faExecutableArgs: faArgs,
    // Omitted → the default `id -u` through the process seam.
    uidResolver: resolveUidWithId ? null : () async => uid,
    sleep: (d) async => sleeps.add(d),
    isMacOS: isMacOS,
    isLinux: isLinux,
    isWindows: isWindows,
    spawnDetached: (exe, args) async {
      if (spawnError != null) throw spawnError;
      spawns.add((exe, args));
    },
  );

  File plist() => File(
    '${home.path}/Library/LaunchAgents/${ConnectorAutoStart.launchdLabel}.plist',
  );
  File unit() => File(
    '${home.path}/.config/systemd/user/${ConnectorAutoStart.systemdUnitName}',
  );
  String logPath() => '${home.path}/.fah/logs/connector.log';

  /// Pre-creates a definition file the way an earlier install would have.
  void writePlist(String content) {
    plist().parent.createSync(recursive: true);
    plist().writeAsStringSync(content);
  }

  void writeUnit(String content) {
    unit().parent.createSync(recursive: true);
    unit().writeAsStringSync(content);
  }

  // ── Windows (gh-2861) helpers ──────────────────────────────────────────

  /// `<home>/AppData/Roaming/…/Startup/dev.fa.connector.cmd`.
  File startupScript() => File(
    '${home.path}/AppData/Roaming/Microsoft/Windows/Start Menu/Programs/'
    'Startup/${ConnectorAutoStart.startupScriptName}',
  );

  void writeStartupScript(String content) {
    startupScript().parent.createSync(recursive: true);
    startupScript().writeAsStringSync(content);
  }

  /// The shared daemon's state file (`connector_daemon_io.dart`).
  File daemonState() => File('${home.path}/.fah/network/connector.json');

  /// Pre-creates a daemon state file the way a running daemon would; the
  /// token is deliberately recognizable — the generated Windows definition
  /// must never carry it.
  void writeDaemonState({
    required int pid,
    String token = 'statefile-token-9',
  }) {
    daemonState().parent.createSync(recursive: true);
    daemonState().writeAsStringSync(
      '{"pid":$pid,"port":7801,"token":"$token","deviceId":"dev-1",'
      '"baseUrl":"https://network.example"}',
    );
  }

  /// The `tasklist /FO CSV` row for [fa] at [pid] (lowercase-insensitive
  /// image-name column), or the no-match answer.
  String tasklistRow(String fa, int pid) =>
      '"${fa.split(RegExp(r'[\\/]')).last}","$pid","Console","1","12,345 K"';

  /// Windows-normalized form of a POSIX-style test path.
  String winPath(String p) => p.replaceAll('/', r'\');

  /// Every detached daemon spawn as `<exe> <args…>` (records with list
  /// fields never compare structurally, so flatten them for expectations).
  List<String> spawnCommands() =>
      spawns.map((s) => '${s.$1} ${s.$2.join(' ')}').toList();

  /// Every `launchctl`/`systemctl` invocation as `<exe> <args…>`.
  List<String> commands() =>
      runner.calls.map((c) => '${c.$1} ${c.$2.join(' ')}').toList();

  group('paths', () {
    test('live under the home directory', () {
      final a = autostart();
      expect(a.launchdPlist.path, plist().path);
      expect(a.systemdUnitFile.path, unit().path);
      expect(a.logFile.path, logPath());
      expect(a.serviceManager, AutoStartServiceManager.launchd);
      expect(a.isInstalled, isFalse);
    });

    test('serviceManager follows the platform pair only', () {
      expect(
        autostart(isMacOS: false, isLinux: true).serviceManager,
        AutoStartServiceManager.systemd,
      );
      expect(autostart(isMacOS: false, isLinux: false).serviceManager, isNull);
      expect(runner.calls, isEmpty);
    });
  });

  group('buildLaunchdPlist', () {
    test(
      'contains label, ProgramArguments, KeepAlive, RunAtLoad, log paths',
      () {
        final plist = autostart().buildLaunchdPlist();
        expect(plist, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
        expect(
          plist,
          contains('<key>Label</key>\n  <string>dev.fa.connector</string>'),
        );
        expect(
          plist,
          contains(
            '<key>ProgramArguments</key>\n  <array>\n'
            '    <string>/usr/local/bin/fa</string>\n'
            '    <string>connector</string>\n'
            '    <string>run</string>\n'
            '  </array>',
          ),
        );
        expect(plist, contains('<key>KeepAlive</key>\n  <true/>'));
        expect(plist, contains('<key>RunAtLoad</key>\n  <true/>'));
        expect(
          plist,
          contains(
            '<key>StandardOutPath</key>\n  <string>${logPath()}</string>',
          ),
        );
        expect(
          plist,
          contains(
            '<key>StandardErrorPath</key>\n  <string>${logPath()}</string>',
          ),
        );
        expect(plist, endsWith('</dict>\n</plist>\n'));
      },
    );

    test('faExecutableArgs precede connector run (source checkout)', () {
      final plist = autostart(
        faArgs: () => ['/repo/bin/fah.dart'],
      ).buildLaunchdPlist();
      expect(
        plist,
        contains(
          '<array>\n'
          '    <string>/usr/local/bin/fa</string>\n'
          '    <string>/repo/bin/fah.dart</string>\n'
          '    <string>connector</string>\n'
          '    <string>run</string>\n',
        ),
      );
    });

    test('XML-escapes paths', () {
      final a = ConnectorAutoStart(
        homeDirectory: '/Users/a&b "<c>"',
        runProcess: runner.run,
        faExecutable: () => '/x/y&z',
        isMacOS: true,
        isLinux: false,
      );
      final plist = a.buildLaunchdPlist();
      expect(plist, contains('<string>/x/y&amp;z</string>'));
      expect(
        plist,
        contains(
          '<string>/Users/a&amp;b &quot;&lt;c&gt;&quot;/.fah/logs/connector.log</string>',
        ),
      );
      expect(plist, isNot(contains('/x/y&z')));
    });
  });

  group('installAndStart on macOS', () {
    test('writes the plist and bootstraps it into gui/<uid>', () async {
      // The default uid resolver: `id -u` through the process seam.
      runner.script('id', [(1, 0, '501', '')]);
      runner.script('launchctl', [
        (1, 113, '', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
      ]);

      final r = await autostart(resolveUidWithId: true).installAndStart();

      expect(
        r,
        isA<AutoStartInstalled>()
            .having(
              (x) => x.serviceManager,
              'manager',
              AutoStartServiceManager.launchd,
            )
            .having((x) => x.definitionChanged, 'changed', isTrue),
      );
      expect(r.managedByLaunchd, isTrue);
      expect(plist().readAsStringSync(), autostart().buildLaunchdPlist());
      expect(plist().parent.existsSync(), isTrue);
      expect(commands(), [
        'id -u',
        'launchctl print gui/501/dev.fa.connector',
        'launchctl bootout gui/501 ${plist().path}',
        'launchctl bootstrap gui/501 ${plist().path}',
      ]);
      expect(sleeps, isEmpty);
    });

    test(
      'idempotent: unchanged plist + loaded agent → nothing rewritten, no bootstrap',
      () async {
        writePlist(autostart().buildLaunchdPlist());
        final old = DateTime.utc(2020);
        plist().setLastModifiedSync(old);
        runner.script('launchctl', [(1, 0, 'loaded', '')]);

        final r = await autostart().installAndStart();

        expect(
          r,
          isA<AutoStartAlreadyRunning>().having(
            (x) => x.serviceManager,
            'manager',
            AutoStartServiceManager.launchd,
          ),
        );
        expect(r.managedByLaunchd, isTrue);
        expect(plist().lastModifiedSync().toUtc(), old);
        expect(commands(), ['launchctl print gui/501/dev.fa.connector']);
        expect(autostart().isInstalled, isTrue);
      },
    );

    test(
      'idempotent: unchanged plist, agent not loaded → bootstrapped, not rewritten',
      () async {
        writePlist(autostart().buildLaunchdPlist());
        final old = DateTime.utc(2020);
        plist().setLastModifiedSync(old);
        runner.script('launchctl', [
          (1, 113, '', 'Could not find service'),
          (1, 0, '', ''), // bootout
          (1, 0, '', ''), // bootstrap
        ]);

        final r = await autostart().installAndStart();

        expect(
          r,
          isA<AutoStartInstalled>().having(
            (x) => x.definitionChanged,
            'changed',
            isFalse,
          ),
        );
        expect(plist().lastModifiedSync().toUtc(), old);
        expect(commands(), [
          'launchctl print gui/501/dev.fa.connector',
          'launchctl bootout gui/501 ${plist().path}',
          'launchctl bootstrap gui/501 ${plist().path}',
        ]);
      },
    );

    test('changed definition while loaded → bootout + bootstrap', () async {
      writePlist(autostart(fa: '/old/fa').buildLaunchdPlist());
      runner.script('launchctl', [
        (1, 0, 'loaded', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
      ]);

      final r = await autostart().installAndStart();

      expect(
        r,
        isA<AutoStartInstalled>().having(
          (x) => x.definitionChanged,
          'changed',
          isTrue,
        ),
      );
      expect(plist().readAsStringSync(), contains('/usr/local/bin/fa'));
      expect(plist().readAsStringSync(), isNot(contains('/old/fa')));
      expect(commands(), [
        'launchctl print gui/501/dev.fa.connector',
        'launchctl bootout gui/501 ${plist().path}',
        'launchctl bootstrap gui/501 ${plist().path}',
      ]);
    });

    test('bootout failure is ignored', () async {
      runner.script('launchctl', [
        (1, 113, '', 'not found'),
        (1, 3, '', 'Boot-out failed'),
        (1, 0, '', ''),
      ]);

      final r = await autostart().installAndStart();

      expect(r, isA<AutoStartInstalled>());
    });

    test(
      'transient bootstrap errors are retried through the sleep seam',
      () async {
        runner.script('launchctl', [
          (1, 113, '', ''),
          (1, 0, '', ''), // bootout ok
          (1, 5, '', 'Bootstrap failed: 5: Input/output error'),
          (1, 113, '', ''), // print: still not loaded
          (1, 35, '', 'Bootstrap failed: 35: Resource temporarily unavailable'),
          (1, 113, '', ''),
          (1, 0, '', ''),
        ]);

        final r = await autostart().installAndStart();

        expect(r, isA<AutoStartInstalled>());
        expect(sleeps, [
          ConnectorAutoStart.bootstrapRetryDelay,
          ConnectorAutoStart.bootstrapRetryDelay,
        ]);
        expect(commands().where((c) => c.contains(' bootstrap ')).length, 3);
      },
    );

    test(
      'bootstrap failing for good → failed with the command and stderr, no throw',
      () async {
        runner.script('launchctl', [
          (1, 113, '', ''),
          (1, 0, '', ''),
          (1, 5, '', 'Input/output error'),
          (1, 113, '', ''),
          (1, 5, '', 'Input/output error'),
          (1, 113, '', ''),
          (1, 78, '', 'Service is disabled'),
          (1, 113, '', ''),
        ]);

        final r = await autostart().installAndStart();

        expect(
          r,
          isA<AutoStartFailed>().having(
            (x) => x.error,
            'error',
            allOf(
              contains('launchctl bootstrap gui/501'),
              contains(plist().path),
              contains('exit 78'),
              contains('Service is disabled'),
            ),
          ),
        );
        expect(r.managedByLaunchd, isFalse);
        // The plist stays: the definition is right, launchd refused it.
        expect(plist().existsSync(), isTrue);
      },
    );

    test(
      'bootstrap that lost the race to a concurrent installer → already running',
      () async {
        runner.script('launchctl', [
          (1, 113, '', ''),
          (1, 0, '', ''),
          (1, 37, '', 'already loaded'),
          (1, 0, 'loaded', ''),
        ]);

        final r = await autostart().installAndStart();

        expect(r, isA<AutoStartAlreadyRunning>());
        expect(sleeps, isEmpty);
      },
    );

    test('uid that cannot be resolved → failed, nothing written', () async {
      runner.script('id', [(1, 1, '', 'id: whoami: cannot find name')]);

      final r = await autostart(resolveUidWithId: true).installAndStart();

      expect(
        r,
        isA<AutoStartFailed>().having((x) => x.error, 'error', contains('uid')),
      );
      expect(plist().existsSync(), isFalse);
      expect(commands(), ['id -u']);
    });

    test('relative fa executable → failed before any effect', () async {
      final r = await autostart(fa: 'fa').installAndStart();

      expect(
        r,
        isA<AutoStartFailed>().having(
          (x) => x.error,
          'error',
          contains('absolute path'),
        ),
      );
      expect(plist().existsSync(), isFalse);
      expect(runner.calls, isEmpty);
    });

    test('a throwing process runner → failed, no throw', () async {
      final r = await ConnectorAutoStart(
        homeDirectory: home.path,
        runProcess: (exe, args) async =>
            throw const ProcessException('launchctl', [], 'not found', 127),
        faExecutable: () => '/usr/local/bin/fa',
        uidResolver: () async => '501',
        sleep: (d) async {},
        isMacOS: true,
        isLinux: false,
      ).installAndStart();

      expect(
        r,
        isA<AutoStartFailed>().having(
          (x) => x.error,
          'error',
          contains('launchctl'),
        ),
      );
      expect(
        plist().existsSync(),
        isTrue,
        reason: 'the definition itself was written',
      );
    });

    test('unwritable definition → failed, no throw', () async {
      // A file where the directory should be makes create() fail.
      File('${home.path}/Library').writeAsStringSync('not a directory');
      runner.script('launchctl', []);

      final r = await autostart().installAndStart();

      expect(r, isA<AutoStartFailed>());
    });
  });

  group('stopAndUninstall on macOS', () {
    test('bootout + delete the plist', () async {
      writePlist(autostart().buildLaunchdPlist());
      runner.script('launchctl', [(1, 0, '', '')]);

      final r = await autostart().stopAndUninstall();

      expect(
        r,
        isA<AutoStartUninstalled>().having(
          (x) => x.wasInstalled,
          'wasInstalled',
          isTrue,
        ),
      );
      expect(plist().existsSync(), isFalse);
      expect(commands(), ['launchctl bootout gui/501 ${plist().path}']);
    });

    test('bootout failure does not keep the file', () async {
      writePlist(autostart().buildLaunchdPlist());
      runner.script('launchctl', [(1, 3, '', 'Boot-out failed')]);

      final r = await autostart().stopAndUninstall();

      expect(
        r,
        isA<AutoStartUninstalled>().having(
          (x) => x.wasInstalled,
          'wasInstalled',
          isTrue,
        ),
      );
      expect(plist().existsSync(), isFalse);
    });

    test('unresolvable uid still removes the file', () async {
      writePlist(autostart().buildLaunchdPlist());
      runner.script('id', [(1, 1, '', 'boom')]);

      final r = await autostart(resolveUidWithId: true).stopAndUninstall();

      expect(
        r,
        isA<AutoStartUninstalled>().having(
          (x) => x.wasInstalled,
          'wasInstalled',
          isTrue,
        ),
      );
      expect(plist().existsSync(), isFalse);
      expect(commands(), ['id -u']);
    });

    test('idempotent: nothing installed → wasInstalled false', () async {
      runner.script('launchctl', [(1, 113, '', 'Could not find service')]);

      final r = await autostart().stopAndUninstall();

      expect(
        r,
        isA<AutoStartUninstalled>().having(
          (x) => x.wasInstalled,
          'wasInstalled',
          isFalse,
        ),
      );
      expect(plist().existsSync(), isFalse);
      // bootout still runs: an agent can outlive a definition file that
      // was deleted by hand.
      expect(commands(), ['launchctl bootout gui/501 ${plist().path}']);
    });
  });

  group('buildSystemdUnit', () {
    test(
      'a % in the executable path is doubled (ExecStart specifier escape)',
      () {
        final unitText = autostart(
          fa: '/opt/fa %20 bin/fa',
          isMacOS: false,
          isLinux: true,
        ).buildSystemdUnit();
        expect(
          unitText,
          contains(r'ExecStart="/opt/fa %%20 bin/fa" connector run'),
        );
      },
    );

    test(
      'contains ExecStart, Restart=always, append log paths, default.target',
      () {
        final unitText = autostart(
          isMacOS: false,
          isLinux: true,
        ).buildSystemdUnit();
        expect(unitText, startsWith('[Unit]\n'));
        expect(
          unitText,
          contains('ExecStart=/usr/local/bin/fa connector run\n'),
        );
        expect(unitText, contains('Restart=always\n'));
        expect(unitText, contains('StandardOutput=append:${logPath()}\n'));
        expect(unitText, contains('StandardError=append:${logPath()}\n'));
        expect(unitText, contains('[Install]\nWantedBy=default.target\n'));
      },
    );

    test(
      'quotes ExecStart items C-style, keeps the append: paths verbatim',
      () {
        final unitText = ConnectorAutoStart(
          homeDirectory: '/home/john doe',
          runProcess: runner.run,
          faExecutable: () => '/opt/fa bin/fa',
          isMacOS: false,
          isLinux: true,
        ).buildSystemdUnit();
        expect(
          unitText,
          contains('ExecStart="/opt/fa bin/fa" connector run\n'),
        );
        expect(
          unitText,
          contains(
            'StandardOutput=append:/home/john doe/.fah/logs/connector.log\n',
          ),
        );
        expect(unitText, isNot(contains('append:"')));
      },
    );
  });

  group('installAndStart on Linux', () {
    test('writes the unit, daemon-reload, enable --now', () async {
      runner.script('systemctl', [
        (1, 3, 'inactive', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
      ]);

      final r = await autostart(
        isMacOS: false,
        isLinux: true,
      ).installAndStart();

      expect(
        r,
        isA<AutoStartInstalled>()
            .having(
              (x) => x.serviceManager,
              'manager',
              AutoStartServiceManager.systemd,
            )
            .having((x) => x.definitionChanged, 'changed', isTrue),
      );
      expect(r.managedBySystemd, isTrue);
      expect(r.managedByLaunchd, isFalse);
      expect(
        unit().readAsStringSync(),
        autostart(isMacOS: false, isLinux: true).buildSystemdUnit(),
      );
      expect(commands(), [
        'systemctl --user is-active fa-connector.service',
        'systemctl --user daemon-reload',
        'systemctl --user enable --now fa-connector.service',
      ]);
    });

    test('active + unchanged → already running, no enable', () async {
      final a = autostart(isMacOS: false, isLinux: true);
      writeUnit(a.buildSystemdUnit());
      final old = DateTime.utc(2020);
      unit().setLastModifiedSync(old);
      runner.script('systemctl', [(1, 0, 'active', '')]);

      final r = await a.installAndStart();

      expect(
        r,
        isA<AutoStartAlreadyRunning>().having(
          (x) => x.serviceManager,
          'manager',
          AutoStartServiceManager.systemd,
        ),
      );
      expect(unit().lastModifiedSync().toUtc(), old);
      expect(commands(), ['systemctl --user is-active fa-connector.service']);
    });

    test('changed definition while active → enable --now + restart', () async {
      final a = autostart(isMacOS: false, isLinux: true);
      writeUnit(
        a.buildSystemdUnit().replaceFirst('/usr/local/bin/fa', '/old/fa'),
      );
      runner.script('systemctl', [
        (1, 0, 'active', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
      ]);

      final r = await a.installAndStart();

      expect(
        r,
        isA<AutoStartInstalled>().having(
          (x) => x.definitionChanged,
          'changed',
          isTrue,
        ),
      );
      expect(unit().readAsStringSync(), a.buildSystemdUnit());
      expect(commands(), [
        'systemctl --user is-active fa-connector.service',
        'systemctl --user daemon-reload',
        'systemctl --user enable --now fa-connector.service',
        'systemctl --user restart fa-connector.service',
      ]);
    });

    test('restart failing after a changed definition → failed', () async {
      final a = autostart(isMacOS: false, isLinux: true);
      writeUnit('ExecStart=/old/fa');
      runner.script('systemctl', [
        (1, 0, 'active', ''),
        (1, 0, '', ''),
        (1, 0, '', ''),
        (1, 1, '', 'Job failed'),
      ]);

      final r = await a.installAndStart();

      expect(
        r,
        isA<AutoStartFailed>().having(
          (x) => x.error,
          'error',
          allOf(
            contains('systemctl --user restart fa-connector.service'),
            contains('Job failed'),
          ),
        ),
      );
    });

    test('no systemd user session → unsupported, nothing written', () async {
      runner.script('systemctl', [
        (1, 1, '', 'Failed to connect to bus: No medium found'),
      ]);

      final r = await autostart(
        isMacOS: false,
        isLinux: true,
      ).installAndStart();

      expect(
        r,
        isA<AutoStartUnsupported>().having(
          (x) => x.reason,
          'reason',
          contains('no systemd user session'),
        ),
      );
      expect(unit().existsSync(), isFalse);
      expect(commands(), ['systemctl --user is-active fa-connector.service']);
    });

    test('systemctl missing → unsupported, nothing written', () async {
      runner.script('systemctl', [
        () => throw const ProcessException(
          'systemctl',
          ['--user', 'is-active', 'fa-connector.service'],
          'not found',
          127,
        ),
      ]);

      final r = await autostart(
        isMacOS: false,
        isLinux: true,
      ).installAndStart();

      expect(
        r,
        isA<AutoStartUnsupported>().having(
          (x) => x.reason,
          'reason',
          contains('not available'),
        ),
      );
      expect(unit().existsSync(), isFalse);
    });

    test(
      'enable --now finding no session after the probe → unsupported, unit removed',
      () async {
        runner.script('systemctl', [
          (1, 3, 'inactive', ''),
          (1, 0, '', ''),
          (1, 1, '', 'System has not been booted with systemd'),
        ]);

        final r = await autostart(
          isMacOS: false,
          isLinux: true,
        ).installAndStart();

        expect(r, isA<AutoStartUnsupported>());
        expect(
          unit().existsSync(),
          isFalse,
          reason: 'nothing can ever start it',
        );
      },
    );

    test(
      'enable --now refused for another reason → failed, no throw',
      () async {
        runner.script('systemctl', [
          (1, 3, 'inactive', ''),
          (1, 0, '', ''),
          (1, 1, '', 'Access denied'),
        ]);

        final r = await autostart(
          isMacOS: false,
          isLinux: true,
        ).installAndStart();

        expect(
          r,
          isA<AutoStartFailed>().having(
            (x) => x.error,
            'error',
            allOf(
              contains('systemctl --user enable --now fa-connector.service'),
              contains('Access denied'),
            ),
          ),
        );
        expect(unit().existsSync(), isTrue);
      },
    );

    test('relative fa executable → failed before any effect', () async {
      final r = await autostart(
        isMacOS: false,
        isLinux: true,
        fa: 'fa',
      ).installAndStart();

      expect(
        r,
        isA<AutoStartFailed>().having(
          (x) => x.error,
          'error',
          contains('absolute path'),
        ),
      );
      expect(unit().existsSync(), isFalse);
      expect(runner.calls, isEmpty);
    });
  });

  group('stopAndUninstall on Linux', () {
    test('disable --now, remove the unit, daemon-reload', () async {
      final a = autostart(isMacOS: false, isLinux: true);
      writeUnit(a.buildSystemdUnit());
      runner.script('systemctl', [(1, 0, '', ''), (1, 0, '', '')]);

      final r = await a.stopAndUninstall();

      expect(
        r,
        isA<AutoStartUninstalled>().having(
          (x) => x.wasInstalled,
          'wasInstalled',
          isTrue,
        ),
      );
      expect(unit().existsSync(), isFalse);
      expect(commands(), [
        'systemctl --user disable --now fa-connector.service',
        'systemctl --user daemon-reload',
      ]);
    });

    test(
      'disable failing is fine; nothing installed → wasInstalled false',
      () async {
        runner.script('systemctl', [
          (1, 1, '', 'Failed to connect to bus'),
          (1, 1, '', 'Failed to connect to bus'),
        ]);

        final r = await autostart(
          isMacOS: false,
          isLinux: true,
        ).stopAndUninstall();

        expect(
          r,
          isA<AutoStartUninstalled>().having(
            (x) => x.wasInstalled,
            'wasInstalled',
            isFalse,
          ),
        );
      },
    );
  });

  group('unsupported platforms', () {
    test(
      'both operations → unsupported with a reason, no process, no file',
      () async {
        final a = autostart(isMacOS: false, isLinux: false);

        final install = await a.installAndStart();
        final stop = await a.stopAndUninstall();

        expect(
          install,
          isA<AutoStartUnsupported>().having(
            (x) => x.reason,
            'reason',
            isNotEmpty,
          ),
        );
        expect(stop, isA<AutoStartUnsupported>());
        expect(install.managedByLaunchd, isFalse);
        expect(install.managedBySystemd, isFalse);
        expect(await a.isServiceActive(), isFalse);
        expect(runner.calls, isEmpty);
        expect(plist().existsSync(), isFalse);
        expect(unit().existsSync(), isFalse);
      },
    );
  });

  group('isServiceActive', () {
    test('launchd: print exit code decides', () async {
      runner.script('launchctl', [(1, 0, 'loaded', '')]);
      expect(await autostart().isServiceActive(), isTrue);
      runner.script('launchctl', [(1, 113, '', 'Could not find service')]);
      expect(await autostart().isServiceActive(), isFalse);
    });

    test('launchd: unresolvable uid or a throwing runner → false', () async {
      runner.script('id', [(1, 1, '', '')]);
      expect(
        await autostart(resolveUidWithId: true).isServiceActive(),
        isFalse,
      );
      final r = await ConnectorAutoStart(
        homeDirectory: home.path,
        runProcess: (exe, args) async => throw StateError('boom'),
        faExecutable: () => '/usr/local/bin/fa',
        isMacOS: true,
        isLinux: false,
      ).isServiceActive();
      expect(r, isFalse);
    });

    test('systemd: is-active exit code decides', () async {
      runner.script('systemctl', [(1, 0, 'active', '')]);
      expect(
        await autostart(isMacOS: false, isLinux: true).isServiceActive(),
        isTrue,
      );
      runner.script('systemctl', [(1, 3, 'inactive', '')]);
      expect(
        await autostart(isMacOS: false, isLinux: true).isServiceActive(),
        isFalse,
      );
    });
  });

  group('restartIfActive after a binary update', () {
    test('launchd: an active managed daemon gets kickstart -k', () async {
      writePlist(autostart().buildLaunchdPlist());
      runner.script('launchctl', [(1, 0, 'loaded', ''), (1, 0, '', '')]);

      final result = await autostart().restartIfActive();

      expect(result?.managedByLaunchd, isTrue);
      expect(result.toString(), contains('restarted'));
      expect(commands(), [
        'launchctl print gui/501/dev.fa.connector',
        'launchctl kickstart -k gui/501/dev.fa.connector',
      ]);
    });

    test('launchd: no definition or an inactive service is a no-op', () async {
      expect(await autostart().restartIfActive(), isNull);
      expect(runner.calls, isEmpty);

      writePlist(autostart().buildLaunchdPlist());
      runner.script('launchctl', [(1, 113, '', 'Could not find service')]);
      expect(await autostart().restartIfActive(), isNull);
      expect(commands(), ['launchctl print gui/501/dev.fa.connector']);
    });

    test('launchd: kickstart failure is explicit, never thrown', () async {
      writePlist(autostart().buildLaunchdPlist());
      runner.script('launchctl', [(1, 0, 'loaded', ''), (1, 1, '', 'denied')]);
      final result = await autostart().restartIfActive();
      expect(result, isA<AutoStartFailed>());
      expect(result.toString(), contains('kickstart'));
    });

    test(
      'systemd: active unit restarts; inactive unit stays stopped',
      () async {
        writeUnit(autostart().buildSystemdUnit());
        runner.script('systemctl', [(1, 0, 'active', ''), (1, 0, '', '')]);
        final result = await autostart(
          isMacOS: false,
          isLinux: true,
        ).restartIfActive();
        expect(result?.managedBySystemd, isTrue);
        expect(commands(), [
          'systemctl --user is-active fa-connector.service',
          'systemctl --user restart fa-connector.service',
        ]);

        runner.script('systemctl', [(1, 3, 'inactive', '')]);
        expect(
          await autostart(isMacOS: false, isLinux: true).restartIfActive(),
          isNull,
        );
      },
    );
    test(
      'systemd: restart failure is explicit and unsupported is a no-op',
      () async {
        writeUnit(autostart().buildSystemdUnit());
        runner.script('systemctl', [
          (1, 0, 'active', ''),
          (1, 1, '', 'denied'),
        ]);
        final result = await autostart(
          isMacOS: false,
          isLinux: true,
        ).restartIfActive();
        expect(result, isA<AutoStartFailed>());
        expect(result.toString(), contains('systemctl --user restart'));

        final before = runner.calls.length;
        expect(
          await autostart(isMacOS: false, isLinux: false).restartIfActive(),
          isNull,
        );
        expect(runner.calls.length, before);
      },
    );
  });

  group('windows (Startup folder) — gh-2861', () {
    // RED prediction (2026-12 leg): these fail to compile first —
    // `AutoStartServiceManager.windowsStartup`, `isWindows`, `spawnDetached`,
    // `startupScriptName` / `startupScriptFile` and
    // `buildWindowsStartupScript` do not exist yet.
    ConnectorAutoStart win({
      String fa = r'C:\Program Files\fa\fa.exe',
      List<String> Function()? faArgs,
      Object? spawnError,
    }) => autostart(
      fa: fa,
      faArgs: faArgs,
      isMacOS: false,
      isLinux: false,
      isWindows: true,
      spawnError: spawnError,
    );

    test('dispatch: the Windows flag selects the Startup mechanism, no '
        'process spawned, mac/linux unchanged', () {
      expect(win().serviceManager, AutoStartServiceManager.windowsStartup);
      // The platform booleans stay mutually exclusive in practice; the
      // mac/linux checks keep their precedence on their own hosts.
      expect(autostart().serviceManager, AutoStartServiceManager.launchd);
      expect(
        autostart(isMacOS: false, isLinux: true).serviceManager,
        AutoStartServiceManager.systemd,
      );
      expect(autostart(isMacOS: false, isLinux: false).serviceManager, isNull);
      expect(win().isInstalled, isFalse);
      expect(runner.calls, isEmpty);
    });

    test('startupScriptFile lives in the per-user Startup folder', () {
      expect(win().startupScriptFile.path, startupScript().path);
      expect(
        win().startupScriptFile.path,
        contains('Start Menu/Programs/Startup'),
      );
    });

    group('buildWindowsStartupScript', () {
      test('release install: quoted exe, connector run, log redirect', () {
        final script = win().buildWindowsStartupScript();
        expect(script, startsWith('@echo off\n'));
        expect(
          script,
          contains(
            'start "fa connector" /min cmd /c '
            '""C:\\Program Files\\fa\\fa.exe" "connector" "run" >> '
            '"${winPath(logPath())}" 2>&1"',
          ),
        );
        // The daemon's own reconnect/lock keeps it alive; the script only
        // launches it at logon.
        expect(script, contains('single-instance lock'));
      });

      test('source checkout: dart + bin/fah.dart argv shape preserved', () {
        final script = win(
          fa: r'C:\dart\dart.exe',
          faArgs: () => [r'C:\repo\bin\fah.dart'],
        ).buildWindowsStartupScript();
        expect(
          script,
          contains(
            '""C:\\dart\\dart.exe" "C:\\repo\\bin\\fah.dart" '
            '"connector" "run"',
          ),
        );
      });

      test('POSIX-style paths survive normalization to backslashes', () {
        final script = win(fa: '/opt/fa/fa.exe').buildWindowsStartupScript();
        expect(script, contains('""\\opt\\fa\\fa.exe"'));
      });

      test('batch-escapes % (expands %1/%var% in a batch file)', () {
        final script = win(
          fa: r'C:\Users\a%1b\fa.exe',
        ).buildWindowsStartupScript();
        expect(script, contains('"C:\\Users\\a%%1b\\fa.exe"'));
        // The doubled form is what cmd collapses back to a literal `%`
        // when it reads the batch file.
        expect(script.contains(r'a%1b'), isFalse);
      });

      test('E1 round-trip: non-ASCII paths survive the logon decode', () {
        // cmd decodes each batch line in the ACTIVE console codepage and
        // cmd re-reads the file line by line, so the codepage must be
        // switched to UTF-8 (chcp 65001) BEFORE any line carrying
        // non-ASCII bytes; the definition is written UTF-8 without BOM
        // (Dart default) — without the switch a localized profile path
        // (e.g. C:\Users\Jürgen\…) mojibakes at parse time, the launch
        // fails at the next logon and the daemon never starts while
        // `fa network status` keeps reporting installed.
        final script = win(
          fa: r'C:\Users\Jürgen\fa.exe',
        ).buildWindowsStartupScript();
        expect(script, contains('chcp 65001 >nul'));
        // The switch happens before the first line that carries the
        // non-ASCII bytes.
        expect(script.indexOf('chcp'), lessThan(script.indexOf('fa.exe')));
        // The baked path itself stays verbatim (UTF-8 round-trip — the
        // bytes Dart wrote are exactly the bytes cmd will decode).
        expect(script, contains(r'"C:\Users\Jürgen\fa.exe"'));
        expect(utf8.decode(utf8.encode(script)), script);
        // The codepage line precedes the launch line and is silent.
        final chcpLine = script
            .split('\n')
            .firstWhere((l) => l.contains('chcp'));
        expect(chcpLine, 'chcp 65001 >nul');
      });
    });

    group('installAndStart', () {
      test(
        'fresh install: writes the script, spawns the daemon detached',
        () async {
          final r = await win().installAndStart();

          expect(
            r,
            isA<AutoStartInstalled>()
                .having(
                  (x) => x.serviceManager,
                  'manager',
                  AutoStartServiceManager.windowsStartup,
                )
                .having((x) => x.definitionChanged, 'changed', isTrue),
          );
          expect(r.managedByWindowsStartup, isTrue);
          expect(r.managedByLaunchd, isFalse);
          expect(r.managedBySystemd, isFalse);
          expect(
            startupScript().readAsStringSync(),
            win().buildWindowsStartupScript(),
          );
          expect(startupScript().parent.existsSync(), isTrue);
          // No state file → no probe, no scheduler process at all; the only
          // effect is the definition plus one detached daemon spawn.
          expect(runner.calls, isEmpty);
          expect(spawnCommands(), [
            r'C:\Program Files\fa\fa.exe connector run',
          ]);
          expect(win().isInstalled, isTrue);
        },
      );

      test('idempotent: unchanged script + live daemon → already running, '
          'no rewrite, no spawn (E5)', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        writeDaemonState(pid: 4242);
        runner.script('tasklist', [
          (1, 0, '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n', ''),
        ]);

        final r = await win().installAndStart();

        expect(r, isA<AutoStartAlreadyRunning>());
        expect(
          (r as AutoStartAlreadyRunning).serviceManager,
          AutoStartServiceManager.windowsStartup,
        );
        expect(spawns, isEmpty);
        expect(runner.calls.map((c) => c.$1), ['tasklist']);
      });

      test('unchanged script, daemon down → definition not rewritten, '
          'daemon spawned', () async {
        writeStartupScript(win().buildWindowsStartupScript());

        final r = await win().installAndStart();

        expect(
          r,
          isA<AutoStartInstalled>().having(
            (x) => x.definitionChanged,
            'changed',
            isFalse,
          ),
        );
        expect(spawnCommands(), [r'C:\Program Files\fa\fa.exe connector run']);
      });

      test(
        'upgrade (fa moved): changed script restarts the live daemon once',
        () async {
          writeStartupScript(
            win(fa: r'C:\old\fa.exe').buildWindowsStartupScript(),
          );
          writeDaemonState(pid: 4242);
          runner.script('tasklist', [
            (1, 0, '${tasklistRow(r'C:\old\fa.exe', 4242)}\r\n', ''),
            (1, 0, '${tasklistRow(r'C:\old\fa.exe', 4242)}\r\n', ''),
          ]);
          runner.script('taskkill', [(1, 0, '', '')]);

          final r = await win().installAndStart();

          expect(
            r,
            isA<AutoStartInstalled>().having(
              (x) => x.definitionChanged,
              'changed',
              isTrue,
            ),
          );
          expect(spawnCommands(), [
            r'C:\Program Files\fa\fa.exe connector run',
          ]);
          expect(
            runner.calls.map((c) => '${c.$1} ${c.$2.join(' ')}').toList(),
            contains('taskkill /PID 4242 /F'),
          );
        },
      );

      test(
        'non-Windows-absolute executable → failed, nothing written',
        () async {
          for (final fa in ['fa.exe', '/usr/local/bin/fa']) {
            final r = await win(fa: fa).installAndStart();
            expect(r, isA<AutoStartFailed>());
            expect(r.toString(), contains('absolute Windows path'));
            expect(startupScript().existsSync(), isFalse);
          }
          expect(spawns, isEmpty);
          expect(runner.calls, isEmpty);
        },
      );
    });

    group('stopAndUninstall', () {
      test('removes the script and stops the live daemon; a decoy Startup '
          'file is never touched', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        final decoy = File('${startupScript().parent.path}/other-tool.cmd')
          ..writeAsStringSync('@echo off\r\n');
        writeDaemonState(pid: 4242);
        runner.script('tasklist', [
          (1, 0, '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n', ''),
        ]);
        runner.script('taskkill', [(1, 0, '', '')]);

        final r = await win().stopAndUninstall();

        expect(r, isA<AutoStartUninstalled>());
        expect((r as AutoStartUninstalled).wasInstalled, isTrue);
        expect(startupScript().existsSync(), isFalse);
        expect(decoy.existsSync(), isTrue);
        expect(spawns, isEmpty);
        expect(runner.calls.map((c) => '${c.$1} ${c.$2.join(' ')}').toList(), [
          'tasklist /FI PID eq 4242 /NH /FO CSV',
          'taskkill /PID 4242 /F',
        ]);
      });

      test(
        'second logout is a no-op (wasInstalled: false, no process)',
        () async {
          final r = await win().stopAndUninstall();
          expect(
            r,
            isA<AutoStartUninstalled>().having(
              (x) => x.wasInstalled,
              'wasInstalled',
              isFalse,
            ),
          );
          expect(r.toString(), contains('nothing to remove'));
          expect(runner.calls, isEmpty);
          expect(spawns, isEmpty);
        },
      );

      test('stale state (dead pid): probe no-match → never taskkilled, '
          'script still removed', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        writeDaemonState(pid: 9999);
        runner.script('tasklist', [
          (
            1,
            0,
            'INFO: No tasks are running which match the specified '
                'criteria.\r\n',
            '',
          ),
        ]);

        final r = await win().stopAndUninstall();

        expect((r as AutoStartUninstalled).wasInstalled, isTrue);
        expect(startupScript().existsSync(), isFalse);
        expect(runner.calls.map((c) => c.$1), ['tasklist']);
        expect(spawns, isEmpty);
      });

      test(
        'probe failure (throwing runner) still removes the definition',
        () async {
          writeStartupScript(win().buildWindowsStartupScript());
          writeDaemonState(pid: 4242);
          runner.script('tasklist', [() => throw StateError('boom')]);

          final r = await win().stopAndUninstall();

          expect((r as AutoStartUninstalled).wasInstalled, isTrue);
          expect(startupScript().existsSync(), isFalse);
          expect(runner.calls.map((c) => c.$1), ['tasklist']);
        },
      );
    });

    group('isServiceActive', () {
      test(
        'installed + live daemon (state pid, tasklist match) → true',
        () async {
          writeDaemonState(pid: 4242);
          runner.script('tasklist', [
            (
              1,
              0,
              '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n',
              '',
            ),
          ]);
          expect(await win().isServiceActive(), isTrue);
        },
      );

      test(
        'image-name mismatch (reused pid of another program) → false',
        () async {
          writeDaemonState(pid: 4242);
          runner.script('tasklist', [
            (1, 0, '"chrome.exe","4242","Console","1","99,999 K"\r\n', ''),
          ]);
          expect(await win().isServiceActive(), isFalse);
        },
      );

      test('no state file → false without spawning anything', () async {
        expect(await win().isServiceActive(), isFalse);
        expect(runner.calls, isEmpty);
      });

      test('corrupt state file → false', () async {
        writeDaemonState(pid: 1);
        daemonState().writeAsStringSync('{not json');
        expect(await win().isServiceActive(), isFalse);
      });

      test(
        'tasklist exit code alone never decides; stdout content does',
        () async {
          writeDaemonState(pid: 4242);
          // tasklist exits 0 even when the filter matches nothing.
          runner.script('tasklist', [
            (
              1,
              0,
              'INFO: No tasks are running which match the specified '
                  'criteria.\r\n',
              '',
            ),
          ]);
          expect(await win().isServiceActive(), isFalse);
        },
      );
    });

    group('restartIfActive', () {
      test('no definition → null (leave alone)', () async {
        expect(await win().restartIfActive(), isNull);
        expect(runner.calls, isEmpty);
        expect(spawns, isEmpty);
      });

      test('installed but daemon down → null (stays stopped)', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        expect(await win().restartIfActive(), isNull);
        expect(runner.calls, isEmpty);
        expect(spawns, isEmpty);
      });

      test('installed + live daemon → taskkill + detached respawn', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        writeDaemonState(pid: 4242);
        runner.script('tasklist', [
          (1, 0, '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n', ''),
        ]);
        runner.script('taskkill', [(1, 0, '', '')]);

        final r = await win().restartIfActive();

        expect(r?.managedByWindowsStartup, isTrue);
        expect(r.toString(), contains('restarted'));
        expect(spawnCommands(), [r'C:\Program Files\fa\fa.exe connector run']);
      });

      test('taskkill failure is an explicit value, never thrown', () async {
        writeStartupScript(win().buildWindowsStartupScript());
        writeDaemonState(pid: 4242);
        runner.script('tasklist', [
          (1, 0, '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n', ''),
        ]);
        runner.script('taskkill', [(1, 1, '', 'access denied')]);

        final r = await win().restartIfActive();

        expect(r, isA<AutoStartFailed>());
        expect(r.toString(), contains('taskkill'));
        expect(spawns, isEmpty);
      });
    });

    group('failures are values (AC4)', () {
      test('detached spawn failure → AutoStartFailed, definition stays for '
          'the next logon', () async {
        final r = await win(
          spawnError: ProcessException('fa.exe', []),
        ).installAndStart();
        expect(r, isA<AutoStartFailed>());
        expect(r.toString(), contains('failed to start'));
        expect(startupScript().existsSync(), isTrue);
        expect(spawns, isEmpty);
      });
    });

    test('AC5: the definition never carries a secret (state-file token '
        'byte-scan)', () async {
      const token = 'statefile-token-9';
      writeDaemonState(pid: 4242, token: token);
      // The live-daemon probe runs as part of the install; the daemon is
      // alive with the changed launcher → one stop + respawn.
      runner.script('tasklist', [
        (1, 0, '${tasklistRow(r'C:\Program Files\fa\fa.exe', 4242)}\r\n', ''),
      ]);
      runner.script('taskkill', [(1, 0, '', '')]);
      await win().installAndStart();
      final script = startupScript().readAsStringSync();
      expect(script.contains(token), isFalse);
      expect(script.toLowerCase().contains('token'), isFalse);
      // No elevation, no stored credentials, no machine-wide scope.
      expect(script.contains('/RL'), isFalse);
      expect(script.contains('runas'), isFalse);
    });
  });

  group('AutoStartResult', () {
    test('is sealed, every case has a readable toString', () {
      final List<AutoStartResult> all = [
        const AutoStartInstalled(
          AutoStartServiceManager.launchd,
          definitionChanged: true,
        ),
        const AutoStartAlreadyRunning(AutoStartServiceManager.systemd),
        const AutoStartRestarted(AutoStartServiceManager.launchd),
        const AutoStartUninstalled(wasInstalled: false),
        const AutoStartUnsupported('no launchd here'),
        const AutoStartFailed('launchctl bootstrap failed'),
      ];
      final kinds = <String>{};
      for (final r in all) {
        final String text = switch (r) {
          AutoStartInstalled() => 'installed',
          AutoStartAlreadyRunning() => 'already',
          AutoStartRestarted() => 'restarted',
          AutoStartUninstalled() => 'uninstalled',
          AutoStartUnsupported() => 'unsupported',
          AutoStartFailed() => 'failed',
        };
        kinds.add(text);
        expect(r.toString(), isNot('AutoStartResult'));
        expect(
          r.serviceManager,
          r is AutoStartInstalled ||
                  r is AutoStartAlreadyRunning ||
                  r is AutoStartRestarted
              ? isNotNull
              : isNull,
        );
      }
      expect(kinds, {
        'installed',
        'already',
        'restarted',
        'uninstalled',
        'unsupported',
        'failed',
      });
      expect(
        const AutoStartUninstalled(wasInstalled: false).toString(),
        contains('nothing to remove'),
      );
      expect(const AutoStartUnsupported('x').toString(), 'unsupported: x');
      expect(const AutoStartFailed('y').toString(), 'failed: y');
    });
  });

  group('networkAutostartStatusLine (gh-2605 read-only status row)', () {
    test('exact required rows', () {
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.launchd,
          installed: true,
        ),
        'autostart: launchd dev.fa.connector',
      );
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.systemd,
          installed: true,
        ),
        'autostart: systemd fa-connector.service',
      );
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.launchd,
          installed: false,
        ),
        'autostart: not installed',
      );
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.systemd,
          installed: false,
        ),
        'autostart: not installed',
      );
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.windowsStartup,
          installed: true,
        ),
        'autostart: windows-startup dev.fa.connector.cmd',
      );
      expect(
        networkAutostartStatusLine(
          AutoStartServiceManager.windowsStartup,
          installed: false,
        ),
        'autostart: not installed',
      );
      expect(
        networkAutostartStatusLine(null, installed: false),
        'autostart: unsupported',
      );
      // The stamp can never make an absent definition "installed".
      expect(
        networkAutostartStatusLine(null, installed: true),
        'autostart: unsupported',
      );
    });

    test('rows never carry a version stamp payload or secret shape', () {
      const stamp = '7.7.7-sentinel-version';
      for (final manager in [
        AutoStartServiceManager.launchd,
        AutoStartServiceManager.systemd,
        AutoStartServiceManager.windowsStartup,
        null,
      ]) {
        for (final installed in [true, false]) {
          final line = networkAutostartStatusLine(
            manager,
            installed: installed,
          );
          expect(line.contains(stamp), isFalse);
          expect(line.startsWith('autostart: '), isTrue);
        }
      }
    });
  });
}

/// `Process.run`-shaped fake: every invocation is recorded and answered from
/// a per-executable script of `(pid, exitCode, stdout, stderr)` records and
/// throwing thunks; a call nothing was scripted for is recorded in
/// [unexpected] so the test can fail on it explicitly.
final class _FakeRunner {
  final Map<String, List<Object>> _script = {};
  final List<(String, List<String>)> calls = [];
  final List<String> unexpected = [];

  /// Queues outcomes for [exe]; a record yields a ProcessResult, a thunk
  /// is invoked (to throw).
  void script(String exe, List<Object> steps) {
    _script.putIfAbsent(exe, () => []).addAll(steps);
  }

  Future<ProcessResult> run(String exe, List<String> args) async {
    calls.add((exe, args));
    final queue = _script[exe];
    if (queue == null || queue.isEmpty) {
      unexpected.add('$exe ${args.join(' ')}');
      return ProcessResult(0, 127, '', 'unexpected call in test: $exe');
    }
    final step = queue.removeAt(0);
    if (step is ProcessResult Function()) return step();
    final (pid, code, out, err) = step as (int, int, String, String);
    return ProcessResult(pid, code, out, err);
  }
}
