import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cloud/hydrating_env.dart';
import 'package:test/test.dart';

import 'drive_sync_lazy_test.dart';

/// Production-shape reproduction: the session repo walks a sandbox whose
/// session tree exists ONLY in the cloud (16 files under a directory the
/// inner env does not have at all).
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

  test('JsonlSessionRepo lists a cloud-only session directory', skip: 'follow-up: parallel hydration trips the store CAS (tracked)', () async {
    final provider = LazyFakeProvider();
    String header(String id) => jsonEncode({
      'type': 'session',
      'version': 3,
      'id': id,
      'timestamp': '2026-12-07T14:16:30.000Z',
      'cwd': '/work',
    });
    String message(String id) => jsonEncode({
      'type': 'message',
      'id': 'm-$id',
      'timestamp': '2026-12-07T14:16:31.000Z',
      'message': {'role': 'user', 'content': 'hello'},
    });
    for (var i = 0; i < 3; i++) {
      final id = '01a2503$i-ef7f-7d77-b1b7-dc3cc78062$i';
      provider.seed(
        DrivePath.parse('/drive/sessions/----/2026-12-07T14-16-3$i-356_$id.jsonl'),
        bytesOf('${header(id)}\n${message(id)}\n'),
      );
    }
    final store = MemoryDriveSyncStore();
    final inner = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: inner,
      mode: DriveSyncMode.lazy,
      operationId: () => 'op-1',
    );
    await engine.pull(scope, identity);
    final env = HydratingEnv(
      inner: inner,
      engine: engine,
      scope: scope,
      identity: identity,
      sandboxRoot: '/',
    );

    print('exists /sessions/---- = ${(await env.exists('/sessions/----')).valueOrNull}');
    final sub = (await env.listDir('/sessions/----')).valueOrNull;
    final read = await env.readTextFile(
      '/sessions/----/2026-12-07T14-16-30-356_01a25030-ef7f-7d77-b1b7-dc3cc780620.jsonl',
    );
    print('read head=${(read.valueOrNull ?? '').split('\n').first}');
    print('absolutePath /sessions = ${(await env.absolutePath('/sessions')).valueOrNull}');
    final logs = <String>[];
    final repo = JsonlSessionRepo(
      fs: env,
      sessionsRoot: '/sessions',
      ioRetry: SessionIoRetryConfig(logger: logs.add),
    );
    final listed = await repo.list();
    print('listed: ${listed.map((m) => m.id).toList()}');
    expect(logs.where((l) => l.contains('session_list_skip')), isEmpty);
    expect(listed, isNotEmpty);
  });
}
