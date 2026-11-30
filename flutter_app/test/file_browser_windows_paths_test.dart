import 'dart:io';

import 'package:fa/ui/widgets/file_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_test/flutter_test.dart';

/// gh-2536 — Windows drive-letter paths in the Files browser.
///
/// The browser used to treat `/` as the only separator and `/`-prefixed
/// paths as the only absolute form: a session folder `D:\git\fa` was
/// either glued onto the env cwd (`C:\...\app/D:\git\fa`) or turned into
/// a POSIX-absolute `/D:\git\fa`. Both are invalid Win32 paths and
/// Directory.list fails with OS error 123 — the raw OS message
/// "Directory listing failed" filled the panel and the session looked
/// dead. The fix splits segments on both separators, detects
/// drive-rooted/UNC absolute paths before the cwd prefix, and emits
/// `D:/git/fa` (no leading slash) for them.

Widget _wrap(Widget child) {
  return MaterialApp(home: Scaffold(body: child));
}

Future<Directory> _makeTempRoot() async {
  final dir = await Directory.systemTemp.createTemp('fa_browser_gh2536');
  await File(
    '${dir.path}${Platform.pathSeparator}win_probe.txt',
  ).writeAsString('listed through the drive path');
  return dir;
}

void main() {
  tearDownAll(() async {
    // Leftover temp roots are best-effort cleaned by the OS temp sweep;
    // per-test cleanup happens in addTearDown below.
  });

  testWidgets('an absolute initialPath outside the env cwd lists directly '
      '(Windows drive paths used to glue into cwd-prefixed monsters)', (
    tester,
  ) async {
    // Real filesystem IO must run on the REAL event loop: awaited
    // directly in the testWidgets fake-async zone the createTemp future
    // never completes, and the browser's listDir continuation started by
    // pumpWidget never resumes either (gh-2536 CI: this test timed out
    // after 10 minutes with the spinner still up).
    final cwdRoot = (await tester.runAsync(() => _makeTempRoot()))!;
    final target = (await tester.runAsync(() => _makeTempRoot()))!;
    addTearDown(() async {
      await tester.runAsync(() async {
        await cwdRoot.delete(recursive: true);
        await target.delete(recursive: true);
      });
    });
    final env = LocalExecutionEnv(cwd: cwdRoot.path);
    await tester.runAsync(() async {
      await tester.pumpWidget(
        _wrap(FileBrowser(env: env, initialPath: target.path)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    });
    // Flush the real event loop again so the listDir continuation lands
    // BEFORE the fake-zone settle: a still-spinning loader would keep
    // pumpAndSettle pumping forever (gh-2536 CI 10-minute timeout).
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    await tester.pumpAndSettle();

    expect(find.text('win_probe.txt'), findsOneWidget);
    expect(find.text('Directory listing failed'), findsNothing);
    expect(find.text('Could not list folder'), findsNothing);
  });

  testWidgets(
    'a drive-letter session folder rebases case-insensitively onto the '
    'env cwd and opens as the root listing (Windows only)',
    (tester) async {
      if (!Platform.isWindows) return;
      // Same real-event-loop IO rule as the first test (gh-2536).
      final target = (await tester.runAsync(() => _makeTempRoot()))!;
      addTearDown(() async {
        await tester.runAsync(() => target.delete(recursive: true));
      });
      // The stored root may differ in drive-letter case from the picked
      // path (NTFS is case-insensitive); the rebase must still match.
      final variant = target.path.startsWith(r'D:')
          ? target.path.replaceFirst('D:', 'd:')
          : target.path.replaceRange(0, 1, target.path[0].toLowerCase());
      final env = LocalExecutionEnv(cwd: target.path);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          _wrap(FileBrowser(env: env, initialPath: variant)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      });
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('win_probe.txt'), findsOneWidget);
      expect(find.text('Directory listing failed'), findsNothing);
    },
  );

  test('LocalExecutionEnv.absolutePath keeps Windows-absolute forms '
      'unprefixed (UNC and bare drive roots, gh-2536 round 2)', () {
    if (!Platform.isWindows) return;
    final env = LocalExecutionEnv(cwd: r'C:\some\app');
    // UNC paths are absolute on Windows — the resolver must not glue the
    // cwd onto them (a mid-path backslash is not a UNC intro).
    expect(
      env.absolutePath(r'\\host/share/x'),
      completion(
        isA<Ok<String, FileError>>().having(
          (r) => r.value,
          'resolved',
          r'\\host/share/x',
        ),
      ),
    );
    // Bare drive roots are drive-absolute too; gluing cwd onto `D:` is
    // always invalid Win32 (mid-path colon, errno 123).
    expect(
      env.absolutePath('d:'),
      completion(
        isA<Ok<String, FileError>>().having((r) => r.value, 'resolved', 'd:'),
      ),
    );
  });

  testWidgets('up-navigation stops at the drive root and never strands '
      'the panel between namespaces (Windows only)', (tester) async {
    if (!Platform.isWindows) return;
    // The env cwd must NOT contain the initial path: with cwd ==
    // initialPath the rebase branch starts the panel at the relative
    // cwd root where Up is already disabled — the leg would never tap
    // and pass vacuously on the pre-fix tree too (round-3 review).
    final cwdRoot = await _makeTempRoot();
    final target = await _makeTempRoot();
    addTearDown(() async {
      await cwdRoot.delete(recursive: true);
      await target.delete(recursive: true);
    });
    final env = LocalExecutionEnv(cwd: cwdRoot.path);
    await tester.pumpWidget(
      _wrap(FileBrowser(env: env, initialPath: target.path)),
    );
    await tester.pumpAndSettle();

    // Walk up until the button disables (at the drive segment): every
    // intermediate level must list cleanly — before the fix, one Up past
    // the drive root silently re-rooted the panel onto the env cwd.
    final upButton = find.byWidgetPredicate(
      (w) =>
          w is IconButton &&
          w.icon is Icon &&
          (w.icon as Icon).icon == Icons.arrow_upward,
    );
    final upDisabled = find.byWidgetPredicate(
      (w) =>
          w is IconButton &&
          w.icon is Icon &&
          (w.icon as Icon).icon == Icons.arrow_upward &&
          w.onPressed == null,
    );
    var taps = 0;
    for (; taps < 24; taps++) {
      if (tester.any(upDisabled)) break;
      await tester.tap(upButton.first);
      await tester.pumpAndSettle();
      expect(find.text('Directory listing failed'), findsNothing);
      expect(find.text('Could not list folder'), findsNothing);
      // The stale-label symptom: at the drive root the breadcrumb must
      // never degrade to the POSIX root '/'.
      expect(find.text('/'), findsNothing);
    }
    // The walk must have REACHED the guarded state, not started there.
    expect(taps, greaterThan(0));
    expect(upDisabled, findsOneWidget);
    // The namespace root crumb (round 4): at the guarded state the
    // breadcrumb shows the drive root `X:\` — not '/', not nothing.
    expect(find.text('${target.path[0]}:\\'), findsOneWidget);
  });
}
