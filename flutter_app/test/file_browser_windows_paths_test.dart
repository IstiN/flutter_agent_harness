import 'dart:io';

import 'package:fa/ui/widgets/file_browser.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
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

    expect(find.text('win_probe.txt'), findsOneWidget);
    expect(find.text('Directory listing failed'), findsNothing);
    expect(find.text('Could not list folder'), findsNothing);
  });

  testWidgets(
    'a drive-letter session folder rebases case-insensitively onto the '
    'env cwd and opens as the root listing (Windows only)',
    (tester) async {
      if (!Platform.isWindows) return;
      final target = await _makeTempRoot();
      addTearDown(() async {
        await target.delete(recursive: true);
      });
      // The stored root may differ in drive-letter case from the picked
      // path (NTFS is case-insensitive); the rebase must still match.
      final variant = target.path.startsWith(r'D:')
          ? target.path.replaceFirst('D:', 'd:')
          : target.path.replaceRange(0, 1, target.path[0].toLowerCase());
      final env = LocalExecutionEnv(cwd: target.path);
      await tester.pumpWidget(
        _wrap(FileBrowser(env: env, initialPath: variant)),
      );
      await tester.pumpAndSettle();

      expect(find.text('win_probe.txt'), findsOneWidget);
      expect(find.text('Directory listing failed'), findsNothing);
    },
  );
}
