@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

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
}
