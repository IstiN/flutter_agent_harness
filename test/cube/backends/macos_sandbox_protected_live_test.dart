/// Live macOS kernel check for host-protected paths: under an rw-everywhere
/// (L3-shaped) cube a `deny` protection still hides a directory from
/// `cat`/`ls`/`grep -r`, and an `ro` protection blocks writes while reads
/// keep working.
///
/// Skipped where `sandbox-exec` is unavailable or the host is itself
/// sandboxed (see `macos_sandbox_live_test.dart`).
library;

import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

final bool _liveMacOs =
    Platform.isMacOS &&
    Process.runSync('which', ['sandbox-exec']).exitCode == 0;

final bool _hostAlreadySandboxed = () {
  try {
    File('/etc/hosts').readAsStringSync();
    return false;
  } catch (_) {
    return true;
  }
}();

void main() {
  group(
    'macOS kernel host protections live',
    () {
      late String root;
      late String profilePath;

      setUp(() {
        root = Directory.systemTemp
            .createTempSync('fah-cube-protect-')
            .resolveSymbolicLinksSync();
        Directory('$root/sessions/other').createSync(recursive: true);
        File('$root/sessions/other/a.jsonl').writeAsStringSync('answer 42');
        Directory('$root/work/.fah/cubes').createSync(recursive: true);
        File('$root/work/.fah/cubes/l3.yaml').writeAsStringSync('cube');
        final spec =
            CubeSpec(
              name: 'l3-wide',
              backend: CubeBackendMode.kernel,
              tools: const CubeToolPolicy(allow: {'*'}),
              filesystem: CubeFsPolicy(
                workspace: '$root/work',
                mounts: const [
                  CubeMount(path: '/', access: CubePathAccess.readWrite),
                ],
              ),
            ).withHostProtections([
              CubeMount(path: '$root/sessions', access: CubePathAccess.deny),
              CubeMount(
                path: '$root/work/.fah/cubes',
                access: CubePathAccess.readOnly,
              ),
            ]);
        profilePath = '$root/live.sb';
        File(profilePath).writeAsStringSync(
          const MacOsSandboxBackend().buildSandboxProfile(
            spec,
            workspaceRoot: '$root/work',
          ),
        );
      });

      tearDown(() => Directory(root).deleteSync(recursive: true));

      Future<ProcessResult> run(String command) => Process.run('/bin/sh', [
        '-c',
        'cd ${shellQuote('$root/work')} && '
            '${const MacOsSandboxBackend().wrapCommand(command, profilePath: profilePath)}',
      ]);

      test('a deny protection hides the session store', () async {
        for (final command in [
          'cat ../sessions/other/a.jsonl',
          'ls ../sessions',
          'grep -r answer ../sessions',
        ]) {
          final result = await run(command);
          expect(result.exitCode, isNot(0), reason: command);
          expect(result.stdout, isNot(contains('answer')), reason: command);
        }
        final sibling = await run('grep -r answer ..');
        expect(sibling.stdout, isNot(contains('answer 42')));
      });

      test('an ro protection blocks writes but not reads', () async {
        final write = await run('echo x > .fah/cubes/l3.yaml');
        expect(write.exitCode, isNot(0));
        expect(
          File('$root/work/.fah/cubes/l3.yaml').readAsStringSync(),
          'cube',
        );
        final read = await run('cat .fah/cubes/l3.yaml');
        expect(read.stdout, 'cube');
        final elsewhere = await run('echo x > notes.md');
        expect(elsewhere.exitCode, 0, reason: elsewhere.stderr.toString());
      });
    },
    skip: !_liveMacOs
        ? 'live macOS kernel mode: sandbox-exec not on this host'
        : _hostAlreadySandboxed
        ? 'live macOS kernel mode: host is itself sandboxed'
        : false,
  );
}
