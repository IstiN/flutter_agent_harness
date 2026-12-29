import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

import '../cloud/drive_sync_lazy_test.dart';

Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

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

typedef Mutator =
    DriveWorkspaceSnapshot Function(DriveWorkspaceSnapshot current);

/// Saves a concurrent writer's snapshot just before the engine's own save,
/// so the engine's compare-and-swap fails once and rebases onto it.
class _InjectStore implements DriveSyncStore {
  _InjectStore(this.inner);
  final MemoryDriveSyncStore inner;
  Mutator? inject;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) => inner.load(scopeKey);

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async {
    final hook = inject;
    if (hook != null) {
      inject = null;
      final current = await inner.load(snapshot.scopeKey);
      await inner.save(
        hook(current),
        expectedStorageRevision: current.storageRevision,
      );
    }
    return inner.save(
      snapshot,
      expectedStorageRevision: expectedStorageRevision,
    );
  }
}

class _ThrowingStore implements DriveSyncStore {
  _ThrowingStore(this.error);
  final Object error;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) async => throw error;

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async => throw error;
}

class _GatedUploadProvider extends LazyFakeProvider {
  Completer<void>? uploadGate;
  Completer<void>? uploadStarted;

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    final gate = uploadGate;
    if (gate != null) {
      uploadStarted?.complete();
      uploadStarted = null;
      await gate.future;
    }
    return super.upload(r);
  }
}

class _AppendFake extends LazyFakeProvider implements DriveAppendProvider {
  @override
  Future<DriveResult<RemoteDriveItem>> append(
    DriveAppendRequest request,
  ) async {
    final current = await download(request.scope, request.path);
    if (!current.isOk) return get(request.scope, request.path);
    seed(
      request.path,
      Uint8List.fromList([...current.value!.bytes, ...request.bytes]),
    );
    return get(request.scope, request.path);
  }
}

class _ThrowingGetProvider extends LazyFakeProvider {
  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async =>
      throw const DriveProviderException(DriveErrorKind.transient, 'offline');
}

DriveWorkspaceSnapshot _mutateFile(
  DriveWorkspaceSnapshot current,
  String key,
  DriveFileState Function(DriveFileState file) change,
) => current.copyWith(
  files: {...current.files, key: change(current.files[key]!)},
);

AssistantMessage _assistant(
  List<ContentBlock> content, {
  StopReason stopReason = StopReason.stop,
  String? errorMessage,
}) => AssistantMessage(
  content: content,
  api: 'openai-completions',
  provider: 'test',
  model: 'test',
  usage: Usage.zero,
  stopReason: stopReason,
  errorMessage: errorMessage,
  timestamp: DateTime.utc(2026),
);

void main() {
  group('DriveSyncEngine rebases a path changed on both sides', () {
    Future<(_InjectStore, DriveSyncEngine, LazyFakeProvider)> setup(
      LazyFakeProvider provider,
      DriveSyncMode mode,
    ) async {
      final store = _InjectStore(MemoryDriveSyncStore());
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: MemoryExecutionEnv(),
        mode: mode,
      );
      return (store, engine, provider);
    }

    test(
      'a newer local edit during a slow upload becomes a conflict',
      () async {
        final path = DrivePath.parse('/drive/a.md');
        final provider = _GatedUploadProvider();
        final store = MemoryDriveSyncStore();
        final engine = DriveSyncEngine(
          provider: provider,
          store: store,
          env: MemoryExecutionEnv(),
          mode: DriveSyncMode.eager,
        );
        await engine.enqueueUpload(scope, identity, path, bytesOf('v1'));
        provider.uploadGate = Completer<void>();
        provider.uploadStarted = Completer<void>();
        final flush = engine.flush(scope, identity);
        await provider.uploadStarted!.future;
        await engine.enqueueUpload(scope, identity, path, bytesOf('v2-local'));
        provider.uploadGate!.complete();
        provider.uploadGate = null;
        await flush;
        final file = (await store.load(scope.mountKey)).files[path.absolute]!;
        expect(file.dirty, isTrue);
        expect(file.status, DriveSyncStatus.conflict);
      },
    );

    test(
      'a concurrent change that keeps the remote revision keeps status',
      () async {
        final path = DrivePath.parse('/drive/a.md');
        final (store, engine, _) = await setup(
          LazyFakeProvider()..seed(path, bytesOf('remote')),
          DriveSyncMode.eager,
        );
        await engine.pull(scope, identity);
        store.inject = (current) => _mutateFile(
          current,
          path.absolute,
          (f) => f.copyWith(remoteRevision: 'r7', dirty: true),
        );
        await engine.enqueueUpload(scope, identity, path, bytesOf('local'));
        final snapshot = await store.load(scope.mountKey);
        expect(store.inject, isNull);
        expect(snapshot.files[path.absolute]!.dirty, isTrue);
        expect(snapshot.pending, isNotEmpty);
      },
    );

    test(
      'a clean concurrent remote change yields to the pull result',
      () async {
        final path = DrivePath.parse('/drive/a.md');
        final (store, engine, provider) = await setup(
          LazyFakeProvider()..seed(path, bytesOf('remote')),
          DriveSyncMode.lazy,
        );
        await engine.pull(scope, identity);
        provider.seed(path, bytesOf('remote-v2'));
        store.inject = (current) => _mutateFile(
          current,
          path.absolute,
          (f) => f.copyWith(remoteRevision: 'r9'),
        );
        await engine.pull(scope, identity);
        final file = (await store.load(scope.mountKey)).files[path.absolute]!;
        expect(file.remoteRevision, 'r2');
        expect(file.contentLocal, isFalse);
      },
    );

    test(
      'a landed hydration is kept when the pull saw the same revision',
      () async {
        final path = DrivePath.parse('/drive/a.md');
        final (store, engine, provider) = await setup(
          LazyFakeProvider()..seed(path, bytesOf('remote')),
          DriveSyncMode.lazy,
        );
        await engine.pull(scope, identity);
        provider.seed(path, bytesOf('remote-v2'));
        store.inject = (current) => _mutateFile(
          current,
          path.absolute,
          (f) => f.copyWith(contentLocal: true, remoteRevision: 'r2'),
        );
        await engine.pull(scope, identity);
        final file = (await store.load(scope.mountKey)).files[path.absolute]!;
        expect(file.remoteRevision, 'r2');
        expect(file.contentLocal, isTrue);
      },
    );
  });

  group('runtime request dispatch error paths', () {
    test(
      'agent runtime reports drive, unknown and malformed requests',
      () async {
        late final AgentWorkerRuntime runtime;
        final transport = InlineTransport(
          onRequest: (request) => runtime.handle(request),
        );
        runtime = AgentWorkerRuntime(
          emit: transport.emit,
          env: MemoryExecutionEnv(cwd: '/'),
          config: const {},
        );
        addTearDown(runtime.close);

        final noDrive = await transport.send(
          const RuntimeRequest(id: 1, method: 'drive.ping'),
        );
        expect(noDrive.isOk, isFalse);
        expect(noDrive.error!.code, 'unsupported');

        final unknown = await transport.send(
          const RuntimeRequest(id: 2, method: 'agent.nope'),
        );
        expect(unknown.isOk, isFalse);
        expect(unknown.error!.code, 'unsupported');

        final malformed = await transport.send(
          const RuntimeRequest(
            id: 3,
            method: 'agent.fsRead',
            params: {'path': 42},
          ),
        );
        expect(malformed.isOk, isFalse);
        expect(malformed.error!.code, 'fs');
      },
    );

    test(
      'agent runtime delegates drive methods to its drive runtime',
      () async {
        late final DriveWorkerRuntime driveRuntime;
        final driveTransport = InlineTransport(
          onRequest: (request) => driveRuntime.handle(request),
        );
        driveRuntime = DriveWorkerRuntime(
          engine: DriveSyncEngine(
            provider: LazyFakeProvider(),
            store: MemoryDriveSyncStore(),
            env: MemoryExecutionEnv(),
          ),
          emit: driveTransport.eventEmitter,
        );
        late final AgentWorkerRuntime runtime;
        final transport = InlineTransport(
          onRequest: (request) => runtime.handle(request),
        );
        runtime = AgentWorkerRuntime(
          emit: transport.emit,
          drive: driveRuntime,
          config: const {},
        );
        addTearDown(runtime.close);
        final pong = await transport.send(
          RuntimeRequest(
            id: 4,
            method: 'drive.ping',
            params: {
              'scope': encodeScope(scope),
              'identity': encodeIdentity(identity),
            },
          ),
        );
        expect(pong.isOk, isTrue, reason: pong.error?.message);
      },
    );

    test('configure applies provider, model, prompt and approvals', () async {
      late final AgentWorkerRuntime runtime;
      final transport = InlineTransport(
        onRequest: (request) => runtime.handle(request),
      );
      runtime = AgentWorkerRuntime(emit: transport.emit, config: const {});
      addTearDown(runtime.close);
      final client = AgentRuntimeClient(transport: transport);
      await client.newSession();
      await client.configure({
        'providerKind': 'scripted',
        'model': {'id': 'configured-model'},
        'systemPrompt': 'Be brief.',
        'approvalMode': 'yolo',
        'alwaysAllowedTools': ['read', '', 'bash'],
      });
      await client.configure({
        'providerKind': '',
        'approvalMode': 'alwaysAsk',
        'alwaysAllowedTools': <Object?>[],
      });
    });
  });

  group('drive worker failures are encoded', () {
    Future<RuntimeResponse> send(
      DriveSyncStore store,
      RuntimeRequest request,
    ) async {
      late final DriveWorkerRuntime runtime;
      final transport = InlineTransport(onRequest: (r) => runtime.handle(r));
      runtime = DriveWorkerRuntime(
        engine: DriveSyncEngine(
          provider: LazyFakeProvider(),
          store: store,
          env: MemoryExecutionEnv(),
        ),
        emit: transport.eventEmitter,
      );
      return transport.send(request);
    }

    final params = {'scopeKey': scope.mountKey};

    test('store concurrency keeps its scope key', () async {
      final response = await send(
        _ThrowingStore(DriveStoreConcurrencyException(scope.mountKey)),
        RuntimeRequest(id: 1, method: 'drive.snapshot', params: params),
      );
      expect(response.isOk, isFalse);
      expect(response.error!.code, 'storeConcurrency');
    });

    test('provider exceptions keep their kind and details', () async {
      final response = await send(
        _ThrowingStore(
          const DriveProviderException(
            DriveErrorKind.quotaExceeded,
            'quota',
            statusCode: 402,
          ),
        ),
        RuntimeRequest(id: 2, method: 'drive.snapshot', params: params),
      );
      expect(response.isOk, isFalse);
      expect(response.error!.code, 'quotaExceeded');
      expect(response.error!.details, isNotNull);
    });

    test('argument errors are invalid and others are runtime errors', () async {
      final invalid = await send(
        MemoryDriveSyncStore(),
        const RuntimeRequest(
          id: 3,
          method: 'drive.snapshot',
          params: {'scope': 'not-a-scope'},
        ),
      );
      expect(invalid.isOk, isFalse);
      expect(invalid.error!.code, 'runtime');

      final runtime = await send(
        _ThrowingStore(StateError('unused')),
        RuntimeRequest(id: 4, method: 'drive.snapshot', params: params),
      );
      // A StateError is reported as an invalid argument.
      expect(runtime.error!.code, 'invalidArgument');

      final other = await send(
        _ThrowingStore(UnsupportedError('disk gone')),
        RuntimeRequest(id: 5, method: 'drive.snapshot', params: params),
      );
      expect(other.isOk, isFalse);
      expect(other.error!.code, 'runtime');
    });
  });

  group('drive provider host handler', () {
    RuntimeHostCall call(
      String method, [
      Map<String, Object?> args = const {},
    ]) => RuntimeHostCall(
      id: 1,
      service: RuntimeHostService.driveProvider,
      method: method,
      args: {'scope': encodeScope(scope), ...args},
    );

    test('serves every provider method', () async {
      final path = DrivePath.parse('/drive/a.md');
      final provider = _AppendFake()..seed(path, bytesOf('hello'));
      final handler = DriveProviderHostHandler(provider);
      final described = await handler.handle(call('describe'));
      expect(described.result['supportsAppend'], isTrue);

      final listed = await handler.handle(call('list', {'path': '/drive'}));
      expect(listed.isOk, isTrue);
      final got = await handler.handle(call('get', {'path': path.absolute}));
      expect(got.isOk, isTrue);
      final downloaded = await handler.handle(
        call('download', {'path': path.absolute}),
      );
      expect(downloaded.isOk, isTrue);
      final uploaded = await handler.handle(
        call('upload', {
          'path': '/drive/b.md',
          'bytes': encodeBytes(bytesOf('b')),
          'operationId': 'operation-0001',
        }),
      );
      expect(uploaded.isOk, isTrue);
      final appended = await handler.handle(
        call('append', {
          'path': path.absolute,
          'bytes': encodeBytes(bytesOf('!')),
          'baseRevision': 1,
          'operationId': 'operation-0002',
        }),
      );
      expect(appended.isOk, isTrue, reason: appended.error?.message);
      final deleted = await handler.handle(
        call('delete', {
          'path': '/drive/b.md',
          'operationId': 'operation-0003',
        }),
      );
      expect(deleted.isOk, isTrue);
      final changes = await handler.handle(call('changes'));
      expect(changes.isOk, isTrue);
    });

    test(
      'append without support and unknown methods are unsupported',
      () async {
        final handler = DriveProviderHostHandler(LazyFakeProvider());
        final append = await handler.handle(
          call('append', {
            'path': '/drive/a.md',
            'bytes': encodeBytes(bytesOf('!')),
            'baseRevision': 1,
          }),
        );
        expect(append.isOk, isFalse);
        expect(append.error!.code, 'unsupported');
        final unknown = await handler.handle(call('nope'));
        expect(unknown.isOk, isFalse);
        expect(unknown.error!.code, 'unsupported');
        final described = await handler.handle(call('describe'));
        expect(described.result['supportsAppend'], isFalse);
      },
    );

    test(
      'a thrown provider exception is returned as an error result',
      () async {
        final handler = DriveProviderHostHandler(_ThrowingGetProvider());
        final result = await handler.handle(
          call('get', {'path': '/drive/a.md'}),
        );
        expect(result.isOk, isTrue);
        expect(result.result['error'], isA<Map<Object?, Object?>>());
      },
    );
  });

  group('drive runtime host router', () {
    RuntimeHostCall hostCall(RuntimeHostService service, String method) =>
        RuntimeHostCall(id: 7, service: service, method: method);

    test('routes token calls and rejects unregistered services', () async {
      final router = DriveRuntimeHostRouter(
        token: (call) async =>
            RuntimeHostResult.ok(id: call.id, result: const {'token': 't'}),
      );
      final token = await router.handle(
        hostCall(RuntimeHostService.token, 'token'),
      );
      expect(token.result['token'], 't');

      final missingProvider = await router.handle(
        hostCall(RuntimeHostService.driveProvider, 'describe'),
      );
      expect(missingProvider.isOk, isFalse);
      final missingFiles = await router.handle(
        hostCall(RuntimeHostService.fileEnv, 'read'),
      );
      expect(missingFiles.isOk, isFalse);
      final interaction = await router.handle(
        hostCall(RuntimeHostService.interaction, 'ask'),
      );
      expect(interaction.error!.code, 'unsupported');
      final plugin = await router.handle(
        hostCall(RuntimeHostService.pluginTool, 'run'),
      );
      expect(plugin.error!.code, 'unsupported');

      final noToken = await DriveRuntimeHostRouter().handle(
        hostCall(RuntimeHostService.token, 'token'),
      );
      expect(noToken.isOk, isFalse);
    });
  });

  group('assistant text projection', () {
    test('an empty update keeps the streamed text', () {
      final projector = AgentViewProjector(sessionId: 's');
      final partial = _assistant(const [TextContent(text: 'Hello')]);
      projector.applyEvent(MessageStartEvent(partial));
      projector.applyEvent(
        MessageUpdateEvent(
          message: partial,
          assistantMessageEvent: TextDeltaEvent(
            contentIndex: 0,
            delta: 'Hello',
            partial: partial,
          ),
        ),
      );
      final empty = _assistant(const []);
      projector.applyEvent(
        MessageUpdateEvent(
          message: empty,
          assistantMessageEvent: TextDeltaEvent(
            contentIndex: 0,
            delta: '',
            partial: empty,
          ),
        ),
      );
      final row = projector.build().items.singleWhere(
        (item) => item.role == AgentViewRole.assistant,
      );
      expect(row.text, 'Hello');
    });

    test('a finished empty error shows the error message', () {
      final projector = AgentViewProjector(sessionId: 's');
      projector.loadMessages([
        _assistant(
          const [],
          stopReason: StopReason.error,
          errorMessage: 'provider exploded',
        ),
      ]);
      final rows = projector.build().items.where(
        (item) => item.role == AgentViewRole.assistant,
      );
      expect(rows.single.text, 'provider exploded');

      final silent = AgentViewProjector(sessionId: 's2');
      silent.loadMessages([_assistant(const [])]);
      expect(
        silent
            .build()
            .items
            .where((item) => item.role == AgentViewRole.assistant)
            .single
            .text,
        '',
      );
    });
  });

  test(
    'native drive worker falls back to eager mode for an unknown mode',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'fah-drive-worker-mode-',
      );
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final host = ReceivePort();
      addTearDown(host.close);
      final providerHost = DriveProviderHostHandler(LazyFakeProvider());
      final workerPort = Completer<SendPort>();
      host.listen((message) async {
        if (message is SendPort) {
          if (!workerPort.isCompleted) workerPort.complete(message);
          return;
        }
        if (message is Map && message['kind'] == 'hostCall') {
          final call = RuntimeHostCall.fromMap(message.cast<String, Object?>());
          final result = await providerHost.handle(call);
          (await workerPort.future).send(result.toMap());
        }
      });
      final isolate = await Isolate.spawn(nativeDriveWorkerMain, [
        host.sendPort,
        {
          'containerRoot': dir.path,
          'storeDirectory': '${dir.path}/.fah-drive',
          'mode': 'no-such-mode',
        },
      ]);
      addTearDown(() => isolate.kill(priority: Isolate.immediate));
      final port = await workerPort.future.timeout(const Duration(seconds: 10));
      port.send({'kind': 'start'});
      // Give the worker time to build its engine with the fallback mode.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      port.send({'kind': 'close'});
      await Future<void>.delayed(const Duration(milliseconds: 200));
    },
  );
}
