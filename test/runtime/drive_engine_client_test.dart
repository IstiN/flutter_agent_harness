import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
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

  Future<
    ({
      DriveEngineClient client,
      InlineTransport transport,
      DriveSyncEngine engine,
    })
  >
  boot({
    required LazyFakeProvider provider,
    required DriveSyncStore store,
    required ExecutionEnv env,
    bool rpcProvider = false,
    bool rpcFiles = false,
    DriveSyncMode mode = DriveSyncMode.eager,
  }) async {
    final transport = InlineTransport(
      onRequest: (request) => runtime.handle(request),
    );
    transport.hostHandler = DriveRuntimeHostRouter(
      provider: DriveProviderHostHandler(provider),
      files: FileEnvHostHandler(env),
    ).handle;
    final DriveSyncProvider runtimeProvider = rpcProvider
        ? await RpcDriveSyncProvider.connect(transport.hostCallSender)
        : provider;
    final ExecutionEnv runtimeEnv = rpcFiles
        ? RpcExecutionEnv(transport.hostCallSender)
        : env;
    final engine = DriveSyncEngine(
      provider: runtimeProvider,
      store: store,
      env: runtimeEnv,
      mode: mode,
    );
    runtime = DriveWorkerRuntime(engine: engine, emit: transport.eventEmitter);
    final client = DriveEngineClient(transport: transport, provider: provider);
    return (client: client, transport: transport, engine: engine);
  }

  test(
    'enqueue, flush and pull round-trip through the inline client',
    () async {
      final provider = LazyFakeProvider();
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final booted = await boot(provider: provider, store: store, env: env);
      final path = DrivePath.parse('/drive/note.md');

      final queued = await booted.client.enqueueUpload(
        scope,
        identity,
        path,
        bytesOf('hello'),
      );
      expect(queued.pending, isNotEmpty);

      final flushed = await booted.client.flush(scope, identity);
      expect(flushed.pending, isEmpty);
      expect(provider.records[path.absolute], isNotNull);

      final pulled = await booted.client.pull(scope, identity);
      expect(pulled.files[path.absolute], isNotNull);
      final loaded = await booted.client.store.load(scope.mountKey);
      expect(loaded.files[path.absolute]!.remoteRevision, isNotNull);
      await booted.client.close();
    },
  );

  test('provider and sandbox files can be reached by host RPC', () async {
    final remote = DrivePath.parse('/drive/cloud.md');
    final provider = LazyFakeProvider()..seed(remote, bytesOf('cloud'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final booted = await boot(
      provider: provider,
      store: store,
      env: env,
      rpcProvider: true,
      rpcFiles: true,
      mode: DriveSyncMode.lazy,
    );

    await booted.client.pull(scope, identity);
    final hydrated = await booted.client.hydrate(scope, identity, remote);
    expect(hydrated.files[remote.absolute]!.contentLocal, isTrue);
    final local = await env.readBinaryFile(remote.absolute);
    expect(utf8.decode(local.valueOrNull!), 'cloud');

    final uploaded = DrivePath.parse('/drive/local.md');
    await booted.client.enqueueUpload(
      scope,
      identity,
      uploaded,
      bytesOf('local'),
    );
    await booted.client.flush(scope, identity);
    expect(provider.records[uploaded.absolute], isNotNull);
    await booted.client.close();
  });

  test('snapshot listeners receive runtime snapshot events', () async {
    final provider = LazyFakeProvider();
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final booted = await boot(provider: provider, store: store, env: env);
    final seen = <String>[];
    booted.client.addSnapshotListener(seen.add);
    await booted.client.enqueueUpload(
      scope,
      identity,
      DrivePath.parse('/drive/a.md'),
      bytesOf('a'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(seen, contains(scope.mountKey));
    booted.client.notifySnapshotChanged(scope.mountKey);
    expect(seen.where((key) => key == scope.mountKey).length, greaterThan(1));
    await booted.client.close();
  });

  test('runtime failures surface as the engine exception types', () async {
    final provider = LazyFakeProvider();
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final booted = await boot(provider: provider, store: store, env: env);
    final snapshot = await store.load(scope.mountKey);
    expect(
      () => booted.client.store.save(snapshot, expectedStorageRevision: 0),
      throwsUnsupportedError,
    );
    final response = await booted.transport.send(
      const RuntimeRequest(id: 99, method: 'drive.unknown'),
    );
    expect(response.isOk, isFalse);
    expect(response.error!.code, 'unsupported');
    await booted.client.close();
  });
  test('RpcExecutionEnv forwards listDir, appendFile, and exec via FileEnvHostHandler', () async {
    final hostEnv = MemoryExecutionEnv(cwd: '/');
    await hostEnv.writeFile('/dir/a.txt', 'hello');
    final handler = FileEnvHostHandler(hostEnv);
    final rpcEnv = RpcExecutionEnv((call) => handler.handle(call));

    expect((await rpcEnv.appendFile('/dir/a.txt', ' world')).isOk, isTrue);
    expect((await rpcEnv.readTextFile('/dir/a.txt')).valueOrNull, 'hello world');

    final listed = await rpcEnv.listDir('/dir');
    expect(listed.isOk, isTrue);
    expect(listed.valueOrNull!.map((e) => e.name), contains('a.txt'));

    final execRes = await rpcEnv.exec('echo hi');
    // MemoryExecutionEnv without a shell returns shellUnavailable through RPC.
    expect(execRes.isErr, isTrue);
  });
}

late DriveWorkerRuntime runtime;
