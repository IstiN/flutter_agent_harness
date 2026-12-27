import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fah-drive-store-');
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('file store persists snapshots across instances', () async {
    final store = FileDriveSyncStore(dir.path);
    final empty = await store.load('scope-a');
    expect(empty.storageRevision, 0);
    final saved = await store.save(empty, expectedStorageRevision: 0);
    expect(saved.storageRevision, 1);

    final reopened = FileDriveSyncStore(dir.path);
    final loaded = await reopened.load('scope-a');
    expect(loaded.storageRevision, 1);
    expect(loaded.scopeKey, 'scope-a');
  });

  test('stale revision is rejected by compare-and-swap', () async {
    final store = FileDriveSyncStore(dir.path);
    final empty = await store.load('scope-b');
    await store.save(empty, expectedStorageRevision: 0);
    await expectLater(
      store.save(empty, expectedStorageRevision: 0),
      throwsA(isA<DriveStoreConcurrencyException>()),
    );
    final loaded = await store.load('scope-b');
    expect(loaded.storageRevision, 1);
  });

  test('concurrent saves with the same revision: one wins', () async {
    final a = FileDriveSyncStore(dir.path);
    final b = FileDriveSyncStore(dir.path);
    final empty = await a.load('scope-c');
    final results = await Future.wait([
      a
          .save(empty, expectedStorageRevision: 0)
          .then<Object>((value) => value)
          .catchError((Object error) => error),
      b
          .save(empty, expectedStorageRevision: 0)
          .then<Object>((value) => value)
          .catchError((Object error) => error),
    ]);
    final wins = results.whereType<DriveWorkspaceSnapshot>().length;
    final conflicts = results
        .whereType<DriveStoreConcurrencyException>()
        .length;
    expect(wins, 1);
    expect(conflicts, 1);
    expect((await a.load('scope-c')).storageRevision, 1);
  });
}
