/// Host-protected paths (`SandboxedExecutionEnv.protectedPaths`,
/// `CubeSpec.withHostProtections`): the session store stays unreadable and
/// the cube's own manifests unwritable, whatever the manifest grants — in
/// the fs guard, the policy engine and both kernel profiles.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

const home = '/home/agent';
const sessions = '$home/.fah/sessions';

/// L3-shaped: reads and writes everywhere.
const wideOpen = CubeSpec(
  name: 'wide',
  tools: CubeToolPolicy(allow: {'*'}),
  filesystem: CubeFsPolicy(
    workspace: '/work',
    mounts: [CubeMount(path: '/', access: CubePathAccess.readWrite)],
  ),
);

const protections = [
  CubeMount(path: '~/.fah/sessions', access: CubePathAccess.deny),
  CubeMount(path: '.fah/cubes', access: CubePathAccess.readOnly),
];

SandboxedExecutionEnv sandbox(CubeSpec spec) => SandboxedExecutionEnv(
  MemoryExecutionEnv(cwd: '/work'),
  spec,
  homeDir: home,
  workspaceRoot: '/work',
  protectedPaths: protections,
);

void main() {
  group('CubeFsPolicy protections', () {
    final policy = wideOpen.filesystem.withProtectedMounts(const [
      CubeMount(path: sessions, access: CubePathAccess.deny),
      CubeMount(path: '/work/.fah/cubes', access: CubePathAccess.readOnly),
    ]);

    test('clamp over a broader rw grant, never widen', () {
      expect(policy.accessFor('$sessions/a.jsonl'), CubePathAccess.deny);
      expect(
        policy.accessFor('/work/.fah/cubes/x.yaml'),
        CubePathAccess.readOnly,
      );
      expect(policy.accessFor('/work/src/a.dart'), CubePathAccess.readWrite);
      final narrow = const CubeFsPolicy(workspace: '/work').withProtectedMounts(
        const [CubeMount(path: '/etc', access: CubePathAccess.readWrite)],
      );
      expect(narrow.accessFor('/etc/hosts'), CubePathAccess.deny);
    });

    test('a deeper manifest mount cannot re-open a protected path', () {
      const mounts = CubeFsPolicy(
        workspace: '/work',
        mounts: [CubeMount(path: sessions, access: CubePathAccess.readWrite)],
      );
      final clamped = mounts.withProtectedMounts(const [
        CubeMount(path: '$home/.fah', access: CubePathAccess.deny),
      ]);
      expect(clamped.accessFor('$sessions/x'), CubePathAccess.deny);
      expect(clamped.withWorkspace('/other').protectedMounts, hasLength(1));
    });

    test('protectsWithin flags ancestors of narrowing protections', () {
      expect(policy.protectsWithin('$home/.fah'), isTrue);
      expect(policy.protectsWithin('/work'), isTrue);
      expect(policy.protectsWithin('/work/src'), isFalse);
      expect(policy.protectedAccessFor('$sessions/x'), CubePathAccess.deny);
      expect(policy.protectedAccessFor('/work/src'), isNull);
    });
  });

  group('SandboxedExecutionEnv protectedPaths', () {
    test('the session store vanishes from file tools under rw /', () async {
      final env = sandbox(wideOpen);
      final read = await env.readTextFile('$sessions/other.jsonl');
      expect(read.errorOrNull!.code, FileErrorCode.notFound);
      expect((await env.listDir(sessions)).isOk, isFalse);
      expect((await env.exists(sessions)).valueOrNull, isFalse);
      expect(env.activeSpec, same(wideOpen));
    });

    test('cube manifests and the loaded manifest stay read-only', () async {
      final env = sandbox(wideOpen.withSourcePath('/cfg/my.yaml'));
      final write = await env.writeFile('.fah/cubes/l1.yaml', 'x');
      expect(write.errorOrNull!.code, FileErrorCode.permissionDenied);
      final manifest = await env.writeFile('/cfg/my.yaml', 'x');
      expect(manifest.errorOrNull!.code, FileErrorCode.permissionDenied);
      expect((await env.writeFile('/work/notes.md', 'x')).isOk, isTrue);
    });

    test('a recursive remove of an ancestor is refused', () async {
      final env = sandbox(wideOpen);
      final removal = await env.remove('$home/.fah', recursive: true);
      expect(removal.errorOrNull!.message, contains('protected path'));
    });

    test('enforcedSpec expands ~ for the kernel profile', () {
      final enforced = sandbox(wideOpen).enforcedSpec(wideOpen);
      expect(enforced.filesystem.protectedMounts.map((m) => m.path), [
        sessions,
        '/work/.fah/cubes',
      ]);
      expect(enforced.toCanonicalMap(), wideOpen.toCanonicalMap());
    });
  });

  group('CubePolicyEngine protected operands', () {
    final engine = CubePolicyEngine(
      wideOpen.withHostProtections(const [
        CubeMount(path: sessions, access: CubePathAccess.deny),
        CubeMount(path: '/work/.fah/cubes', access: CubePathAccess.readOnly),
      ]),
      homeDir: home,
      workspaceRoot: '/work',
    );

    for (final command in [
      'cat ~/.fah/sessions/x.jsonl',
      r'grep -r answer $HOME/.fah/sessions',
      r'cat ${HOME}/.fah/sessions/a',
      'ls ~/.fah/s*',
      'rg answer ~',
      'find .. -name "*.jsonl"',
      'tail --file=$sessions/a',
      'echo hi > .fah/cubes/l1-core.yaml',
    ]) {
      test('denies: $command', () {
        expect(engine.checkCommand(command).allowed, isFalse);
      });
    }

    for (final command in [
      'ls ~',
      'cat ./src/main.dart',
      'grep -r todo .',
      'cat .fah/cubes/l1-core.yaml',
      'echo hello',
    ]) {
      test('allows: $command', () {
        expect(engine.checkCommand(command).allowed, isTrue);
      });
    }
  });

  group('kernel profiles', () {
    final enforced = wideOpen.withHostProtections(const [
      CubeMount(path: sessions, access: CubePathAccess.deny),
      CubeMount(path: '/work/.fah/cubes', access: CubePathAccess.readOnly),
    ]);

    test('macOS emits the clamps after every allow', () {
      final profile = const MacOsSandboxBackend().buildSandboxProfile(
        enforced,
        workspaceRoot: '/work',
      );
      final lines = profile.split('\n');
      final lastAllow = lines.lastIndexWhere((l) => l.startsWith('(allow'));
      final readDeny = lines.indexOf('(deny file-read* (subpath "$sessions"))');
      expect(readDeny, greaterThan(lastAllow));
      expect(
        lines,
        contains('(deny file-write* (subpath "/work/.fah/cubes"))'),
      );
      expect(
        lines,
        isNot(contains('(deny file-read* (subpath "/work/.fah/cubes"))')),
      );
    });

    test('Linux hides deny paths and re-binds ro paths', () {
      final script = LinuxUnshareBackend(
        spec: enforced,
        workspaceRoot: '/work',
      ).buildProfile(enforced, workspaceRoot: '/work');
      expect(
        script,
        contains("mount -t tmpfs -o ro,size=4k fa_cube '$sessions'"),
      );
      expect(script, contains("mount -o remount,ro,bind '/work/.fah/cubes'"));
    });
  });
}
