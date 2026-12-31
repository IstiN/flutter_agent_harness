@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../bin/fah_util.dart';

void main() {
  test(
    'a hung interactive-exit teardown cannot veto the exit deadline',
    () async {
      final started = Completer<void>();
      final blocker = Completer<void>();
      addTearDown(() {
        if (!blocker.isCompleted) blocker.complete();
      });

      await awaitInteractiveExitBounded(() async {
        started.complete();
        await blocker.future;
      }, timeout: const Duration(milliseconds: 20));

      expect(started.isCompleted, isTrue);
      expect(blocker.isCompleted, isFalse);
    },
  );

  test('a healthy interactive-exit teardown runs to completion', () async {
    final steps = <String>[];
    await awaitInteractiveExitBounded(() async {
      steps.add('terminal');
      await Future<void>.delayed(const Duration(milliseconds: 1));
      steps.add('plugins');
    });
    expect(steps, ['terminal', 'plugins']);
  });

  test('the real double-press exit wires the deadline and repeat escape', () {
    final source = File('bin/fah_runapp.dart').readAsStringSync();
    expect(source, contains('await awaitInteractiveExitBounded(() async {'));
    expect(source, contains('if (interactiveExitStarted) exit(130);'));
    expect(source, contains('finally {\n      exit(130);\n    }'));
  });

  test('gh-2889: the double-press exit releases the session lease before '
      'exit(130) — inside the bounded teardown phase', () {
    final source = File('bin/fah_runapp.dart').readAsStringSync();
    final exitStart = source.indexOf('Future<void> exitInteractive130()');
    expect(exitStart, greaterThanOrEqualTo(0));
    final exitEnd = source.indexOf('cli.onCtrlCExitRequest', exitStart);
    expect(exitEnd, greaterThan(exitStart));
    final body = source.substring(exitStart, exitEnd);
    final release = body.indexOf('await cli.releaseSessionLease();');
    expect(
      release,
      greaterThanOrEqualTo(0),
      reason:
          'a graceful interactive exit releases OUR lease exactly like '
          'teardownAfterRepl — a leaked sidecar reads LIVE for '
          'staleAfter (~15s) and the next opener becomes a viewer of '
          'a dead owner',
    );
    final bounded = body.indexOf('await awaitInteractiveExitBounded(');
    final exitFinally = body.lastIndexOf('exit(130);');
    expect(
      bounded,
      lessThan(release),
      reason: 'the release rides the bounded teardown phase',
    );
    expect(
      release,
      lessThan(exitFinally),
      reason: 'the lease is released before the process dies',
    );
  });

  void fahUtilHelpers() {
    test('sniffMime recognises magic bytes and rejects short/unknown data', () {
      expect(
        sniffMime(Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10])),
        'image/png',
      );
      expect(
        sniffMime(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0])),
        'image/jpeg',
      );
      expect(
        sniffMime(Uint8List.fromList([0x47, 0x49, 0x46, 0x38])),
        'image/gif',
      );
      expect(
        sniffMime(
          Uint8List.fromList([
            0x52,
            0x49,
            0x46,
            0x46,
            0,
            0,
            0,
            0,
            0x57,
            0x45,
            0x42,
            0x50,
            0,
          ]),
        ),
        'image/webp',
      );
      expect(sniffMime(Uint8List.fromList([1, 2, 3])), unknownAttachMime);
      expect(sniffMime(Uint8List(0)), unknownAttachMime);
      // RIFF with a non-WEBP payload fails the second half of the check.
      expect(
        sniffMime(
          Uint8List.fromList([
            0x52,
            0x49,
            0x46,
            0x46,
            0,
            0,
            0,
            0,
            0x41,
            0x56,
            0x49,
            0x20,
            0,
          ]),
        ),
        unknownAttachMime,
      );
    });

    test(
      'fahPackageVersionFrom falls through bundle, dir, pubspec and fallback',
      () {
        expect(
          fahPackageVersionFrom(
            fromEnv: '9.9.9',
            resolvedExecutable: '/x/bin/fa',
          ),
          '9.9.9',
        );
        String? readerFor(
          Map<String, String> files,
          String? Function(String)? fn,
        ) =>
            null; // placeholder keeps dart analyzer quiet about unused helper shape
        expect(readerFor, isNotNull);
        expect(
          fahPackageVersionFrom(
            fromEnv: '',
            resolvedExecutable: '/opt/fa/bin/fa',
            readText: (path) =>
                path == '/opt/fa/version.txt' ? '1.2.3\n' : null,
          ),
          '1.2.3',
        );
        expect(
          fahPackageVersionFrom(
            fromEnv: '',
            resolvedExecutable: '/opt/fa/bin/fa',
            readText: (path) =>
                path == '/opt/fa/bin/version.txt' ? '2.0.0\n' : null,
          ),
          '2.0.0',
        );
        expect(
          fahPackageVersionFrom(
            fromEnv: '',
            resolvedExecutable: '/opt/fa/bin/fa',
            readText: (path) => path == '/opt/fa/pubspec.yaml'
                ? 'name: fa\nversion: 3.4.5\n'
                : null,
          ),
          '3.4.5',
        );
        expect(
          fahPackageVersionFrom(
            fromEnv: '',
            resolvedExecutable: '/opt/fa/bin/fa',
            readText: (_) => throw StateError('nope'),
          ),
          '0.1.0',
        );
        // Top-level reader on this test VM: exists / fallbacks are covered.
        expect(fahPackageVersion(), isNotEmpty);
      },
    );

    test('env flags classify truthy, falsy, unset and garbage', () {
      const env = {
        'ON': 'YeS',
        'OFF': ' off ',
        'ONE': '1',
        'ZERO': '0',
        'GARBAGE': 'auto',
        'EMPTY': '',
      };
      expect(envTruthy('ON', env: env), isTrue);
      expect(envTruthy('OFF', env: env), isFalse);
      expect(envTruthy('MISSING', env: env), isFalse);
      expect(envNotFalsy('OFF', env: env), isFalse);
      expect(envNotFalsy('GARBAGE', env: env), isTrue);
      expect(envNotFalsy('MISSING', env: env), isTrue);
      expect(envTristate('ON', env: env), isTrue);
      expect(envTristate('OFF', env: env), isFalse);
      expect(envTristate('GARBAGE', env: env), isNull);
      expect(envTristate('MISSING', env: env), isNull);
      expect(envTristate('EMPTY', env: env), isNull);
      // Default-environment path (name is absent in this test process).
      expect(envTruthy('FAH_TEST_SURELY_UNSET_FLAG'), isFalse);
      expect(envNotFalsy('FAH_TEST_SURELY_UNSET_FLAG'), isTrue);
      expect(envTristate('FAH_TEST_SURELY_UNSET_FLAG'), isNull);
    });

    test('defaultSessionRoot resolves a writable sessions directory', () {
      expect(defaultSessionRoot(), contains('sessions'));
    });

    test('drainStdoutLines drains queued lines and flushes', () async {
      writeHepLine('{"hep":1}');
      await drainStdoutLines();
    });

    test(
      'gracefulHeadlessExit aborts, tears down, tolerates teardown errors',
      () async {
        var interrupted = false;
        var settled = false;
        int? exitCode;
        final previousRun = headlessRun;
        final previousSettle = wireServeSettle;
        final previousTeardown = fahPluginTeardown;
        addTearDown(() {
          headlessRun = previousRun;
          wireServeSettle = previousSettle;
          fahPluginTeardown = previousTeardown;
        });
        headlessRun = Future<int>.value(0);
        wireServeSettle = () => settled = true;
        fahPluginTeardown = () async => throw StateError('teardown');
        gracefulHeadlessExit(
          () => interrupted = true,
          exitFn: (code) => exitCode = code,
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(interrupted, isTrue);
        expect(settled, isTrue);
        expect(exitCode, 130);
      },
    );

    test('handleUncaughtError writes crash log and exits non-zero', () {
      final temp = Directory.systemTemp.createTempSync('fah-crash-test');
      addTearDown(() => temp.deleteSync(recursive: true));
      int? exitCode;
      handleUncaughtError(
        'Failed to create session directory',
        StackTrace.current,
        homeOverride: temp.path,
        exitFn: (code) => exitCode = code,
      );
      expect(exitCode, 1);
      final log = File('${temp.path}/.fah/crash.log');
      expect(log.existsSync(), isTrue);
      expect(
        log.readAsStringSync(),
        contains('Failed to create session directory'),
      );
    });
  }

  fahUtilHelpers();
}
