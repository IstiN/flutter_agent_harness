// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The `fa connector run` log sink (docs/dm-tracing.md §"Where it lands"):
/// `bin/fah_connector_log.dart` appends every daemon diagnostic and
/// `[dm-trace]` line to `~/.fah/logs/connector.log` — trace lines verbatim
/// (they carry their own stamp), everything else behind one ISO-8601 UTC ms
/// prefix — and never throws into the daemon. A standalone bin library, so
/// it imports here like test/bin_boot_restore_pin_test.dart does.
@Tags(['io'])
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import '../bin/fah_connector_log.dart';

void main() {
  late Directory tmp;
  late DateTime now;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('fa_connector_log_test_');
    now = DateTime.utc(2026, 12, 1, 14, 16, 59, 123);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  String pathIn(String relative) => '${tmp.path}/$relative';

  Future<String> readBack(String path) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return File(path).readAsString();
  }

  test('trace lines land verbatim; other lines get the UTC ms stamp prefix', () async {
    final log = ConnectorFileLog(
      logPath: pathIn('home/.fah/logs/connector.log'),
      now: () => now,
    );
    log.write(
      '[dm-trace] 2026-12-01T14:16:59.123Z hop=frame_rx msgId=dm-1 side=daemon from=user',
    );
    log.write('fa connector listening on 127.0.0.1:5 (pid=4242)');
    log.write('link lost: socket closed');
    await log.close();
    final lines = (await readBack(
      pathIn('home/.fah/logs/connector.log'),
    )).split('\n');
    expect(lines.take(3), [
      '[dm-trace] 2026-12-01T14:16:59.123Z hop=frame_rx msgId=dm-1 side=daemon from=user',
      '2026-12-01T14:16:59.123Z fa connector listening on 127.0.0.1:5 (pid=4242)',
      '2026-12-01T14:16:59.123Z link lost: socket closed',
    ], reason: 'no double stamp on trace lines, one stamp on everything else');
  });

  test(
    'the log directory and file are created on the first line; appends persist across sinks',
    () async {
      final path = pathIn('home/.fah/logs/connector.log');
      expect(await File(path).exists(), isFalse);
      final first = ConnectorFileLog(logPath: path, now: () => now);
      first.write('first');
      await first.close();
      expect(await File(path).exists(), isTrue);
      final second = ConnectorFileLog(logPath: path, now: () => now);
      second.write('second');
      await second.close();
      expect(await readBack(path), contains('first\n'));
      expect(await readBack(path), endsWith(' second\n'));
    },
  );

  test(
    'a write failure never throws: an unopenable path is dropped quietly, a later line retries the open',
    () async {
      // A regular FILE where the log's parent directory should be: creating
      // the directory fails.
      final blocker = File(pathIn('blocker'))..writeAsStringSync('x');
      expect(blocker.existsSync(), isTrue);
      final log = ConnectorFileLog(
        logPath: pathIn('blocker/.fah/logs/connector.log'),
        now: () => now,
      );
      log.write('lost line');
      log.write('another lost line');
      await log.close();

      var opens = 0;
      final broken = ConnectorFileLog(
        logPath: pathIn('home/.fah/logs/connector.log'),
        now: () => now,
        open: (path) {
          opens++;
          if (opens == 1) throw const FileSystemException('disk full');
          return File(path).openWrite(mode: FileMode.append);
        },
      );
      broken.write('dropped');
      broken.write('kept after retry');
      await broken.close();
      expect(opens, 2, reason: 'the failed open is retried on the next line');
      expect(
        await readBack(pathIn('home/.fah/logs/connector.log')),
        contains('kept after retry'),
      );
      expect(
        await readBack(pathIn('home/.fah/logs/connector.log')),
        isNot(contains('dropped')),
      );
    },
  );

  test(
    'a sink whose write errors through `done` is dropped and reopened, never an unhandled async error',
    () async {
      final path = pathIn('home/.fah/logs/connector.log');
      var opens = 0;
      final log = ConnectorFileLog(
        logPath: path,
        now: () => now,
        open: (p) {
          opens++;
          // The first sink's underlying consumer fails every write.
          if (opens == 1) return IOSink(_FailingConsumer());
          return File(p).openWrite(mode: FileMode.append);
        },
      );
      log.write('first line hits the failing sink');
      // Let the error surface through `done` before the next write.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      log.write('second line reopens the file');
      await log.close();
      expect(opens, 2);
      expect(await readBack(path), contains('second line reopens the file'));
    },
  );

  test(
    'after close the sink ignores lines; stderr mirroring is opt-in and off by default',
    () async {
      final path = pathIn('home/.fah/logs/connector.log');
      final log = ConnectorFileLog(logPath: path, now: () => now);
      await log.close();
      log.write('ignored');
      expect(
        await File(path).exists(),
        isFalse,
        reason: 'nothing was ever written, so nothing was opened',
      );
      expect(ConnectorFileLog(logPath: path).mirrorToStderr, isFalse);
      expect(
        ConnectorFileLog(logPath: path, mirrorToStderr: true).mirrorToStderr,
        isTrue,
      );
    },
  );

  group('envFlagOn', () {
    test('FA_CONNECTOR_STDERR_LOGS semantics: set and not a falsy word', () {
      expect(envFlagOn(null), isFalse);
      expect(envFlagOn(''), isFalse);
      expect(envFlagOn('   '), isFalse);
      expect(envFlagOn('0'), isFalse);
      expect(envFlagOn('false'), isFalse);
      expect(envFlagOn(' NO '), isFalse);
      expect(envFlagOn('off'), isFalse);
      expect(envFlagOn('1'), isTrue);
      expect(envFlagOn('yes'), isTrue);
      expect(envFlagOn('stderr'), isTrue);
    });
  });

  test('isoUtcMs renders the trace-line stamp shape in UTC', () {
    expect(
      isoUtcMs(DateTime.parse('2026-12-01T17:16:59.123456+03:00')),
      '2026-12-01T14:16:59.123Z',
    );
    expect(
      isoUtcMs(DateTime.utc(2026, 1, 2, 3, 4, 5)),
      '2026-01-02T03:04:05.000Z',
    );
  });

  group('wiring guards (bin/fah*.dart)', () {
    // W2-2 (#2546) converted the bin/ `part` files to real libraries
    // imported by the entry, so the source collection follows the
    // sanctioned executable-library shape (bin_main_wiring_reg_test.dart):
    // fah.dart plus the transitive `part`/`import`/`export` closure over
    // `fah_*.dart` bin libraries. `bin/fah_hub_plugin.dart` stays out —
    // the roster guard below pins it as its own surface.
    String executableSource() {
      final buffer = StringBuffer();
      final seen = <String>{};
      void visit(String name) {
        if (!seen.add(name)) return;
        final source = File('bin/$name').readAsStringSync();
        buffer.write('\n$source');
        for (final match in RegExp(
          "^(?:part|import|export) '(fah_[^']+\\.dart)';",
          multiLine: true,
        ).allMatches(source)) {
          final next = match[1]!;
          if (next != 'fah_hub_plugin.dart') visit(next);
        }
      }

      visit('fah.dart');
      return buffer.toString();
    }

    test('the executable consumers import the standalone log library', () {
      // Partless W2-2: the parent library no longer imports the log lib
      // itself — the standalone consumers do (fah_hub_plugin.dart's
      // import is pinned in the roster guard below).
      for (final file in ['bin/fah_connector.dart', 'bin/fah_network.dart']) {
        expect(
          File(file).readAsStringSync(),
          contains("import 'fah_connector_log.dart';"),
          reason: file,
        );
      }
      // The closure includes bin/fah_connector_log.dart itself, so the
      // construction stays pinned no matter which library declares it.
      expect(executableSource(), contains('ConnectorFileLog('));
    });

    test('the daemon host gets the onLog seam (and closes the log on exit)', () {
      final daemon = File('bin/fah_connector.dart').readAsStringSync();
      expect(daemon, contains('.fah/logs/connector.log'));
      expect(
        daemon,
        contains(
          "mirrorToStderr: envFlagOn(Platform.environment['FA_CONNECTOR_STDERR_LOGS'])",
        ),
      );
      expect(daemon, contains("traceSide: 'daemon',"));
      expect(daemon, contains('onLog: log.write,'));
      expect(daemon, contains('await log.close();'));
    });

    test(
      'both one-shot roster readers route their onLog into connector.log',
      () {
        for (final file in [
          'bin/fah_network.dart',
          'bin/fah_hub_plugin.dart',
        ]) {
          final source = File(file).readAsStringSync();
          expect(
            source,
            contains('onLog: '),
            reason: '$file passes onLog to readCliNetworkRoster',
          );
          expect(source, contains('.fah/logs/connector.log'), reason: file);
        }
        expect(
          File('bin/fah_hub_plugin.dart').readAsStringSync(),
          contains("import 'fah_connector_log.dart';"),
        );
      },
    );
  });
}

/// A consumer whose every write fails — the shape of a disk that went away
/// under an open log.
final class _FailingConsumer implements StreamConsumer<List<int>> {
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    throw const FileSystemException('io error');
  }

  @override
  Future<void> close() async {}
}
