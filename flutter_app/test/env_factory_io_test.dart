import 'dart:io';
import 'dart:typed_data';

import 'package:fa/sandbox/env_factory_io.dart' as app_env;
import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/sandbox/wasm_shell.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/backup_exclusion.dart' as backup;
import 'package:fa/services/project_folder_channel.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/project_mount_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:wasm_run/wasm_run.dart';

void main() {
  group('desktopHomeDir (gh-1276 review: CLI parity on Windows)', () {
    test('falls back to USERPROFILE when HOME is unset', () {
      // The CLI's homeDirectory() (lib/src/cli/cli_config.dart) falls
      // back to USERPROFILE on Windows, where HOME is typically unset.
      // The app must mirror it — otherwise a Windows desktop build keeps
      // a user memory store disjoint from the CLI's %USERPROFILE%/.fah.
      final home = app_env.desktopHomeDir({'USERPROFILE': r'C:\Users\me'});
      expect(home, r'C:\Users\me');
    });

    test('HOME wins when both are set (bin/fah.dart order)', () {
      // bin/fah.dart resolves `HOME ?? USERPROFILE` everywhere; the CLI
      // config loader prefers USERPROFILE only on Windows.
      final home = app_env.desktopHomeDir({
        'HOME': '/posix-home',
        'USERPROFILE': r'C:\Users\me',
      });
      expect(home, Platform.isWindows ? r'C:\Users\me' : '/posix-home');
    });
  });

  group('SandboxedExecutionEnv', () {
    late Directory hostRoot;
    late app_env.SandboxedExecutionEnv env;

    setUp(() {
      hostRoot = Directory.systemTemp.createTempSync('fah_sandbox_test_');
      env = app_env.SandboxedExecutionEnv(
        LocalExecutionEnv(cwd: hostRoot.path),
        hostRoot.path,
      );
    });

    tearDown(() {
      if (hostRoot.existsSync()) {
        hostRoot.deleteSync(recursive: true);
      }
    });

    test(
      'maps sandbox-absolute paths into the host sandbox directory',
      () async {
        (await env.writeFile('/notes/a.txt', 'hello')).getOrThrow();
        expect(
          File('${hostRoot.path}/notes/a.txt').readAsStringSync(),
          'hello',
        );
      },
    );

    test('resolves relative paths against the host cwd', () async {
      (await env.writeFile('b.txt', 'rel')).getOrThrow();
      expect(File('${hostRoot.path}/b.txt').readAsStringSync(), 'rel');

      // The file browser navigates with paths relative to env.cwd.
      final entries = (await env.listDir('.')).getOrThrow();
      expect(entries.map((e) => e.name), contains('b.txt'));
    });

    test('does not re-map paths built from env.cwd', () async {
      // env.cwd is a host path; appending to it and passing the result back
      // through the env must not apply the sandbox prefix a second time.
      final hostPath = '${env.cwd}/sessions/x.jsonl';
      (await env.writeFile(hostPath, 'data')).getOrThrow();
      expect(File(hostPath).readAsStringSync(), 'data');
      expect(
        Directory('${hostRoot.path}${hostRoot.path}').existsSync(),
        isFalse,
      );
    });

    test('absolutePath is idempotent for cwd-derived paths', () async {
      final once = (await env.absolutePath('${env.cwd}/sessions')).getOrThrow();
      expect(once, '${hostRoot.path}/sessions');
      final twice = (await env.absolutePath(once)).getOrThrow();
      expect(twice, once);
    });

    test('JsonlSessionRepo stores sessions under <sandbox>/sessions', () async {
      // Mirrors AgentService._withEnv, which builds the repo with
      // sessionsRoot = '${env.cwd}/sessions'.
      final repo = JsonlSessionRepo(
        fs: env,
        sessionsRoot: '${env.cwd}/sessions',
      );
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: 'test-provider'),
      );
      await session.appendMessage(
        UserMessage(
          content: [TextContent(text: 'hi')],
          timestamp: DateTime.now(),
        ),
      );

      // The session file lands under an encoded-cwd directory inside the
      // sandbox host directory…
      final sessionsDir = Directory('${hostRoot.path}/sessions');
      expect(sessionsDir.existsSync(), isTrue);
      final jsonlFiles = sessionsDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.jsonl'))
          .toList();
      expect(jsonlFiles, hasLength(1));
      expect(jsonlFiles.single.readAsStringSync(), contains('hi'));

      // …and NOT in a nested '<sandbox>/<host-path>/sessions' directory:
      // the sandbox root must contain nothing but the sessions directory.
      expect(hostRoot.listSync().map((e) => e.path), [
        '${hostRoot.path}/sessions',
      ]);
      expect(
        Directory('${hostRoot.path}${hostRoot.path}').existsSync(),
        isFalse,
      );
    });

    test('listDir FileInfo paths round-trip through the env', () async {
      (await env.writeFile('/dir/c.txt', 'roundtrip')).getOrThrow();
      final entries = (await env.listDir('/dir')).getOrThrow();
      final info = entries.singleWhere((e) => e.name == 'c.txt');
      // FileInfo.path is host-space; feeding it back must read the same file.
      expect((await env.readTextFile(info.path)).getOrThrow(), 'roundtrip');
    });
  });

  group('createPlatformEnv builders (issue #568)', () {
    late Directory appSupport;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      appSupport = Directory.systemTemp.createTempSync('fah_app_support_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(appSupport);
    });

    tearDown(() {
      if (appSupport.existsSync()) appSupport.deleteSync(recursive: true);
    });

    test(
      'createDesktopEnv builds the env on the app-support directory',
      () async {
        final env = await app_env.createDesktopEnv();
        expect(env.cwd, appSupport.path);
        // Issue #583: every desktop platform layers mountedDesktopEnv over
        // the app-support base for the optional /project mount (the
        // selector-backed pick on Windows/Linux, bookmarks on macOS), so
        // the returned env is a ProjectMountEnv — the #568 contract lives
        // in the wrapped base: the app-support-backed LocalExecutionEnv
        // surfaces through the wrapper's cwd passthrough with no mount
        // active.
        expect(env, isA<ProjectMountEnv>());
        final wrapper = env as ProjectMountEnv;
        expect(wrapper.mountedRoot, isNull);
        expect(wrapper.mountUnavailable, isNull);
      },
    );

    test(
      'applyStoredMount exposes a granted bookmark as the mounted root',
      () async {
        final (mountEnv, stored) = await _mountWithStoredMount();
        app_env.applyStoredMount(mountEnv, stored, granted: true);
        expect(mountEnv.mountedRoot, '/proj');
        expect(mountEnv.mountUnavailable, isNull);
      },
    );

    test('applyStoredMount surfaces a refused bookmark as stale', () async {
      final (mountEnv, stored) = await _mountWithStoredMount();
      app_env.applyStoredMount(mountEnv, stored, granted: false);
      expect(mountEnv.mountedRoot, isNull);
      expect(mountEnv.mountUnavailable, '/proj');
    });

    test(
      'restoreProjectMount mounts the RESOLVED path and re-persists it',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        const channel = MethodChannel('fah/project_folder');
        final calls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              calls.add(call.method);
              if (call.method == 'startAccessingResolved') {
                return <String, String>{
                  'path': '/resolved/container',
                  'bookmark': 'fresh-bm',
                };
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        final (mountEnv, stored) = await _mountWithStoredMount();
        await app_env.restoreProjectMount(
          mountEnv,
          stored,
          const ProjectFolderChannelOps(),
        );
        // The iOS stale-bookmark case: the resolved container path wins
        // over the serialized one, and the fresh grant is re-persisted so
        // the next boot does not repeat the stale resolution.
        expect(mountEnv.mountedRoot, '/resolved/container');
        expect(mountEnv.mountUnavailable, isNull);
        final persisted = (await ProjectMountStore.load(mountEnv))!;
        expect(persisted.path, '/resolved/container');
        expect(persisted.bookmark, 'fresh-bm');
        expect(persisted.scoped, stored.scoped);
        expect(calls, ['startAccessingResolved']);
      },
    );
    test(
      'mountedDesktopEnv without a stored mount is a plain wrapper',
      () async {
        final baseEnv = LocalExecutionEnv(
          cwd: Directory.systemTemp.createTempSync('fah_base_').path,
        );
        addTearDown(() => Directory(baseEnv.cwd).deleteSync(recursive: true));
        final env = await app_env.mountedDesktopEnv(baseEnv) as ProjectMountEnv;
        expect(env.mountedRoot, isNull);
        expect(env.mountUnavailable, isNull);
        expect(env.cwd, baseEnv.cwd);
      },
    );
  });

  group('createMobileSandboxEnv fallback (issue #640)', () {
    late Directory appSupport;
    late Directory documents;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      appSupport = Directory.systemTemp.createTempSync('fah_app_support_');
      documents = Directory.systemTemp.createTempSync('fah_documents_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(
        appSupport,
        documents,
      );
      AppLog.reset();
    });

    tearDown(() {
      AppLog.reset();
      for (final dir in [appSupport, documents]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('a failing WasiSandboxShell.load falls back to MemoryShell', () async {
      final env = await app_env.createMobileSandboxEnv(
        loadShell: (_, _) async =>
            throw StateError('PanicException: python.wasm'),
      );
      expect(env, isA<PersistentWebExecutionEnv>());
      expect(resolveProjectMountEnv(env), isNotNull);
      expect(projectMountBackendAvailable(env), isFalse);
      // The fallback shell answers basic commands in memory.
      final r = await env.exec('echo ok');
      expect(r.valueOrNull!.exitCode, 0);
      expect(r.valueOrNull!.stdout, contains('ok'));
    });
    test('the fallback never offers a native project-folder mount', () async {
      final env = await app_env.createMobileSandboxEnv(
        loadShell: (_, _) async => throw StateError('skip the wasm shell'),
      );
      expect(env, isA<PersistentWebExecutionEnv>());
      expect(resolveProjectMountEnv(env), isNotNull);
      expect(projectMountBackendAvailable(env), isFalse);
      expect(env.cwd, isNot('/project'));
    });

    test('the fallback clears a restored mount it cannot honor', () async {
      final env = await app_env.createMobileSandboxEnv(
        loadShell: (mount, _) async {
          mount.mountedRoot = '/previously/granted';
          throw StateError('WASI unavailable');
        },
      );
      expect(projectMountBackendAvailable(env), isFalse);
      expect(resolveProjectMountEnv(env)!.mountedRoot, isNull);
      expect(env.cwd, isNot('/project'));
    });

    test('the fallback logs an informational warning line', () async {
      await app_env.createMobileSandboxEnv(
        loadShell: (_, _) async =>
            throw StateError('PanicException: python.wasm'),
      );
      final log = AppLog.dump();
      expect(log, contains('falling back to MemoryShell'));
      expect(log, contains('PanicException'));
    });
  });

  group('createMobileSandboxEnv live native project mount', () {
    late Directory appSupport;
    late Directory documents;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      appSupport = Directory.systemTemp.createTempSync('fah_app_support_');
      documents = Directory.systemTemp.createTempSync('fah_documents_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(
        appSupport,
        documents,
      );
    });

    tearDown(() {
      for (final dir in [appSupport, documents]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('mount, explicit root, jobs, unmount and remount stay live', () async {
      final project = Directory('${appSupport.path}/granted')..createSync();
      final sandbox = Directory('${documents.path}/fah_sandbox');
      late ProjectMountEnv mount;
      final env = await app_env.createMobileSandboxEnv(
        loadShell: (projectMount, sandboxHostPath) async {
          mount = projectMount;
          return _testWasiShell(projectMount, sandboxHostPath);
        },
      );
      final background = env as BackgroundShell;
      expect(resolveProjectMountEnv(env), same(mount));
      expect(projectMountBackendAvailable(env), isTrue);
      expect(env.cwd, sandbox.path);

      Future<void> expectJob(
        String id,
        String logPath,
        String hostLogPath,
        String expectedPwd, {
        String? cwd,
      }) async {
        final result = await background.startShellJob(
          'pwd',
          id: id,
          logPath: logPath,
          options: cwd == null ? null : ShellExecOptions(cwd: cwd),
        );
        expect(result.isOk, isTrue, reason: result.errorOrNull?.message);
        await result.valueOrNull!.settled.timeout(const Duration(seconds: 5));
        expect(File(hostLogPath).readAsStringSync(), expectedPwd);
      }

      final ops = _FakeFolderOps(project.path);
      var applyNotifications = 0;
      void onApplied() => applyNotifications++;

      (await env.writeFile('/container.txt', 'container')).getOrThrow();
      final picked = await pickAndApplyProjectMount(
        env: env,
        ops: ops,
        onApplied: onApplied,
      );
      expect(picked, project.path);
      expect(applyNotifications, 1);
      expect(ops.startCount, 1);
      final stored = (await ProjectMountStore.load(env))!;
      expect(stored.path, project.path);
      expect(File('${sandbox.path}/project_mount.json').existsSync(), isTrue);
      expect(File('${project.path}/project_mount.json').existsSync(), isFalse);
      expect(env.cwd, '/project');
      (await env.writeFile('/project/one.txt', 'one')).getOrThrow();
      expect(File('${project.path}/one.txt').readAsStringSync(), 'one');
      expect(File('${sandbox.path}/project/one.txt').existsSync(), isFalse);
      expect(
        (await env.readTextFile('/container.txt')).getOrThrow(),
        'container',
      );

      final mountedEntries = (await env.listDir('/project')).getOrThrow();
      final one = mountedEntries.singleWhere(
        (entry) => entry.name == 'one.txt',
      );
      expect((await env.readTextFile(one.path)).getOrThrow(), 'one');

      final mountedExec = await env.exec('pwd');
      expect(mountedExec.valueOrNull!.stdout, '/project\n');
      final rootExec = await env.exec(
        'pwd',
        options: const ShellExecOptions(cwd: '/'),
      );
      expect(rootExec.valueOrNull!.stdout, '/\n');

      await expectJob(
        'mounted',
        '/project/.fah/bash_jobs/mounted.log',
        '${project.path}/.fah/bash_jobs/mounted.log',
        '/project\n',
      );
      await expectJob(
        'explicit-root',
        '/.fah/bash_jobs/explicit-root.log',
        '${sandbox.path}/.fah/bash_jobs/explicit-root.log',
        '/\n',
        cwd: '/',
      );

      expect(
        await unapplyProjectMount(env: env, ops: ops, onApplied: onApplied),
        isTrue,
      );
      expect(applyNotifications, 2);
      expect(ops.stopCount, 1);
      expect(await ProjectMountStore.load(env), isNull);
      expect(env.cwd, sandbox.path);
      expect(
        (await env.readTextFile('/container.txt')).getOrThrow(),
        'container',
      );
      await expectJob(
        'unmounted',
        '/.fah/bash_jobs/unmounted.log',
        '${sandbox.path}/.fah/bash_jobs/unmounted.log',
        '/\n',
      );

      expect(
        await pickAndApplyProjectMount(
          env: env,
          ops: ops,
          onApplied: onApplied,
        ),
        project.path,
      );
      expect(applyNotifications, 3);
      expect(ops.startCount, 2);
      (await env.writeFile('/project/two.txt', 'two')).getOrThrow();
      expect((await env.readTextFile('/project/one.txt')).getOrThrow(), 'one');
      expect(File('${project.path}/two.txt').readAsStringSync(), 'two');
      expect(File('${sandbox.path}/project/two.txt').existsSync(), isFalse);
    });
  });

  group('createMobileSandboxEnv .dap backup exclusion (gh-1730 review)', () {
    late Directory appSupport;
    late Directory documents;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      appSupport = Directory.systemTemp.createTempSync('fah_app_support_');
      documents = Directory.systemTemp.createTempSync('fah_documents_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(
        appSupport,
        documents,
      );
    });

    tearDown(() {
      backup.excludePathFromBackupOverride = null;
      for (final dir in [appSupport, documents]) {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    test('marks the sandbox .dap tree excluded from cloud backups', () async {
      final excluded = <String>[];
      backup.excludePathFromBackupOverride = (path) async {
        excluded.add(path);
      };

      await app_env.createMobileSandboxEnv(
        loadShell: (_, _) async => throw StateError('skip the wasm shell'),
      );

      // The hub config tree is created eagerly, before the hub client can
      // write a credential into it…
      final dapDir = Directory('${documents.path}/fah_sandbox/.dap');
      expect(dapDir.existsSync(), isTrue);
      // …and it — not the whole sandbox (sessions etc. stay restorable) —
      // is what the exclusion request names.
      expect(excluded, [dapDir.path]);
    });

    test('exclusion still runs when the wasm shell falls back', () async {
      // Ordering pin: the exclusion happens BEFORE the shell loads, so the
      // issue-#640 MemoryShell fallback never skips it.
      final excluded = <String>[];
      backup.excludePathFromBackupOverride = (path) async {
        excluded.add(path);
      };

      final env = await app_env.createMobileSandboxEnv(
        loadShell: (_, _) async =>
            throw StateError('PanicException: python.wasm'),
      );

      expect(env, isA<ForwardingFs>());
      expect(projectMountBackendAvailable(env), isFalse);
      final dapDir = Directory('${documents.path}/fah_sandbox/.dap');
      expect(dapDir.existsSync(), isTrue);
      expect(excluded, [dapDir.path]);
    });
  });

  group('createPlatformEnv process singleton (gh-2573 review: one writer)', () {
    late Directory appSupport;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      app_env.resetSharedPlatformEnvForTests();
      appSupport = Directory.systemTemp.createTempSync('fah_shared_env_');
      PathProviderPlatform.instance = _FakePathProviderPlatform(appSupport);
    });

    tearDown(() {
      if (appSupport.existsSync()) appSupport.deleteSync(recursive: true);
    });

    test(
      'two calls return the SAME instance — a single envelope writer',
      () async {
        final a = await app_env.createPlatformEnv();
        final b = await app_env.createPlatformEnv();
        expect(
          identical(a, b),
          isTrue,
          reason:
              'every live PersistentWebExecutionEnv instance persists its own '
              'tree over the same snapshot records (envelope + session '
              'records) — a second instance stomps the first one\'s '
              'post-restore writes: drive planes, agent files, chat sessions. '
              'The factory must hand out the process env, not a fresh one.',
        );
      },
    );

    test('explicit parameters still build an isolated instance', () async {
      final shared = await app_env.createPlatformEnv();
      final isolated = await app_env.createPlatformEnv(
        snapshotStore: InMemoryFsSnapshotStore(),
      );
      expect(
        identical(shared, isolated),
        isFalse,
        reason:
            'a caller that passes its own snapshot store wants a '
            'caller-managed env, not the shared singleton',
      );
    });

    test('two live instances over one snapshot store stomp each other — '
        'the documented failure the singleton prevents', () async {
      // Characterization of the substrate's multi-writer hazard: two
      // PersistentWebExecutionEnv instances over ONE store each persist
      // their OWN tree — the instance that flushes last erases the other
      // side's post-restore, non-session writes. This is why the factory
      // shares one env; if you came here to make two instances safe,
      // don't — keep the singleton.
      final store = InMemoryFsSnapshotStore();

      // The drive side boots and stages upload bytes.
      final driveEnv = await PersistentWebExecutionEnv.restore(
        MemoryExecutionEnv(cwd: '/'),
        store,
        persistDelay: const Duration(milliseconds: 5),
      );
      final driveStore = EnvLocalDriveStore(env: driveEnv);
      // Upload ops carry their durable bytes (readOutbox drops an upload
      // whose blob is missing).
      final bytes1 = Uint8List.fromList([1, 2, 3]);
      await driveStore.appendOutbox(
        DriveOutboxRecord(
          operationId: 'op-1',
          kind: DriveOutboxKind.upload,
          path: '/notes.md',
          bytes: bytes1,
          baseRevision: 'r1',
        ),
      );
      await driveEnv.flush();

      // The agent side boots (restores the drive envelope) and writes a
      // work file + a newer session transcript.
      final agentEnv = await PersistentWebExecutionEnv.restore(
        MemoryExecutionEnv(cwd: '/'),
        store,
        persistDelay: const Duration(milliseconds: 5),
      );
      await agentEnv.writeFile('/work/output.txt', 'agent work');
      await agentEnv.writeFile('/sessions/c1.jsonl', 'v2 transcript');
      await agentEnv.flush();

      // The drive side queues MORE bytes (the normal interleaving) and
      // saves its own full tree — the agent's /work file was never in it.
      await driveStore.appendOutbox(
        DriveOutboxRecord(
          operationId: 'op-2',
          kind: DriveOutboxKind.upload,
          path: '/second.txt',
          bytes: Uint8List.fromList([4, 5]),
          baseRevision: 'r2',
        ),
      );
      await driveEnv.flush();

      // Reload: the drive planes survive (the last flush was the drive
      // side's), but the agent's non-session work file is GONE — the
      // exact data loss the single-writer factory prevents.
      final reloaded = await PersistentWebExecutionEnv.restore(
        MemoryExecutionEnv(cwd: '/'),
        store,
        persistDelay: const Duration(milliseconds: 5),
      );
      final reloadedStore = EnvLocalDriveStore(env: reloaded);
      final ops = await reloadedStore.readOutbox();
      expect(
        ops.map((r) => r.operationId),
        containsAll(['op-1', 'op-2']),
        reason: 'the drive side staged both ops',
      );
      final work = await reloaded.readTextFile('/work/output.txt');
      expect(
        work.isErr,
        isTrue,
        reason:
            'two live instances stomp: the drive env\'s full-tree '
            'save erased the agent\'s post-restore file (the singleton '
            'factory prevents this in the shipped app)',
      );
    });

    test('the shipped composition: drive planes and agent writes through '
        'the ONE shared env both survive a reload', () async {
      final env = await app_env.createPlatformEnv();
      final store = EnvLocalDriveStore(env: env);
      await store.replaceTree('prov', const []);
      // Upload ops carry their durable bytes (readOutbox drops an upload
      // whose blob is missing).
      await store.appendOutbox(
        DriveOutboxRecord(
          operationId: 'op-1',
          kind: DriveOutboxKind.upload,
          path: '/notes.md',
          bytes: Uint8List.fromList([1, 2, 3]),
          baseRevision: 'r1',
        ),
      );
      (await env.writeFile('work/agent.txt', 'kept')).getOrThrow();

      // Reload over the same persistence home: a fresh env sees both.
      final freshEnv = LocalExecutionEnv(cwd: appSupport.path);
      final reloaded = EnvLocalDriveStore(env: freshEnv);
      expect((await reloaded.readOutbox()).single.path, '/notes.md');
      expect(
        (await freshEnv.readTextFile('work/agent.txt')).getOrThrow(),
        'kept',
      );
    });
  });
}

/// Builds a mount env with a persisted mount via the public save/load API.
Future<(ProjectMountEnv, ProjectMountStore)> _mountWithStoredMount() async {
  final baseEnv = LocalExecutionEnv(
    cwd: Directory.systemTemp.createTempSync('fah_base_').path,
  );
  addTearDown(() => Directory(baseEnv.cwd).deleteSync(recursive: true));
  await ProjectMountStore.save(
    baseEnv,
    path: '/proj',
    bookmark: 'bm',
    scoped: true,
  );
  final stored = (await ProjectMountStore.load(baseEnv))!;
  return (ProjectMountEnv(baseEnv), stored);
}

final class _FakeFolderOps implements ProjectFolderOps {
  _FakeFolderOps(this.path);

  final String path;
  var startCount = 0;
  var stopCount = 0;

  @override
  Future<({String path, String bookmark})?> pickDirectory() async =>
      (path: path, bookmark: 'bookmark');

  @override
  Future<bool> startAccessing(String bookmark) async {
    startCount++;
    return true;
  }

  @override
  Future<void> stopAccessing(String bookmark) async {
    stopCount++;
  }
}

WasiSandboxShell _testWasiShell(
  ProjectMountEnv projectMount,
  String sandboxHostPath,
) => WasiSandboxShell(
  coreutils: _UnusedWasmModule(),
  rg: _UnusedWasmModule(),
  find: _UnusedWasmModule(),
  sed: _UnusedWasmModule(),
  awk: _UnusedWasmModule(),
  tar: _UnusedWasmModule(),
  gzip: _UnusedWasmModule(),
  zip: _UnusedWasmModule(),
  workingDirectory: '/',
  sandboxHostPath: sandboxHostPath,
  projectMount: projectMount,
);

/// `pwd` and filesystem operations are Dart/host backed; no WASM instance is
/// started by this integration test.
final class _UnusedWasmModule extends Fake implements WasmModule {}

/// Platform-interface fake: the path_provider method channel is gated by
/// the host platform, the interface is not.
final class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this._appSupport, [this._documents]);

  final Directory _appSupport;
  final Directory? _documents;

  @override
  Future<String?> getApplicationSupportPath() async => _appSupport.path;

  @override
  Future<String?> getApplicationDocumentsPath() async =>
      _documents?.path ?? _appSupport.path;
}
