// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2605: the legacy-enrollment autostart backfill coordinator. The
/// decision table (which recovery may install, what gets stamped) is pure
/// unit-tested through injected seams; the stamp-file semantics are
/// integration-tested against a real temporary home — no service-manager
/// process is ever spawned and the developer's real agent is never touched.
library;

import 'dart:io';

import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  /// Pure decision table: every effect behind a recording fake.
  (ConnectorAutostartBackfill, _Seams) pureBackfill({
    String? exe = '/usr/local/bin/fa',
    String version = '1.2.3',
    bool definitionInstalled = false,
    String? stamp,
    Future<AutoStartResult> Function()? install,
    void Function(String version)? writeStamp,
  }) {
    final seams = _Seams(
      exe: exe,
      version: version,
      definitionInstalled: definitionInstalled,
      stamp: stamp,
      install: install,
      writeStamp: writeStamp,
    );
    return (
      ConnectorAutostartBackfill(
        homeDirectory: '/unused-home',
        resolveExecutable: seams.resolveExecutable,
        packageVersion: seams.packageVersion,
        isDefinitionInstalled: seams.isDefinitionInstalled,
        readStamp: seams.readStamp,
        writeStamp: seams.writeStamp,
        install: seams.install,
      ),
      seams,
    );
  }

  group('backfill decision table (pure seams)', () {
    test('no compiled fa executable: skipped, no install, no stamp', () async {
      final (backfill, seams) = pureBackfill(exe: null);
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillSkipped>());
      expect(seams.installs, 0);
      expect(seams.stampsWritten, isEmpty);
    });

    test('UT-WINAUTO-BACKFILL-01: a windowsStartup managed install stamps '
        'like launchd/systemd do (gh-2861)', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: false,
        stamp: null,
        install: () async => const AutoStartInstalled(
          AutoStartServiceManager.windowsStartup,
          definitionChanged: true,
        ),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillInstalled>());
      expect((result as AutostartBackfillInstalled).definitionManaged, isTrue);
      expect(seams.installs, 1);
      expect(seams.stampsWritten, ['1.2.3']);
    });

    test('UT-WINAUTO-BACKFILL-01b: a windowsStartup failure stays unstamped '
        'and retryable', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: false,
        stamp: null,
        install: () async =>
            const AutoStartFailed('cannot start the connector daemon'),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillFailed>());
      expect(seams.installs, 1);
      expect(seams.stampsWritten, isEmpty);
    });

    test('definition present + stamp matches version: up to date, '
        'installer never called', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: true,
        stamp: '1.2.3',
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillCurrent>());
      expect(seams.installs, 0);
      expect(seams.stampsWritten, isEmpty);
    });

    test('definition present + no stamp (pre-#2593 enrollment): one '
        'managed install, then the success stamp', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: true,
        stamp: null,
        install: () async => const AutoStartInstalled(
          AutoStartServiceManager.launchd,
          definitionChanged: true,
        ),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillInstalled>());
      expect(seams.installs, 1);
      expect(seams.stampsWritten, ['1.2.3']);
    });

    test(
      'definition removed while a matching stamp remains: absence '
      'overrides the stamp — repair install, no new stamp before success',
      () async {
        final (backfill, seams) = pureBackfill(
          definitionInstalled: false,
          stamp: '1.2.3',
          install: () async => const AutoStartInstalled(
            AutoStartServiceManager.systemd,
            definitionChanged: true,
          ),
        );
        final result = await backfill.ensureInstalled();
        expect(result, isA<AutostartBackfillInstalled>());
        expect(seams.installs, 1);
        expect(seams.stampsWritten, ['1.2.3']);
      },
    );

    test('definition present + old stamp (binary upgrade): one reconcile '
        'install and the stamp advances', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: true,
        stamp: '1.0.0',
        install: () async =>
            const AutoStartAlreadyRunning(AutoStartServiceManager.launchd),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillInstalled>());
      expect(seams.installs, 1);
      expect(seams.stampsWritten, ['1.2.3']);
    });

    test('install fails: no success stamp', () async {
      final (backfill, seams) = pureBackfill(
        install: () async =>
            const AutoStartFailed('launchctl: bootstrap failed'),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillFailed>());
      expect(seams.stampsWritten, isEmpty);
    });

    test('unsupported host: no success stamp', () async {
      final (backfill, seams) = pureBackfill(
        install: () async => const AutoStartUnsupported('macOS and Linux only'),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillFailed>());
      expect(seams.stampsWritten, isEmpty);
    });

    test('stamp write fails after a managed install: the installed agent '
        'is still a success, but no stamp lands (retryable)', () async {
      final (backfill, seams) = pureBackfill(
        definitionInstalled: false,
        install: () async => const AutoStartInstalled(
          AutoStartServiceManager.launchd,
          definitionChanged: true,
        ),
        writeStamp: (version) => throw const FileSystemException('ro', ''),
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillInstalled>());
      expect((result as AutostartBackfillInstalled).stampWritten, isFalse);
      expect(seams.installs, 1);
    });

    test('empty/corrupt stamp content: treated as unstamped', () async {
      for (final corrupt in ['', '   ', 'garbage\r\n']) {
        final (backfill, seams) = pureBackfill(
          definitionInstalled: true,
          stamp: corrupt,
          install: () async => const AutoStartInstalled(
            AutoStartServiceManager.launchd,
            definitionChanged: false,
          ),
        );
        final result = await backfill.ensureInstalled();
        expect(result, isA<AutostartBackfillInstalled>(), reason: corrupt);
        expect(seams.installs, 1, reason: corrupt);
        expect(seams.stampsWritten, ['1.2.3'], reason: corrupt);
      }
    });

    test(
      'every AutoStartResult is mapped onto exactly one backfill outcome',
      () async {
        const outcomes = <(Type, AutoStartResult)>[
          (
            AutostartBackfillInstalled,
            AutoStartInstalled(
              AutoStartServiceManager.launchd,
              definitionChanged: true,
            ),
          ),
          (
            AutostartBackfillInstalled,
            AutoStartAlreadyRunning(AutoStartServiceManager.systemd),
          ),
          (AutostartBackfillFailed, AutoStartFailed('x')),
          (AutostartBackfillFailed, AutoStartUnsupported('y')),
          (AutostartBackfillFailed, AutoStartUninstalled(wasInstalled: true)),
        ];
        for (final (outcomeType, installerResult) in outcomes) {
          final (backfill, seams) = pureBackfill(
            install: () async => installerResult,
          );
          final result = await backfill.ensureInstalled();
          expect(result.runtimeType, outcomeType, reason: '$installerResult');
          // Only the two managed-success results may stamp.
          expect(
            seams.stampsWritten,
            installerResult is AutoStartInstalled ||
                    installerResult is AutoStartAlreadyRunning
                ? ['1.2.3']
                : isEmpty,
            reason: '$installerResult',
          );
        }
      },
    );

    test('concurrent recoveries single-flight into one install', () async {
      var installerRunning = false;
      var concurrent = 0;
      var maxConcurrent = 0;
      final (backfill, seams) = pureBackfill(
        install: () async {
          expect(installerRunning, isFalse, reason: 'installer re-entered');
          installerRunning = true;
          concurrent++;
          maxConcurrent = concurrent > maxConcurrent
              ? concurrent
              : maxConcurrent;
          await Future<void>.delayed(const Duration(milliseconds: 10));
          installerRunning = false;
          return const AutoStartInstalled(
            AutoStartServiceManager.launchd,
            definitionChanged: true,
          );
        },
      );
      final results = await Future.wait([
        backfill.ensureInstalled(),
        backfill.ensureInstalled(),
        backfill.ensureInstalled(),
      ]);
      expect(seams.installs, 1);
      expect(maxConcurrent, 1);
      for (final result in results) {
        expect(result, isA<AutostartBackfillInstalled>());
      }
    });
  });

  group('backfill stamp file (real temporary home)', () {
    late Directory home;
    late Directory networkDir;
    File plist() => File(
      '${home.path}/Library/LaunchAgents/${ConnectorAutoStart.launchdLabel}.plist',
    );
    File stampFile() => File(
      '${home.path}/.fah/network/connector_autostart_backfill.stampFileStub',
    );

    setUp(() async {
      home = await Directory.systemTemp.createTemp('fa_backfill_test_');
      networkDir = Directory('${home.path}/.fah/network');
      await networkDir.create(recursive: true);
    });

    tearDown(() async {
      if (home.existsSync()) await home.delete(recursive: true);
    });

    /// Real stamp IO, fake installer that "writes the definition" like the
    /// managed install would, and a fixed version.
    ConnectorAutostartBackfill backfill({
      required String version,
      Future<AutoStartResult> Function()? install,
    }) => ConnectorAutostartBackfill(
      homeDirectory: home.path,
      resolveExecutable: () => '/usr/local/bin/fa',
      packageVersion: () => version,
      isDefinitionInstalled: plist().existsSync,
      readStamp: () => ConnectorAutostartBackfill.readStampFrom(stampFile()),
      writeStamp: (v) =>
          ConnectorAutostartBackfill.writeStampTo(stampFile(), v),
      install:
          install ??
          () async {
            await plist().parent.create(recursive: true);
            await plist().writeAsString('fake-plist');
            return const AutoStartInstalled(
              AutoStartServiceManager.launchd,
              definitionChanged: true,
            );
          },
    );

    test('managed install writes a restrictive stamp; the next recovery is '
        'a no-op', () async {
      var installs = 0;
      final counted = backfill(
        version: '2.0.0',
        install: () async {
          installs++;
          await plist().parent.create(recursive: true);
          await plist().writeAsString('fake-plist');
          return const AutoStartInstalled(
            AutoStartServiceManager.launchd,
            definitionChanged: true,
          );
        },
      );
      expect(
        await counted.ensureInstalled(),
        isA<AutostartBackfillInstalled>(),
      );
      expect(installs, 1);
      expect(ConnectorAutostartBackfill.readStampFrom(stampFile()), '2.0.0');
      expect(await counted.ensureInstalled(), isA<AutostartBackfillCurrent>());
      expect(installs, 1);
    });

    test('version change reconciles once per version', () async {
      var version = '1.0.0';
      var installs = 0;
      final counted = backfill(
        version: '1.0.0',
        install: () async {
          installs++;
          await plist().parent.create(recursive: true);
          await plist().writeAsString('fake-plist');
          return const AutoStartAlreadyRunning(AutoStartServiceManager.launchd);
        },
      );
      expect(
        await counted.ensureInstalled(),
        isA<AutostartBackfillInstalled>(),
      );
      expect(installs, 1);
      // Simulate a binary upgrade: same definition, different version.
      version = '1.1.0';
      final upgraded = ConnectorAutostartBackfill(
        homeDirectory: home.path,
        resolveExecutable: () => '/usr/local/bin/fa',
        packageVersion: () => version,
        isDefinitionInstalled: plist().existsSync,
        readStamp: () => ConnectorAutostartBackfill.readStampFrom(stampFile()),
        writeStamp: (v) =>
            ConnectorAutostartBackfill.writeStampTo(stampFile(), v),
        install: () async {
          installs++;
          return const AutoStartAlreadyRunning(AutoStartServiceManager.launchd);
        },
      );
      expect(
        await upgraded.ensureInstalled(),
        isA<AutostartBackfillInstalled>(),
      );
      expect(installs, 2);
      expect(ConnectorAutostartBackfill.readStampFrom(stampFile()), '1.1.0');
      expect(await upgraded.ensureInstalled(), isA<AutostartBackfillCurrent>());
      expect(installs, 2);
    });

    test('missing/empty/corrupt stamp: recovery continues, stamp is '
        'rewritten on the next managed success', () async {
      for (final content in [null, '', 'not-a-version\n\x00\x01']) {
        if (content != null) {
          await stampFile().writeAsString(content);
        }
        final counted = backfill(version: '3.1.0');
        expect(
          await counted.ensureInstalled(),
          isA<AutostartBackfillInstalled>(),
          reason: 'stamp content: $content',
        );
        expect(
          ConnectorAutostartBackfill.readStampFrom(stampFile()),
          '3.1.0',
          reason: 'stamp content: $content',
        );
        // Cleanup for the next round.
        if (await stampFile().exists()) await stampFile().delete();
      }
    });

    test('unwritable stamp location: the installed agent stays a managed '
        'success and presence recovery is not failed', () async {
      // `~/.fah/network` exists as a FILE → the stamp write cannot create
      // its parent path → the default write throws.
      await networkDir.delete();
      await networkDir.parent.create(recursive: true);
      await File(networkDir.path).writeAsString('not a directory');
      final backfill = ConnectorAutostartBackfill(
        homeDirectory: home.path,
        resolveExecutable: () => '/usr/local/bin/fa',
        packageVersion: () => '4.0.0',
        isDefinitionInstalled: plist().existsSync,
        readStamp: () => null,
        install: () async {
          await plist().parent.create(recursive: true);
          await plist().writeAsString('fake-plist');
          return const AutoStartInstalled(
            AutoStartServiceManager.launchd,
            definitionChanged: true,
          );
        },
      );
      final result = await backfill.ensureInstalled();
      expect(result, isA<AutostartBackfillInstalled>());
      expect((result as AutostartBackfillInstalled).stampWritten, isFalse);
      expect(plist().existsSync(), isTrue);
    });

    test('writeStampTo is atomic-and-restrictive: no leftover temp file, '
        'content is the version', () async {
      await ConnectorAutostartBackfill.writeStampTo(stampFile(), '9.9.9');
      expect(stampFile().readAsStringSync().trim(), '9.9.9');
      expect(
        stampFile().parent
            .listSync()
            .whereType<File>()
            .map((f) => f.path)
            .where((p) => p.contains('.tmp')),
        isEmpty,
      );
    });
  });
}

/// Recording fakes for the pure decision table.
final class _Seams {
  _Seams({
    required this.exe,
    required this.version,
    required this.definitionInstalled,
    required this.stamp,
    this._install,
    this._writeStamp,
  });

  final String? exe;
  final String version;
  bool definitionInstalled;
  final String? stamp;
  final Future<AutoStartResult> Function()? _install;
  final void Function(String version)? _writeStamp;

  int installs = 0;
  final List<String> stampsWritten = [];

  String? resolveExecutable() => exe;
  String packageVersion() => version;
  bool isDefinitionInstalled() => definitionInstalled;
  String? readStamp() => stamp;
  Future<AutoStartResult> install() {
    installs++;
    return _install?.call() ??
        Future.value(
          const AutoStartInstalled(
            AutoStartServiceManager.launchd,
            definitionChanged: true,
          ),
        );
  }

  void writeStamp(String v) {
    stampsWritten.add(v);
    _writeStamp?.call(v);
  }
}
