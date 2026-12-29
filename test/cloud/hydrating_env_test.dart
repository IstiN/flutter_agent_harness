import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'drive_sync_lazy_test.dart';

/// gh-2618 T3/T4 — the HydratingEnv ExecutionEnv decorator: placeholders
/// answer metadata calls with cloud size/mtime/mime and zero bytes (I2);
/// content calls hydrate first (I1: a failed hydration is a typed FileError,
/// never silent-empty); writes inside the mount scope are captured into the
/// drive queue (T4); oversize files stay local-only as `tooLargeForDrive`;
/// everything outside the mount (and the stock no-engine construction) is a
/// pure passthrough.
class TinyCapProvider extends LazyFakeProvider {
  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: true,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    move: false,
    trash: true,
    maxFileBytes: 8,
  );
}

/// Test double: an ExecutionEnv whose `remove` always fails — used to make
/// `DriveSyncEngine.enqueueDelete` throw mid-capture.
class _FailingRemoveEnv extends ForwardingFs {
  _FailingRemoveEnv(super.delegate);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) async =>
      Err(FileError(FileErrorCode.unknown, 'remove failed (test)', path: path));
}

class _FailingHydrationWriteEnv extends ForwardingFs {
  _FailingHydrationWriteEnv(super.delegate);

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) async => Err(
    FileError(
      FileErrorCode.permissionDenied,
      'inner hydration write denied',
      path: path,
    ),
  );
}

/// Holds provider uploads until [release] so a flush keeps the engine queue.
class _GatedUploadProvider extends LazyFakeProvider {
  final gate = Completer<void>();
  final started = Completer<void>();

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    if (!started.isCompleted) started.complete();
    await gate.future;
    return super.upload(r);
  }
}

void main() {
  const identity = CloudIdentity(
    tenantId: 'tenant-a',
    subject: 'subject-a',
    deviceId: 'device-a',
    authGeneration: 1,
  );
  final scope = DriveMountScope.forIdentity(
    providerId: 'fake-drive',
    connectionId: 'connection-a',
    identity: identity,
  );

  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

  Future<(DriveSyncEngine, MemoryDriveSyncStore, MemoryExecutionEnv)> wired({
    DriveSyncProvider? provider,
  }) async {
    final fake = provider ?? LazyFakeProvider();
    final store = MemoryDriveSyncStore();
    final inner = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: fake,
      store: store,
      env: inner,
      mode: DriveSyncMode.lazy,
      operationId: () => 'op-env-0001-${store.hashCode}',
    );
    return (engine, store, inner);
  }

  HydratingEnv envFor(
    ExecutionEnv inner,
    DriveSyncEngine engine, {
    String sandboxRoot = '/sessions',
  }) => HydratingEnv(
    inner: inner,
    engine: engine,
    scope: scope,
    identity: identity,
    sandboxRoot: sandboxRoot,
  );

  /// Whole-sandbox mount (`sandboxRoot: '/'`) — the owner's scope decision:
  /// `sessions/` + `apps/` + `memory/` + uploads all map into `/drive`.
  HydratingEnv wholeSandboxEnvFor(ExecutionEnv inner, DriveSyncEngine engine) =>
      HydratingEnv(
        inner: inner,
        engine: engine,
        scope: scope,
        identity: identity,
        sandboxRoot: '/',
      );

  test(
    'whole-sandbox mount: a memory/ write is captured (gh-2618 owner scope)',
    () async {
      final (engine, store, inner) = await wired();
      final env = wholeSandboxEnvFor(inner, engine);

      await env.writeFile('/memory/notes.md', 'remember this');
      final snapshot = await store.load(scope.mountKey);
      expect(snapshot.pending, hasLength(1));
      expect(snapshot.pending.first.delete, isFalse);
      expect(snapshot.pending.first.path.absolute, '/drive/memory/notes.md');
      expect(utf8.decode(snapshot.pending.first.bytes), 'remember this');
      await engine.flush(scope, identity);
      final flushed = await store.load(scope.mountKey);
      expect(flushed.pending, isEmpty);
    },
  );

  test('whole-sandbox mount: //sessions inbox write is captured', () async {
    final (engine, store, inner) = await wired();
    final env = wholeSandboxEnvFor(inner, engine);

    await env.writeFile(
      '//sessions/--work--/messages/owner_main/inbox/m.json',
      '{"text":"from second device"}',
    );
    await Future<void>.delayed(
      HydratingEnv.kDeferredCaptureDebounce + const Duration(milliseconds: 200),
    );

    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(1));
    expect(
      snapshot.pending.first.path.absolute,
      '/drive/sessions/--work--/messages/owner_main/inbox/m.json',
    );
  });

  test('whole-sandbox mount: a memory/ placeholder hydrates on read', () async {
    final provider = LazyFakeProvider()
      ..seed(DrivePath.parse('/drive/memory/long-term.md'), bytesOf('fact'));
    final (engine, store, inner) = await wired(provider: provider);
    final env = wholeSandboxEnvFor(inner, engine);
    await engine.pull(scope, identity);
    expect(provider.downloadCalls, 0, reason: 'pull records placeholders only');

    final content = await env.readTextFile('/memory/long-term.md');
    expect(content.getOrThrow(), 'fact');
    expect(provider.downloadCalls, 1, reason: 'the read hydrated once');
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.files['/drive/memory/long-term.md']!.contentLocal, isTrue);
  });

  test('whole-sandbox mount: cloud-only uploads appear in the root', () async {
    final provider = LazyFakeProvider()
      ..seedDir(DrivePath.parse('/drive/uploads'))
      ..seed(DrivePath.parse('/drive/uploads/picture.png'), bytesOf('image'));
    final (engine, store, inner) = await wired(provider: provider);
    final env = wholeSandboxEnvFor(inner, engine);
    await engine.pull(scope, identity);

    final root = await env.listDir('/');
    final names = root.getOrThrow().map((info) => info.name).toSet();
    expect(names, contains('uploads'));
    final uploads = root.getOrThrow().firstWhere(
      (info) => info.name == 'uploads',
    );
    expect(uploads.kind, FileKind.directory);

    // FileBrowser enters the row with a cwd-relative path, not '/uploads'.
    final children = await env.listDir('uploads');
    expect(
      children.getOrThrow().map((info) => info.name),
      contains('picture.png'),
    );
    final picture = await env.fileInfo('uploads/picture.png');
    expect(picture.getOrThrow().kind, FileKind.file);
  });

  test('whole-sandbox mount: an apps/ write is captured too', () async {
    final (engine, store, inner) = await wired();
    final env = wholeSandboxEnvFor(inner, engine);

    await env.writeFile('/apps/board/state.json', '{}');
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending.map((op) => op.path.absolute), [
      '/drive/apps/board/state.json',
    ]);
  });

  // gh-2631 R5.3: a remote DIRECTORY placeholder lists as a folder in the
  // whole-sandbox namespace and a write under it is captured normally.
  test('whole-sandbox mount: a remote directory lists as a directory and '
      'writes under it are captured', () async {
    final provider = LazyFakeProvider()
      ..seedDir(DrivePath.parse('/drive/memory/projects'))
      ..seed(
        DrivePath.parse('/drive/memory/projects/todo.md'),
        bytesOf('buy milk'),
      );
    final (engine, store, inner) = await wired(provider: provider);
    final env = wholeSandboxEnvFor(inner, engine);
    await engine.pull(scope, identity);

    final root = await env.listDir('/memory');
    final names = root.getOrThrow().map((info) => info.name).toSet();
    expect(names, contains('projects'));
    final dir = root.getOrThrow().firstWhere((info) => info.name == 'projects');
    expect(dir.kind, FileKind.directory);

    // The file placeholder hydrates on read (the folder itself never does).
    final content = await env.readTextFile('/memory/projects/todo.md');
    expect(content.getOrThrow(), 'buy milk');

    // A write under the remote directory is captured like any other.
    await env.writeFile('/memory/projects/ideas.md', 'more');
    final snapshot = await store.load(scope.mountKey);
    expect(
      snapshot.pending.last.path.absolute,
      '/drive/memory/projects/ideas.md',
    );
  });

  test(
    'metadata of a placeholder lists with cloud size/mtime, zero downloads',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/report.md'), bytesOf('# report'));
      final (engine, store, inner) = await wired(provider: provider);
      await engine.pull(scope, identity);
      final env = envFor(inner, engine);

      final listing = (await env.listDir('/sessions')).getOrThrow();
      expect(listing.map((e) => e.name), contains('report.md'));
      final info = listing.firstWhere((e) => e.name == 'report.md');
      expect(info.kind, FileKind.file);
      expect(info.size, bytesOf('# report').length);
      expect(info.mtimeMs, DateTime.utc(2026, 1, 1).millisecondsSinceEpoch);

      final stat = (await env.fileInfo('/sessions/report.md')).getOrThrow();
      expect(stat.size, bytesOf('# report').length);
      expect(
        (await env.exists('/sessions/report.md')).getOrThrow(),
        isTrue,
        reason: 'a placeholder exists as a cloud-only file',
      );
      expect(provider.downloadCalls, 0, reason: 'metadata never hydrates');
    },
  );

  test('a cloud-only directory tree lists its intermediate directory (fresh '
      'device sees /sessions/<dir> instead of «No such directory»)', () async {
    final provider = LazyFakeProvider()
      ..seed(
        DrivePath.parse('/drive/sessions/----/a.jsonl'),
        bytesOf('{"type":"message"}'),
      );
    final (engine, _, inner) = await wired(provider: provider);
    await engine.pull(scope, identity);
    final env = envFor(inner, engine, sandboxRoot: '/');

    final listing = (await env.listDir('/sessions')).getOrThrow();
    expect(listing.map((e) => e.name), contains('----'));
    final dir = listing.firstWhere((e) => e.name == '----');
    expect(dir.kind, FileKind.directory);
    expect(dir.path, '/sessions/----');

    // The session repo may probe with a trailing slash.
    final nestedSlash = (await env.listDir('/sessions/----/')).getOrThrow();
    expect(nestedSlash.map((e) => e.name), contains('a.jsonl'));

    final nested = (await env.listDir('/sessions/----')).getOrThrow();
    expect(nested.map((e) => e.name), contains('a.jsonl'));
    // The production shape: the file WAS downloaded, its parent directory
    // has no inner counterpart (the web env stores the bytes, the platform
    // keeps directories implicit) — the listing must still answer, never
    // «No such directory».
    await inner.remove('/drive/sessions/----', recursive: true);
    final afterInnerDirLoss = (await env.listDir(
      '/sessions/----/',
    )).getOrThrow();
    expect(afterInnerDirLoss.map((e) => e.name), contains('a.jsonl'));

    // A hydrated file must not vanish from the listing (contentLocal rows
    // are skipped as «inner env lists them» — that assumption is what
    // breaks when the directory itself is cloud-only).
    (await env.readTextFile('/sessions/----/a.jsonl')).getOrThrow();
    final afterHydrate = (await env.listDir('/sessions/----/')).getOrThrow();
    expect(afterHydrate.map((e) => e.name), contains('a.jsonl'));
    expect(provider.downloadCalls, 1);

    // Existing-device cache loss: the snapshot still says contentLocal,
    // but the inner FILE is gone. The cloud row must become a placeholder,
    // not disappear from the session listing until site data is cleared.
    await inner.remove('/drive/sessions/----/a.jsonl');
    final afterCacheLoss = (await env.listDir('/sessions/----/')).getOrThrow();
    expect(afterCacheLoss.map((e) => e.name), contains('a.jsonl'));
    (await env.readTextFile('/sessions/----/a.jsonl')).getOrThrow();
    expect(provider.downloadCalls, 2, reason: 'the visible row re-hydrates');
  });

  test(
    'readTextFile of a placeholder hydrates exactly once, then hits local',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/report.md'), bytesOf('# report'));
      final (engine, store, inner) = await wired(provider: provider);
      await engine.pull(scope, identity);
      final env = envFor(inner, engine);

      final content = (await env.readTextFile(
        '/sessions/report.md',
      )).getOrThrow();
      expect(content, '# report');
      expect(provider.downloadCalls, 1);
      expect(
        (await store.load(
          scope.mountKey,
        )).files['/drive/report.md']!.contentLocal,
        isTrue,
      );

      final again = (await env.readTextFile(
        '/sessions/report.md',
      )).getOrThrow();
      expect(again, '# report');
      expect(
        provider.downloadCalls,
        1,
        reason: 'second read hits the local copy',
      );
    },
  );

  test('a placeholder whose bytes already exist locally reads local — '
      'no hydrate behind the drive queue', () async {
    final provider = LazyFakeProvider()
      ..seed(DrivePath.parse('/drive/report.md'), bytesOf('remote'));
    final (engine, store, inner) = await wired(provider: provider);
    await engine.pull(scope, identity);
    final env = envFor(inner, engine);
    // The snapshot row is still a placeholder (a local capture/pull race),
    // but this device holds the bytes at the mapped inner path.
    (await inner.writeFile('/drive/report.md', 'local-bytes')).getOrThrow();
    expect(
      (await store.load(
        scope.mountKey,
      )).files['/drive/report.md']!.contentLocal,
      isFalse,
    );

    final content = (await env.readTextFile(
      '/sessions/report.md',
    )).getOrThrow();
    expect(content, 'local-bytes');
    expect(
      provider.downloadCalls,
      0,
      reason: 'local bytes are what the read returns — never wait on hydrate',
    );
    expect(
      env.debugSnapshotLoads,
      0,
      reason: 'a local session/file read must not RPC the drive snapshot',
    );
  });

  test('readBinaryFile and readRange of a placeholder hydrate first', () async {
    final provider = LazyFakeProvider()
      ..seed(DrivePath.parse('/drive/blob.bin'), bytesOf('0123456789'));
    final (engine, store, inner) = await wired(provider: provider);
    await engine.pull(scope, identity);
    final env = envFor(inner, engine);

    final bytes = (await env.readBinaryFile('/sessions/blob.bin')).getOrThrow();
    expect(utf8.decode(bytes), '0123456789');
    final range = (await env.readRange(
      '/sessions/blob.bin',
      2,
      5,
    )).getOrThrow();
    expect(utf8.decode(range), '234');
    expect(provider.downloadCalls, 1);
  });

  test(
    'I1: failed hydration is a typed FileError carrying the DriveProviderException',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/a.txt'), bytesOf('a'))
        ..downloadError = const DriveProviderException(
          DriveErrorKind.providerReauthRequired,
          'session expired',
        );
      final (engine, store, inner) = await wired(provider: provider);
      await engine.pull(scope, identity);
      final env = envFor(inner, engine);

      final result = await env.readTextFile('/sessions/a.txt');
      expect(result.isErr, isTrue);
      final error = result.errorOrNull!;
      expect(error.cause, isA<DriveProviderException>());
      expect(
        (error.cause! as DriveProviderException).kind,
        DriveErrorKind.providerReauthRequired,
      );
      expect(error.path, '/sessions/a.txt');
      // The env still shows the placeholder; no bytes ever materialized
      // (the inner env holds the drive namespace — nothing was written).
      expect((await inner.exists('/drive/a.txt')).getOrThrow(), isFalse);
      // ...and the store records the typed failure state (AC3).
      expect(
        (await store.load(scope.mountKey)).files['/drive/a.txt']!.status,
        DriveSyncStatus.providerReauthRequired,
      );
    },
  );

  test(
    'I1: an inner hydration write FileError stays typed and leaves no empty file',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/a.txt'), bytesOf('remote'));
      final store = MemoryDriveSyncStore();
      final inner = _FailingHydrationWriteEnv(MemoryExecutionEnv());
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: inner,
        mode: DriveSyncMode.lazy,
      );
      await engine.pull(scope, identity);
      final env = envFor(inner, engine);

      final result = await env.readTextFile('/sessions/a.txt');
      expect(result.isErr, isTrue);
      final error = result.errorOrNull!;
      expect(error.code, FileErrorCode.permissionDenied);
      expect(error.cause, isA<FileError>());
      expect((error.cause! as FileError).code, FileErrorCode.permissionDenied);
      expect(error.path, '/sessions/a.txt');
      expect(provider.downloadCalls, 1);
      expect((await inner.exists('/drive/a.txt')).getOrThrow(), isFalse);
      expect(
        (await store.load(scope.mountKey)).files['/drive/a.txt']!.contentLocal,
        isFalse,
        reason: 'a failed local write never marks the placeholder hydrated',
      );
    },
  );

  test('writeFile does not wait for a busy drive queue to capture', () async {
    final provider = _GatedUploadProvider();
    final (engine, store, inner) = await wired(provider: provider);
    final env = envFor(inner, engine);

    await env.writeFile('/sessions/first.md', 'one');
    final flush = engine.flush(scope, identity);
    await provider.started.future;
    expect(engine.hasSerializedBacklog, isTrue);

    final sw = Stopwatch()..start();
    final written = await env
        .writeFile('/sessions/messages/voice/inbox/note.json', '{"text":"hi"}')
        .timeout(const Duration(seconds: 2));
    sw.stop();
    expect(written.isOk, isTrue);
    expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
    expect(
      (await env.readTextFile(
        '/sessions/messages/voice/inbox/note.json',
      )).getOrThrow(),
      '{"text":"hi"}',
    );

    provider.gate.complete();
    await flush;
    // The background capture lands once the flush releases the queue.
    for (var i = 0; i < 250; i++) {
      final pending = (await store.load(scope.mountKey)).pending;
      if (pending.any((op) => op.path.absolute.contains('note.json'))) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final snapshot = await store.load(scope.mountKey);
    expect(
      snapshot.pending.any((op) => op.path.absolute.contains('note.json')) ||
          snapshot.files.keys.any((k) => k.contains('note.json')),
      isTrue,
    );
  });

  test('writeFile inside the mount captures a pending upload (T4)', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);

    await env.writeFile('/sessions/note.md', 'hello');
    expect((await env.readTextFile('/sessions/note.md')).getOrThrow(), 'hello');
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(1));
    expect(utf8.decode(snapshot.pending.first.bytes), 'hello');
    expect(snapshot.files['/drive/note.md']!.dirty, isTrue);
  });

  test('appendFile captures the merged content, not just the delta', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);
    await env.writeFile('/sessions/note.md', 'one');
    await env.appendFile('/sessions/note.md', '-two');

    final snapshot = await store.load(scope.mountKey);
    final merged = snapshot.pending.last;
    expect(utf8.decode(merged.bytes), 'one-two');
  });

  test(
    'remove inside the mount captures a delete (E8: placeholders too)',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/gone.md'), bytesOf('x'));
      final (engine, store, inner) = await wired(provider: provider);
      await engine.pull(scope, identity);
      final env = envFor(inner, engine);

      // No force at the caller boundary: enqueueDelete owns the cleanup for
      // a cloud-only placeholder whose local bytes do not exist.
      final removed = await env.remove('/sessions/gone.md');
      expect(removed.isOk, isTrue);
      final snapshot = await store.load(scope.mountKey);
      expect(snapshot.pending.map((op) => op.delete), [true]);
      expect(snapshot.files['/drive/gone.md']!.dirty, isTrue);

      // And flushing it does not explode on the missing local bytes.
      final flushed = await engine.flush(scope, identity);
      expect(flushed.pending, isEmpty);
    },
  );

  // Removing a widget-app (apps/<id>/* + the now-empty dir) left a
  // ZOMBIE snapshot row per deleted file (`contentLocal: true` with
  // `remoteSha256` cleared by the tombstone). The cloud-children synthesis in
  // [HydratingEnv.listDir] rebuilt the app directory from those rows, so the
  // auto-update healer saw an «empty catalog-named dir» (= failed install)
  // and re-downloaded the very widget the user had just removed.
  test(
    'a deleted app dir is not resurrected as a cloud-only directory',
    () async {
      final provider = LazyFakeProvider();
      final (engine, store, inner) = await wired(provider: provider);
      final env = wholeSandboxEnvFor(inner, engine);

      const appDir = '/apps/shopping-list';
      for (final name in ['manifest.json', 'widget.js', 'style.css']) {
        await env.writeFile('$appDir/$name', name);
      }
      await engine.flush(scope, identity);
      // Settle the mount once so the change cursor is past the install rows.
      await engine.pull(scope, identity);

      // The user's Remove: code files first, then the emptied directory.
      for (final name in ['manifest.json', 'widget.js', 'style.css']) {
        await env.remove('$appDir/$name', force: true);
      }
      await env.remove(appDir, recursive: true);
      await engine.flush(scope, identity);
      // The authoritative tombstones arrive on the next pull.
      await engine.pull(scope, identity);

      final snapshot = await store.load(scope.mountKey);
      expect(
        snapshot.pending,
        isEmpty,
        reason: 'the delete reached the provider',
      );
      expect(
        snapshot.files['/drive$appDir/manifest.json'],
        isNotNull,
        reason: 'precondition: the deleted row stays in the snapshot',
      );

      final apps = (await env.listDir('/apps')).valueOrNull ?? const [];
      expect(
        apps.where((info) => info.name == 'shopping-list'),
        isEmpty,
        reason: 'a deleted app dir must not be synthesized back',
      );
      expect(
        (await env.exists(appDir)).valueOrNull,
        isFalse,
        reason: 'the deleted directory is gone from every metadata call',
      );
    },
  );

  test(
    'IT-CAP-1: oversize files stay local-only as tooLargeForDrive, nothing uploaded',
    () async {
      final provider = TinyCapProvider();
      final (engine, store, inner) = await wired(provider: provider);
      final env = envFor(inner, engine);

      await env.writeFile('/sessions/big.txt', '123456789ABC');
      final file = (await store.load(scope.mountKey)).files['/drive/big.txt']!;
      expect(file.status, DriveSyncStatus.tooLargeForDrive);
      expect(file.contentLocal, isTrue, reason: 'never dropped');
      expect(file.dirty, isFalse);
      expect(
        (await env.readTextFile('/sessions/big.txt')).getOrThrow(),
        '123456789ABC',
        reason: 'the local file is intact',
      );
      // No upload ever leaves the device for the oversize file.
      final flushed = await engine.flush(scope, identity);
      expect(flushed.pending, isEmpty);
      expect(provider.records.containsKey('/drive/big.txt'), isFalse);
    },
  );

  test('sensitive paths stay local-only without drive state', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);

    await env.writeFile('/sessions/saved_keys.pem', 'PRIVATE');
    expect((await env.exists('/sessions/saved_keys.pem')).getOrThrow(), isTrue);
    expect((await store.load(scope.mountKey)).files, isEmpty);
  });

  test(
    'paths outside the mount are a pure passthrough (stock behaviour)',
    () async {
      final (engine, store, inner) = await wired();
      final env = envFor(inner, engine);

      await env.writeFile('/tmp/outside.txt', 'local');
      expect(
        (await env.readTextFile('/tmp/outside.txt')).getOrThrow(),
        'local',
      );
      expect((await store.load(scope.mountKey)).files, isEmpty);
      expect((await store.load(scope.mountKey)).pending, isEmpty);
    },
  );

  test(
    'stock construction (no engine) is a passthrough for everything',
    () async {
      final inner = MemoryExecutionEnv();
      final env = HydratingEnv(inner: inner);

      await env.writeFile('/sessions/plain.md', 'stock');
      expect(
        (await env.readTextFile('/sessions/plain.md')).getOrThrow(),
        'stock',
      );
      expect((await inner.exists('/sessions/plain.md')).getOrThrow(), isTrue);
    },
  );

  test(
    'renamePath inside the mount captures upload+delete (move:false provider)',
    () async {
      final (engine, store, inner) = await wired();
      final env = envFor(inner, engine);
      await env.writeFile('/sessions/old-name.md', 'content');
      await engine.flush(scope, identity);

      await env.renamePath('/sessions/old-name.md', '/sessions/new-name.md');
      expect(
        (await env.readTextFile('/sessions/new-name.md')).getOrThrow(),
        'content',
      );
      expect((await env.exists('/sessions/old-name.md')).getOrThrow(), isFalse);
      final snapshot = await store.load(scope.mountKey);
      final uploads = snapshot.pending.where((op) => !op.delete).toList();
      final deletes = snapshot.pending.where((op) => op.delete).toList();
      expect(uploads.map((op) => op.path.absolute), ['/drive/new-name.md']);
      expect(utf8.decode(uploads.first.bytes), 'content');
      expect(deletes.map((op) => op.path.absolute), ['/drive/old-name.md']);
    },
  );

  test(
    'renamePath INTO the mount from outside captures only the upload',
    () async {
      // The CRAP-gate decomposition arm: source outside /drive → no delete,
      // destination inside → the moved bytes enqueue as an upload.
      final (engine, store, inner) = await wired();
      final env = envFor(inner, engine);
      await inner.writeFile('/tmp/plain.md', 'moved bytes');

      await env.renamePath('/tmp/plain.md', '/sessions/moved.md');
      final snapshot = await store.load(scope.mountKey);
      expect(snapshot.pending, hasLength(1));
      expect(snapshot.pending.first.delete, isFalse);
      expect(snapshot.pending.first.path.absolute, '/drive/moved.md');
      expect(utf8.decode(snapshot.pending.first.bytes), 'moved bytes');
    },
  );

  test('renamePath OUT of the mount captures only the delete', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);
    await env.writeFile('/sessions/gone.md', 'bye');
    await engine.flush(scope, identity);

    await env.renamePath('/sessions/gone.md', '/tmp/archived.md');
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(1));
    expect(snapshot.pending.first.delete, isTrue);
    expect(snapshot.pending.first.path.absolute, '/drive/gone.md');
    expect((await inner.readTextFile('/tmp/archived.md')).getOrThrow(), 'bye');
  });

  test('UT-CAP-RENAME-FLUSH-1: a rename skips duplicate delete IO and still '
      'flushes the already-queued upload (digest, rework round 2)', () async {
    // HydratingEnv already renamed the local file, so the capture engine
    // must not remove it a second time. This intentionally broken remove
    // would throw on that old duplicate path; the upload trigger must fire.
    final (engine, store, inner) = await wired();
    final brokenDeleteEngine = DriveSyncEngine(
      provider: LazyFakeProvider(),
      store: store,
      env: _FailingRemoveEnv(inner),
      mode: DriveSyncMode.lazy,
      operationId: () => 'op-env-0002-${store.hashCode}',
    );
    final env = envFor(inner, brokenDeleteEngine);
    var flushes = 0;
    env.onCaptured = () => flushes++;
    await env.writeFile('/sessions/gone.md', 'bye');
    await brokenDeleteEngine.flush(scope, identity);
    expect(flushes, 1); // the write capture fired once

    final renamed = await env.renamePath(
      '/sessions/gone.md',
      '/sessions/renamed.md',
    );
    expect(renamed.isOk, isTrue);
    expect(flushes, 2);
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending.map((op) => op.delete), [false, true]);
  });

  test(
    'createFileExclusive without inner support reports notSupported',
    () async {
      final (engine, store, inner) = await wired();
      final env = envFor(inner, engine);

      final result = await env.createFileExclusive('/sessions/lockfile');
      expect(result.isErr, isTrue);
      expect(result.errorOrNull!.code, FileErrorCode.notSupported);
    },
  );

  test(
    'createFileExclusive inside the mount captures the file (gh-2618 review)',
    () async {
      // The exclusive-create seam is a write like any other: the created
      // (empty) file must reach the queue, or it silently never syncs.
      final (engine, store, inner) = await wired();
      final env = envFor(_ExclusiveMemoryEnv(inner), engine);

      final result = await env.createFileExclusive('/sessions/lockfile');
      expect(result.isOk, isTrue);
      final snapshot = await store.load(scope.mountKey);
      final uploads = snapshot.pending.where((op) => !op.delete).toList();
      expect(uploads, hasLength(1));
      expect(uploads.first.path.absolute, '/drive/lockfile');
      expect(utf8.decode(uploads.first.bytes), isEmpty);
      expect(snapshot.files['/drive/lockfile'], isNotNull);
    },
  );

  test(
    'createDir is implicit — no drive call, no drive state (documented)',
    () async {
      final (engine, store, inner) = await wired();
      final env = envFor(inner, engine);

      final result = await env.createDir('/sessions/folder');
      expect(result.isOk, isTrue);
      final snapshot = await store.load(scope.mountKey);
      expect(snapshot.pending, isEmpty, reason: 'dirs are implicit in drive');
      expect(snapshot.files, isEmpty);
      expect((await env.exists('/sessions/folder')).getOrThrow(), isTrue);
    },
  );
  test('large-file captures are deferred and coalesced per path', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);
    var captures = 0;
    env.onCaptured = () => captures++;
    final big = 'x' * (HydratingEnv.kDeferredCaptureThresholdBytes + 128);
    await env.writeFile('/sessions/big.jsonl', big);
    expect((await store.load(scope.mountKey)).pending, isEmpty);
    await env.appendFile('/sessions/big.jsonl', 'a');
    await env.appendFile('/sessions/big.jsonl', 'b');
    await Future<void>.delayed(
      HydratingEnv.kDeferredCaptureDebounce + const Duration(milliseconds: 200),
    );
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending.length, 1);
    expect(snapshot.pending.single.delete, isFalse);
    expect(captures, 1);
  });

  test('inter-agent mailbox writes do not await Drive capture', () async {
    final (engine, store, inner) = await wired();
    final env = envFor(inner, engine);
    await env.writeFile(
      '/sessions/messages/voice/inbox/reply.json',
      '{"text":"done"}',
    );
    expect(
      (await store.load(scope.mountKey)).pending,
      isEmpty,
      reason: 'agent_message must return before Drive capture',
    );
    await Future<void>.delayed(
      HydratingEnv.kDeferredCaptureDebounce + const Duration(milliseconds: 200),
    );
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, isNotEmpty);
    expect(
      snapshot.pending.single.path.absolute,
      contains('/messages/voice/inbox/reply.json'),
    );
  });

  test(
    'notFound hydrate is negative-cached so ghost inbox placeholders do not loop',
    () async {
      final provider = LazyFakeProvider()
        ..seed(
          DrivePath.parse('/drive/messages/voice/inbox/ghost.json'),
          bytesOf('{"text":"gone"}'),
        );
      final (engine, _, inner) = await wired(provider: provider);
      final env = envFor(inner, engine);
      await engine.pull(scope, identity);

      provider.downloadError = const DriveProviderException(
        DriveErrorKind.notFound,
        'no drive item for path',
      );

      final first = await env.readTextFile('/sessions/messages/voice/inbox/ghost.json');
      expect(first.isErr, isTrue);
      expect(provider.downloadCalls, 1);

      // Subsequent reads and listings must NOT hit the provider again.
      final second = await env.readTextFile('/sessions/messages/voice/inbox/ghost.json');
      expect(second.isErr, isTrue);
      expect(provider.downloadCalls, 1);

      final listed = await env.listDir('/sessions/messages/voice/inbox');
      final names = listed.isOk
          ? listed.valueOrNull!.map((e) => e.name).toList()
          : <String>[];
      expect(names, isNot(contains('ghost.json')));
      // Dead local placeholder was unlinked from inner delegate too.
      expect(
        (await inner.exists('/sessions/messages/voice/inbox/ghost.json'))
            .valueOrNull,
        isFalse,
      );
    },
  );

  test('forwards BackgroundShell capability and maps logPath through mapPath', () async {
    final (engine, _, inner) = await wired();
    final bgInner = _BackgroundCapableEnv(inner);
    final wrapped = wholeSandboxEnvFor(bgInner, engine);
    expect(wrapped, isA<BackgroundShell>());
    expect(wrapped.backgroundJobsSupported, isTrue);

    await wrapped.startShellJob(
      'echo ok',
      id: 'sh-1-test',
      logPath: '/.fah/bash_jobs/sh-1-test.log',
    );
    expect(bgInner.lastLogPath, '/drive/.fah/bash_jobs/sh-1-test.log');

    expect(HydratingEnv.isServicePath('tmp/probe_voice.txt'), isTrue);
    expect(HydratingEnv.isServicePath('approval_mode.json'), isTrue);

    final plainWrapped = HydratingEnv(inner: MemoryExecutionEnv(cwd: '/'));
    expect(plainWrapped.backgroundJobsSupported, isFalse);
  });

  test(
    'relative generated/voice/<sid>/events.jsonl hits deferred capture, not sync upload',
    () async {
      final (engine, store, inner) = await wired();
      final wrapped = wholeSandboxEnvFor(inner, engine);

      // Write with a relative path (no leading `/`), matching the historical
      // VoiceLiveService archive path when cwd was `/`.
      final res = await wrapped.appendFile(
        'generated/voice/sess-1/events.jsonl',
        '{"event":"state"}\n',
      );
      expect(res.isOk, isTrue);

      // Deferred capture must NOT enqueue synchronously on appendFile.
      final immediate = await store.load(scope.mountKey);
      expect(immediate.pending, isEmpty);
    },
  );
}

class _BackgroundCapableEnv extends ForwardingFs implements BackgroundShell {
  _BackgroundCapableEnv(super.inner);

  String? lastLogPath;

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    lastLogPath = logPath;
    return const Err(
      ExecutionError(ExecutionErrorCode.shellUnavailable, 'stub'),
    );
  }
}

/// Memory inner + the exclusive-create capability the real sandbox envs
/// (IoExecutionEnv) carry — enough to exercise the capture seam.
class _ExclusiveMemoryEnv extends ForwardingFs
    with
        ForwardingRangedReadFs,
        ForwardingRenamableFs,
        ForwardingExclusiveCreateFs {
  _ExclusiveMemoryEnv(super.inner);

  @override
  Future<Result<void, FileError>> createFileExclusive(String path) async {
    final exists = await delegate.exists(path);
    if (exists.getOrThrow()) {
      return Err(FileError(FileErrorCode.exists, 'path exists', path: path));
    }
    return delegate.writeBinaryFile(path, Uint8List(0));
  }
}
