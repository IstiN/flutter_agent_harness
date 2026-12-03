// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2592: a PATH-launched compiled `fa` must still be able to re-spawn
// itself (connector daemon, mailbox wake). `Platform.script` is argv[0]
// based in AOT — `<cwd>/fa`, which does not exist — so the resolver is
// pinned to the RESOLVED executable, and only a Dart VM / AOT runtime
// yields the "no binary of our own" null (the `fa` on PATH fallback).
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('resolveWakeExecutable (gh-2592)', () {
    test('a compiled snapshot resolves to its own real path', () {
      expect(
        resolveWakeExecutable(
          resolvedExecutable: '/Users/u/.local/bin/fa',
          pathSeparator: '/',
        ),
        '/Users/u/.local/bin/fa',
      );
    });

    test('a `dart run` VM has no spawnable binary of its own → null', () {
      for (final vm in ['/opt/dart/bin/dart', '/opt/dart/bin/dart.exe']) {
        expect(
          resolveWakeExecutable(resolvedExecutable: vm, pathSeparator: '/'),
          isNull,
          reason: vm,
        );
      }
    });

    test('an AOT runtime (dart compile aot-snapshot) → null too', () {
      expect(
        resolveWakeExecutable(
          resolvedExecutable: '/opt/dart/bin/dartaotruntime',
          pathSeparator: '/',
        ),
        isNull,
      );
    });

    test('windows separators and case are handled', () {
      expect(
        resolveWakeExecutable(
          resolvedExecutable: r'C:\tools\FA.exe',
          pathSeparator: r'\',
        ),
        r'C:\tools\FA.exe',
      );
      expect(
        resolveWakeExecutable(
          resolvedExecutable: r'C:\dart\Dart.exe',
          pathSeparator: r'\',
        ),
        isNull,
      );
    });

    test('this `dart` test process resolves to null (the VM)', () {
      // This test runs under the `dart` VM → null (the documented
      // behaviour for `dart run`); bin's wakeExecutable delegates to this.
      expect(
        resolveWakeExecutable(
          resolvedExecutable: Platform.resolvedExecutable,
          pathSeparator: Platform.pathSeparator,
        ),
        isNull,
      );
    });
  });

  test('wakeExecutable never reads Platform.script (the AOT argv[0] trap)', () {
    final source = File('bin/fah_util.dart').readAsStringSync();
    expect(source, isNot(contains('Platform.script.toFilePath()')));
  });
}
