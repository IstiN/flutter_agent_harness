import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

import '../cloud/drive_sync_lazy_test.dart';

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

  test('native isolate round-trips enqueue, flush and durable store', () async {
    final dir = await Directory.systemTemp.createTemp('fah-drive-worker-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final provider = LazyFakeProvider();
    final client = await startNativeDriveClient(
      config: NativeDriveWorkerConfig(
        containerRoot: dir.path,
        storeDirectory: '${dir.path}/.fah-drive',
      ),
      providerHost: DriveProviderHostHandler(provider),
      provider: provider,
    );
    expect(client, isNotNull);
    final path = DrivePath.parse('/drive/note.md');
    await client!.enqueueUpload(scope, identity, path, bytesOf('hello'));
    final flushed = await client.flush(scope, identity);
    expect(flushed.pending, isEmpty);
    expect(provider.records[path.absolute], isNotNull);
    final local = File('${dir.path}/note.md');
    expect(await local.exists(), isTrue);
    expect(await local.readAsString(), 'hello');

    final stored = await client.store.load(scope.mountKey);
    expect(stored.storageRevision, greaterThan(0));
    await client.close();

    final reopened = FileDriveSyncStore('${dir.path}/.fah-drive');
    final persisted = await reopened.load(scope.mountKey);
    expect(persisted.files[path.absolute], isNotNull);
  });

  test(
    'container mapping keeps /drive under the container and skips project',
    () async {
      final dir = await Directory.systemTemp.createTemp('fah-drive-map-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final env = DriveContainerEnv(
        LocalExecutionEnv(cwd: dir.path),
        containerRoot: dir.path,
      );
      final written = await env.writeFile('/drive/sessions/a.txt', 'mapped');
      expect(written.isOk, isTrue);
      expect(await File('${dir.path}/sessions/a.txt').readAsString(), 'mapped');
      expect(env.mapPath('/drive/project/x'), '/project/x');
    },
  );
}
