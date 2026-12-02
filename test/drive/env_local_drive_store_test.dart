import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// The [EnvLocalDriveStore] persistence contracts (gh-2573 review: the
/// app must NOT ship memory-only — every plane has to survive a restart,
/// which here means: a fresh store instance over the SAME [ExecutionEnv]
/// reads back what the previous instance wrote, because the store keeps
/// zero state of its own).
void main() {
  late MemoryExecutionEnv env;

  setUp(() {
    env = MemoryExecutionEnv();
  });

  /// Metadata plane: full-tree replace + entry patch + removal, then a
  /// fresh-store read (the restart proof).
  test('tree plane survives a restart over the same env', () async {
    final store = EnvLocalDriveStore(env: env);
    await store.replaceTree('prov', [
      DriveItemMeta(
        id: 'id-1',
        path: '/docs/report.txt',
        name: 'report.txt',
        isFolder: false,
        size: 42,
        revision: 'r1',
        sha256: 'abc',
        modifiedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      ),
      const DriveItemMeta(
        id: 'id-2',
        path: '/docs',
        name: 'docs',
        isFolder: true,
        size: 0,
        revision: 'r2',
      ),
    ]);
    await store.putTreeEntry(
      'prov',
      const DriveItemMeta(
        id: 'id-3',
        path: '/docs/new.md',
        name: 'new.md',
        isFolder: false,
        size: 7,
        revision: 'r3',
      ),
    );
    await store.removeTreeEntry('prov', '/docs/report.txt');

    // A restart is a NEW store instance over the SAME env — no in-memory
    // carry-over: everything must come back from the env's files.
    final revived = EnvLocalDriveStore(env: env);
    final tree = await revived.readTree('prov');
    expect(tree, hasLength(2));
    final paths = tree.map((m) => m.path).toSet();
    expect(paths, {'/docs', '/docs/new.md'});
    final folder = tree.firstWhere((m) => m.path == '/docs');
    expect(folder.isFolder, isTrue);
    expect(folder.revision, 'r2');
    final added = tree.firstWhere((m) => m.path == '/docs/new.md');
    expect(added.id, 'id-3');
    expect(added.size, 7);
  });

  /// Content plane: bytes round-trip per (provider, file, revision), and
  /// a different revision is a miss.
  test('content plane caches per revision and survives a restart', () async {
    final store = EnvLocalDriveStore(env: env);
    final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
    await store.putContent('prov', 'file-1', 'r1', bytes);
    expect(await store.readContent('prov', 'file-1', 'r1'), bytes);
    expect(await store.readContent('prov', 'file-1', 'r2'), isNull);
    expect(await store.readContent('other', 'file-1', 'r1'), isNull);

    await store.removeContent('prov', 'file-1', 'r1');
    expect(await store.readContent('prov', 'file-1', 'r1'), isNull);

    await store.putContent('prov', 'file-2', 'r1', bytes);
    final revived = EnvLocalDriveStore(env: env);
    expect(await revived.readContent('prov', 'file-2', 'r1'), bytes);
    await revived.clearContent('prov');
    expect(await revived.readContent('prov', 'file-2', 'r1'), isNull);
  });

  /// Writes plane: the FIFO outbox (queued upload BYTES included) is the
  /// data-loss finding's core — it must come back in order, bytes intact.
  test('outbox survives a restart in FIFO order with bytes', () async {
    final store = EnvLocalDriveStore(env: env);
    final bytes = Uint8List.fromList(utf8.encode('meeting notes'));
    await store.appendOutbox(
      DriveOutboxRecord(
        operationId: 'op-1',
        kind: DriveOutboxKind.upload,
        path: '/notes.md',
        bytes: bytes,
        baseRevision: 'r7',
      ),
    );
    await store.appendOutbox(
      const DriveOutboxRecord(
        operationId: 'op-2',
        kind: DriveOutboxKind.delete,
        path: '/gone.txt',
        fileId: 'id-9',
      ),
    );

    final revived = EnvLocalDriveStore(env: env);
    final outbox = await revived.readOutbox();
    expect(outbox, hasLength(2));
    expect(outbox[0].operationId, 'op-1');
    expect(outbox[0].kind, DriveOutboxKind.upload);
    expect(outbox[0].path, '/notes.md');
    expect(outbox[0].bytes, bytes);
    expect(outbox[0].baseRevision, 'r7');
    expect(outbox[1].operationId, 'op-2');
    expect(outbox[1].kind, DriveOutboxKind.delete);
    expect(outbox[1].fileId, 'id-9');
    expect(outbox[1].bytes, isNull);

    // A committed op pops: the record AND its staged bytes are gone for
    // the next restart too.
    await revived.removeOutboxRecord('op-1');
    final afterPop = await EnvLocalDriveStore(env: env).readOutbox();
    expect(afterPop.map((r) => r.operationId), ['op-2']);

    // Boot restore order: a whole-outbox replace (dedupe/reorder path).
    await revived.replaceOutbox([
      DriveOutboxRecord(
        operationId: 'op-3',
        kind: DriveOutboxKind.upload,
        path: '/a.bin',
        bytes: bytes,
      ),
    ]);
    final replaced = await EnvLocalDriveStore(env: env).readOutbox();
    expect(replaced.single.operationId, 'op-3');
  });

  /// Delta-sync cursor: written after every applied batch, read at boot,
  /// cleared on stale-cursor recovery.
  test('cursor survives a restart and clears cleanly', () async {
    final store = EnvLocalDriveStore(env: env);
    expect(await store.readCursor('prov'), isNull);
    await store.writeCursor('prov', 'cursor-42');
    await store.writeCursor('other', 'cursor-x');

    final revived = EnvLocalDriveStore(env: env);
    expect(await revived.readCursor('prov'), 'cursor-42');
    expect(await revived.readCursor('other'), 'cursor-x');

    await revived.clearCursor('prov');
    expect(await revived.readCursor('prov'), isNull);
    expect(await revived.readCursor('other'), 'cursor-x');
  });

  /// A torn/corrupt file (half-written store, browser eviction) must not
  /// crash the boot: the planes read back as empty.
  test('corrupt files read back as empty, never throw', () async {
    final store = EnvLocalDriveStore(env: env);
    await store.replaceTree('prov', [
      const DriveItemMeta(
        id: 'id-1',
        path: '/a.txt',
        name: 'a.txt',
        isFolder: false,
        size: 1,
        revision: 'r1',
      ),
    ]);
    await store.writeCursor('prov', 'c1');
    // Corrupt the planes by hand (keys are base64url of the provider id).
    String key(String raw) =>
        base64Url.encode(utf8.encode(raw)).replaceAll('=', '');
    for (final path in [
      'drive/tree/${key('prov')}.json',
      'drive/cursor/${key('prov')}.txt',
    ]) {
      await env.writeFile(path, '{not json at all');
    }
    final revived = EnvLocalDriveStore(env: env);
    expect(await revived.readTree('prov'), isEmpty);
  });

  /// Valid JSON with the WRONG shape (gh-2573 review, thread 2): an
  /// object instead of a list, entries that are not drive records,
  /// records with missing/mis-typed fields — all throw TypeError, not
  /// FormatException. The doc promise is "the panel must boot", so these
  /// read back as empty too (malformed entries dropped), never throw.
  test('wrong-shape tree files read back as empty, never throw', () async {
    final store = EnvLocalDriveStore(env: env);
    String key(String raw) =>
        base64Url.encode(utf8.encode(raw)).replaceAll('=', '');
    final treePath = 'drive/tree/${key('prov')}.json';
    const shapes = <String>[
      '{}', // an object, not a list
      '[1, 2, 3]', // a list of non-maps
      '[{"nope": true}]', // a record without any known field
      '[{"id": null, "path": 4}]', // mis-typed record fields
      '["a", {}, null]', // mixed junk
    ];
    for (final shape in shapes) {
      await env.writeFile(treePath, shape);
      final revived = EnvLocalDriveStore(env: env);
      expect(
        await revived.readTree('prov'),
        isEmpty,
        reason: 'tree shape "$shape" must not crash the boot',
      );
    }
  });

  /// A mis-typed OPTIONAL field in the outbox index skips the line (the
  /// same shape-tolerance contract, writes plane).
  test('wrong-shape outbox index lines are skipped, never throw', () async {
    final store = EnvLocalDriveStore(env: env);
    await store.appendOutbox(
      const DriveOutboxRecord(
        operationId: 'op-ok',
        kind: DriveOutboxKind.delete,
        path: '/gone.txt',
        fileId: 'id-9',
      ),
    );
    final indexPath = 'drive/outbox/records.jsonl';
    final good = await env.readTextFile(indexPath);
    await env.writeFile(
      indexPath,
      '${good.getOrThrow()}\n{"operationId":"op-x","path":"/y","baseRevision":42}',
    );
    final revived = EnvLocalDriveStore(env: env);
    final ops = await revived.readOutbox();
    expect(ops, hasLength(1));
    expect(ops.single.operationId, 'op-ok');
  });

  /// Tree/content/outbox keys are opaque server strings (ids, revisions,
  /// operation ids) — they must not collide through path encoding.
  test('opaque ids encode collision-free', () async {
    final store = EnvLocalDriveStore(env: env);
    final bytes = Uint8List.fromList([9]);
    await store.putContent('a/b', 'x@y', 'r@1', bytes);
    await store.putContent('a/b', 'x', 'y@r1', bytes);
    expect(await store.readContent('a/b', 'x@y', 'r@1'), bytes);
    expect(await store.readContent('a/b', 'x', 'y@r1'), bytes);
  });
}
