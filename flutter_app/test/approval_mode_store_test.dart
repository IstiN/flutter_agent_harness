// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/agent_service.dart';
import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/services/approval_mode_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AgentConfig _config() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'test-model',
  baseUrl: 'https://example.test',
  apiKey: 'test-key',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ApprovalModeStore', () {
    test('missing file loads as null', () async {
      final env = MemoryExecutionEnv();
      expect(await ApprovalModeStore(env).load(), isNull);
    });

    test('corrupt file loads as null instead of crashing', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile('${env.cwd}/approval_mode.json', 'not json {');
      expect(await ApprovalModeStore(env).load(), isNull);
    });

    test('unknown mode name loads as null', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/approval_mode.json',
        '{"version": 1, "mode": "anything-goes"}',
      );
      expect(await ApprovalModeStore(env).load(), isNull);
    });

    test('mode round-trips through the env filesystem', () async {
      final env = MemoryExecutionEnv();
      final store = ApprovalModeStore(env);
      await store.save(ApprovalMode.yolo);
      expect(await ApprovalModeStore(env).load(), ApprovalMode.yolo);

      await store.save(ApprovalMode.alwaysAsk);
      expect(await ApprovalModeStore(env).load(), ApprovalMode.alwaysAsk);
    });
  });

  group('AgentService approval persistence', () {
    test(
      'setApprovalMode persists; a re-created service restores yolo',
      () async {
        final env = MemoryExecutionEnv();
        final first = await AgentService.create(config: _config(), env: env);
        addTearDown(first.dispose);
        expect(first.approval.mode, ApprovalMode.write);

        first.setApprovalMode(ApprovalMode.yolo);
        // The write-through is fire-and-forget; give the env a moment.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        final second = await AgentService.create(config: _config(), env: env);
        addTearDown(second.dispose);
        expect(second.approval.mode, ApprovalMode.yolo);
      },
    );

    test('a persisted mode seeds the service at creation', () async {
      final env = MemoryExecutionEnv();
      await ApprovalModeStore(env).save(ApprovalMode.alwaysAsk);
      final service = await AgentService.create(config: _config(), env: env);
      addTearDown(service.dispose);
      expect(service.approval.mode, ApprovalMode.alwaysAsk);
    });

    test('clone() inherits the current mode, not a fresh disk read', () async {
      final env = MemoryExecutionEnv();
      // Disk says yolo (from an earlier run)...
      await ApprovalModeStore(env).save(ApprovalMode.yolo);
      final service = await AgentService.create(config: _config(), env: env);
      addTearDown(service.dispose);
      // ...but the user dialed this service down in the settings dialog.
      service.setApprovalMode(ApprovalMode.alwaysAsk);
      // Wipe the persisted value: a fresh read would give the default.
      await env.writeFile('${env.cwd}/approval_mode.json', '{}');

      final clone = service.clone();
      addTearDown(clone.dispose);
      expect(clone.approval.mode, ApprovalMode.alwaysAsk);
    });

    test(
      'yolo saved on a wired root-mounted HydratingEnv survives page reload '
      '(unwired boot HydratingEnv + PersistentWebExecutionEnv restore)',
      () async {
        final snapshotStore = InMemoryFsSnapshotStore();
        final inner1 = MemoryExecutionEnv(cwd: '/');
        final persistent1 = await PersistentWebExecutionEnv.restore(
          inner1,
          snapshotStore,
          persistDelay: Duration.zero,
        );
        final hydrating1 = HydratingEnv(inner: persistent1, sandboxRoot: '/');
        const identity = CloudIdentity(
          tenantId: 't1',
          subject: 's1',
          deviceId: 'd1',
          authGeneration: 1,
        );
        final scope = DriveMountScope.forIdentity(
          providerId: 'test',
          connectionId: 'c1',
          identity: identity,
        );
        final engine = DriveSyncEngine(
          provider: _NoopDriveProvider(),
          store: MemoryDriveSyncStore(),
          env: persistent1,
        );
        // Simulate DriveSyncWiring.wire() running after boot.
        hydrating1.wire(engine: engine, scope: scope, identity: identity);

        await ApprovalModeStore(hydrating1).save(ApprovalMode.yolo);
        await persistent1.flush();

        // Simulate a full browser reload: restore IndexedDB snapshot into a
        // fresh PersistentWebExecutionEnv and wrap in an UNWIRED HydratingEnv
        // (exactly how app_boot.dart creates AgentService before Drive wires).
        final inner2 = MemoryExecutionEnv(cwd: '/');
        final persistent2 = await PersistentWebExecutionEnv.restore(
          inner2,
          snapshotStore,
          persistDelay: Duration.zero,
        );
        final hydrating2 = HydratingEnv(inner: persistent2, sandboxRoot: '/');
        expect(await ApprovalModeStore(hydrating2).load(), ApprovalMode.yolo);

        final restored = await AgentService.create(
          config: _config(),
          env: hydrating2,
        );
        addTearDown(restored.dispose);
        expect(restored.approval.mode, ApprovalMode.yolo);
      },
    );
  });
}


final class _NoopDriveProvider implements DriveSyncProvider {
  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: false,
    conditionalWrites: false,
    revisions: false,
    hashes: false,
    move: false,
    trash: false,
    maxFileBytes: 1024 * 1024,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
