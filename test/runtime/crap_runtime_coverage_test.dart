import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

import '../cloud/drive_sync_lazy_test.dart';

/// Transport that answers every request with a fixed failure, so the
/// client's error decoding can be exercised for each runtime error shape.
final class _FailingTransport implements RuntimeTransport {
  _FailingTransport(this.error);

  final RuntimeError error;
  final _events = StreamController<RuntimeEvent>.broadcast();

  @override
  Future<RuntimeResponse> send(RuntimeRequest request) async =>
      RuntimeResponse.failure(id: request.id, error: error);

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  set hostHandler(
    Future<RuntimeHostResult> Function(RuntimeHostCall call)? handler,
  ) {}

  @override
  Future<void> get done => Completer<void>().future;

  @override
  Future<void> close() async => _events.close();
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

  group('DriveEngineClient decodes runtime failures', () {
    Future<Object> failureFor(RuntimeError error) async {
      final client = DriveEngineClient(
        transport: _FailingTransport(error),
        provider: LazyFakeProvider(),
      );
      try {
        await client.store.load(scope.mountKey);
        fail('expected the load to throw');
      } on Object catch (e) {
        return e;
      } finally {
        await client.close();
      }
    }

    test('store concurrency keeps its type and scope key', () async {
      final e = await failureFor(
        const RuntimeError(code: 'storeConcurrency', message: 'scope-x'),
      );
      expect(e, isA<DriveStoreConcurrencyException>());
      expect((e as DriveStoreConcurrencyException).scopeKey, 'scope-x');
    });

    test('provider failures are rebuilt from the details', () async {
      final e = await failureFor(
        const RuntimeError(
          code: 'quotaExceeded',
          message: 'quota',
          details: {
            'kind': 'quotaExceeded',
            'message': 'drive quota exceeded',
            'statusCode': 402,
            'retryAfterMs': 1500,
            'providerOperationId': 'op-1',
          },
        ),
      );
      expect(e, isA<DriveProviderException>());
      final p = e as DriveProviderException;
      expect(p.kind, DriveErrorKind.quotaExceeded);
      expect(p.message, 'drive quota exceeded');
      expect(p.statusCode, 402);
      expect(p.retryAfter, const Duration(milliseconds: 1500));
      expect(p.providerOperationId, 'op-1');
    });

    test('unknown provider kinds fall back to transient', () async {
      final e = await failureFor(
        const RuntimeError(
          code: 'weird',
          message: 'fallback message',
          details: {'kind': 'no-such-kind'},
        ),
      );
      expect(e, isA<DriveProviderException>());
      final p = e as DriveProviderException;
      expect(p.kind, DriveErrorKind.transient);
      expect(p.message, 'fallback message');
      expect(p.retryAfter, isNull);
    });

    test('invalid arguments and other codes become StateErrors', () async {
      final invalid = await failureFor(
        const RuntimeError(code: 'invalidArgument', message: 'bad scope'),
      );
      expect(invalid, isA<StateError>());
      expect((invalid as StateError).message, 'bad scope');
      final other = await failureFor(
        const RuntimeError(code: 'runtime', message: 'boom'),
      );
      expect(other, isA<StateError>());
      expect((other as StateError).message, contains('drive runtime runtime'));
    });
  });

  test('prepared view value types compare by value', () {
    const a = AgentPendingInteractionView(
      id: 'p1',
      kind: 'approval',
      title: 'Run?',
      body: 'bash',
    );
    final a2 = AgentPendingInteractionView.fromMap(a.toMap());
    expect(a, a2);
    expect(a.hashCode, a2.hashCode);
    expect(
      a ==
          const AgentPendingInteractionView(
            id: 'p1',
            kind: 'approval',
            title: 'Run?',
            body: 'other',
          ),
      isFalse,
    );
    expect(a == Object(), isFalse);

    const d = AgentDriveStatusView(
      state: 'syncing',
      label: 'Syncing',
      pendingCount: 2,
    );
    final d2 = AgentDriveStatusView.fromMap(d.toMap());
    expect(d, d2);
    expect(d.hashCode, d2.hashCode);
    expect(
      d == const AgentDriveStatusView(state: 'idle', label: 'Syncing'),
      isFalse,
    );

    const inline = PreparedMarkdownInline(
      kind: PreparedMarkdownInlineKind.link,
      text: 'docs',
      href: 'https://example.com',
    );
    final inline2 = PreparedMarkdownInline.fromMap(inline.toMap());
    expect(inline, inline2);
    expect(inline.hashCode, inline2.hashCode);
    expect(
      inline ==
          const PreparedMarkdownInline(
            kind: PreparedMarkdownInlineKind.link,
            text: 'docs',
          ),
      isFalse,
    );
  });

  test('RpcExecutionEnv resolves relative paths against its cwd', () async {
    final host = MemoryExecutionEnv(cwd: '/');
    await host.createDir('/work/sub', recursive: true);
    await host.writeFile('/work/sub/a.txt', 'one\ntwo\n');
    final handler = FileEnvHostHandler(host);
    final rpc = RpcExecutionEnv((call) => handler.handle(call), cwd: '/work');
    expect(
      (await rpc.absolutePath('sub/a.txt')).valueOrNull,
      '/work/sub/a.txt',
    );
    expect((await rpc.absolutePath('.')).valueOrNull, '/work');
    expect((await rpc.absolutePath('')).valueOrNull, '/work');
    expect((await rpc.absolutePath('/abs')).valueOrNull, '/abs');
    final trailing = RpcExecutionEnv(
      (call) => handler.handle(call),
      cwd: '/work/',
    );
    expect(
      (await trailing.absolutePath('sub/a.txt')).valueOrNull,
      '/work/sub/a.txt',
    );
  });

  test('requestAuthToken asks the host and validates the token', () async {
    Future<String?> ask(
      Future<RuntimeHostResult> Function(RuntimeHostCall call)? handler, {
      String? provider,
    }) async {
      late final AgentWorkerRuntime runtime;
      final transport = InlineTransport(
        onRequest: (request) => runtime.handle(request),
      );
      runtime = AgentWorkerRuntime(
        emit: transport.emit,
        callHost: handler,
        config: const {},
      );
      addTearDown(runtime.close);
      return runtime.requestAuthToken(provider: provider);
    }

    expect(
      await ask((call) async {
        expect(call.args['provider'], 'drive');
        return RuntimeHostResult.ok(
          id: call.id,
          result: const {'token': 'abc'},
        );
      }, provider: 'drive'),
      'abc',
    );
    expect(
      await ask(
        (call) async =>
            RuntimeHostResult.ok(id: call.id, result: const {'token': ''}),
      ),
      isNull,
    );
    expect(
      await ask(
        (call) async =>
            RuntimeHostResult.ok(id: call.id, result: const {'token': 7}),
      ),
      isNull,
    );
    expect(
      await ask(
        (call) async => RuntimeHostResult.failure(
          id: call.id,
          error: const RuntimeError(code: 'unsupported', message: 'no token'),
        ),
      ),
      isNull,
    );
  });

  test('configure webSearch rebuilds the runtime tool registry', () async {
    final env = MemoryExecutionEnv(cwd: '/');
    late final AgentWorkerRuntime runtime;
    final transport = InlineTransport(
      onRequest: (request) => runtime.handle(request),
    );
    runtime = AgentWorkerRuntime(
      emit: transport.emit,
      env: env,
      config: const {},
    );
    final client = AgentRuntimeClient(transport: transport);
    addTearDown(client.close);
    await client.configure({
      'webSearch': {
        'enabled': true,
        'hostSearchUrl': 'https://search.example/s',
        'hostFetchUrl': 'https://search.example/f',
        'hostBearerToken': 'bearer',
      },
    });
    final enabled = await client.tools();
    await client.configure({
      'webSearch': {'hostSearchUrl': 'https://search.example/s'},
    });
    await client.configure({
      'webSearch': {'enabled': false},
    });
    await client.configure({'webSearch': 'not-a-map'});
    expect(enabled, isNotEmpty);
  });
}
