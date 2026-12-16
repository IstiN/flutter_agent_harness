// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// gh-2699 — a SECOND signed-in device must see the sessions Drive
/// already holds: the wiring pulls once at boot (so remote session JSONLs
/// materialize in the sandbox without opening the Files surface) and the
/// session manager refreshes its cached listing when that pull lands.
///
/// Before the fix the boot listing ran against the passthrough env (the
/// wiring had not resolved yet) and nothing ever refreshed it — the app
/// logged «0 persisted sessions», created a fresh chat and the Drive
/// chats stayed invisible until an app restart.
const _identity = CloudIdentity(
  tenantId: 'ai-native.cloud',
  subject: 'user-123',
  deviceId: 'device-ut',
  authGeneration: 1,
);

FaProductConfig _eagerProduct() => FaProductConfig(
  productId: 'ain',
  displayName: 'AIN',
  authEndpoint: Uri.parse('https://ai-native.cloud'),
  driveConfig: FaDriveConfig.fromJson({
    'provider': 'jsr',
    'extensionId': 'ain-drive',
  }),
  driveSyncConfig: FaDriveSyncConfig.fromJson({
    'endpoint': 'https://ai-native.cloud',
    'mode': 'eager',
  }),
  featureFlags: {'driveSync'},
);

FaProductConfig _lazyProduct() => FaProductConfig(
  productId: 'ain',
  displayName: 'AIN',
  authEndpoint: Uri.parse('https://ai-native.cloud'),
  driveConfig: FaDriveConfig.fromJson({
    'provider': 'jsr',
    'extensionId': 'ain-drive',
  }),
  driveSyncConfig: FaDriveSyncConfig.fromJson({
    'endpoint': 'https://ai-native.cloud',
    'mode': 'lazy',
  }),
  featureFlags: {'driveSync'},
);

/// Registers a fake `ain-drive` provider descriptor on a real bridge —
/// the same shape the JS extension registers at trust time (mirrors
/// drive_sync_wiring_test.dart).
JsrDriveBridge _bridgeWithRegistration({
  required Future<Object?> Function(String, Object?) invoke,
  bool delta = false,
}) {
  final bridge = JsrDriveBridge();
  bridge.registerProvider(
    extensionId: 'ain-drive',
    descriptor: {
      'id': 'ain-drive',
      'capabilities': {'changes': delta, 'versions': false},
      'methods': [
        'list',
        if (delta) 'changes',
        'quota',
        'meta',
        'download',
        'openUpload',
        'delete',
      ],
    },
    invoke: invoke,
  );
  return bridge;
}

void main() {
  test('UT-269-1: the boot pull materializes a Drive-pulled session and '
      'signals remoteContentReady (gh-2699)', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _eagerProduct(),
      inner,
      platformSupported: () => true,
    )!;

    // The extension namespace carries the session under /sessions/...;
    // the provider maps it onto /drive/sessions/... on the inner env.
    const sessionPath = '/sessions/work/2026-01-01T00-00-00-000Z_abc123.jsonl';
    final sessionBytes = utf8.encode('{"type":"session","id":"s-boot"}\n');
    final sessionItem = {
      'id': 'item-1',
      'path': sessionPath,
      'name': '2026-01-01T00-00-00-000Z_abc123.jsonl',
      'revision': 'rev-1',
      'size': sessionBytes.length,
    };

    final wiring = DriveSyncWiring(
      productConfig: _eagerProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async {
          switch (method) {
            case 'quota':
              return {'used': 0, 'limit': 1048576};
            case 'list':
              return {
                'items': [sessionItem],
              };
            case 'meta':
              return sessionItem;
            case 'download':
              return {'base64': base64Encode(sessionBytes)};
          }
          return null;
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => _identity,
      deviceId: 'device-ut',
      registrationPoll: const Duration(milliseconds: 10),
      registrationTimeout: const Duration(seconds: 5),
    );
    addTearDown(wiring.dispose);

    // Subscribe BEFORE start(): the pull may land while start() runs.
    final ready = wiring.remoteContentReady.first;
    await wiring.start();
    await ready.timeout(const Duration(seconds: 10));

    // The pulled session bytes landed in the sandbox namespace — a
    // session listing over the wrapped env now sees them without any
    // manual Files-surface open (the second-device repro).
    expect(
      (await inner.exists('/drive$sessionPath')).getOrThrow(),
      isTrue,
      reason: 'the boot pull materializes remote sessions (gh-2699)',
    );
    final pulled = await inner.readBinaryFile('/drive$sessionPath');
    expect(utf8.decode(pulled.getOrThrow()), contains('"id":"s-boot"'));
  });

  test('UT-269-3: every later pull announces itself, not only the boot one '
      '(gh-2699 review)', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _eagerProduct(),
      inner,
      platformSupported: () => true,
    )!;

    // The remote namespace grows while the device is already running —
    // the chat created on device 1 mid-session.
    const bootPath = '/sessions/work/2026-01-01T00-00-00-000Z_abc123.jsonl';
    const laterPath = '/sessions/work/2026-01-02T00-00-00-000Z_def456.jsonl';
    final bootBytes = utf8.encode('{"type":"session","id":"s-boot"}\n');
    final laterBytes = utf8.encode('{"type":"session","id":"s-later"}\n');
    final items = <Map<String, Object?>>[
      {
        'id': 'item-1',
        'path': bootPath,
        'name': '2026-01-01T00-00-00-000Z_abc123.jsonl',
        'revision': 'rev-1',
        'size': bootBytes.length,
      },
    ];
    // The provider addresses remote items by ID, not by path.
    final bytesById = {'item-1': bootBytes, 'item-2': laterBytes};

    final wiring = DriveSyncWiring(
      productConfig: _eagerProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async {
          switch (method) {
            case 'quota':
              return {'used': 0, 'limit': 1048576};
            case 'list':
              return {'items': items};
            case 'meta':
              final id = (args as Map?)?['id'] as String?;
              return items.firstWhere(
                (item) => item['id'] == id,
                orElse: () => items.first,
              );
            case 'download':
              final id = (args as Map?)?['id'] as String?;
              return {'base64': base64Encode(bytesById[id] ?? bootBytes)};
          }
          return null;
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => _identity,
      deviceId: 'device-ut',
      registrationPoll: const Duration(milliseconds: 10),
      registrationTimeout: const Duration(seconds: 5),
    );
    addTearDown(wiring.dispose);

    await wiring.start();
    expect(
      (await inner.exists('/drive$laterPath')).getOrThrow(),
      isFalse,
      reason: 'the later session is not on this device yet',
    );

    // A live device-1 chat appears remotely; the focus arm pulls it.
    items.add({
      'id': 'item-2',
      'path': laterPath,
      'name': '2026-01-02T00-00-00-000Z_def456.jsonl',
      'revision': 'rev-2',
      'size': laterBytes.length,
    });
    final announced = wiring.remoteContentReady.first;
    await wiring.controller!.notifyFocus();
    await announced.timeout(const Duration(seconds: 10));

    expect(
      (await inner.exists('/drive$laterPath')).getOrThrow(),
      isTrue,
      reason: 'a later pull materializes the new remote session',
    );
    final pulled = await inner.readBinaryFile('/drive$laterPath');
    expect(utf8.decode(pulled.getOrThrow()), contains('"id":"s-later"'));
  });

  test('UT-269-2: externalContentChanged refreshes the cached listing '
      'without a manual invalidate (gh-2699)', () async {
    final env = MemoryExecutionEnv(cwd: '/');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final signal = StreamController<void>.broadcast();
    addTearDown(signal.close);
    final manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      includeSharedSessionRoots: false,
      repo: repo,
      externalContentChanged: signal.stream,
    );
    addTearDown(manager.dispose);

    await repo.create(JsonlSessionCreateOptions(id: 's1', cwd: '/work'));
    expect(await manager.listPersistedSessions(), hasLength(1));
    await repo.create(JsonlSessionCreateOptions(id: 's2', cwd: '/work'));
    // Cached inside the 1s listing window — WITHOUT the signal this
    // stays 1 (the stale boot listing the issue reported).
    expect(await manager.listPersistedSessions(), hasLength(1));

    signal.add(null);
    await pumpEventQueue();
    expect(
      await manager.listPersistedSessions(),
      hasLength(2),
      reason: 'the external signal invalidates the cached listing',
    );
  });

  for (final delta in [false, true])
    test(
      'a lazy Drive pull makes owner inbox mail readable delta=$delta',
      () async {
        final inner = MemoryExecutionEnv();
        final wrapped = DriveSyncWiring.wrapIfNeeded(
          _lazyProduct(),
          inner,
          platformSupported: () => true,
        )!;
        const mailPath = '/sessions/----/messages/owner_main/inbox/1_test.json';
        final mailBytes = utf8.encode(
          '{"id":"m1","fromId":"Fa.app user","toId":"owner/main",'
          '"text":"from second device","sentAt":"2026-01-01T00:00:00Z",'
          '"hops":0,"kind":"user"}',
        );
        final item = {
          'id': 'mail-1',
          'path': mailPath,
          'name': '1_test.json',
          'revision': 'rev-1',
          'size': mailBytes.length,
        };
        final wiring = DriveSyncWiring(
          productConfig: _lazyProduct(),
          innerEnv: inner,
          syncEnv: wrapped,
          driveBridge: _bridgeWithRegistration(
            delta: delta,
            invoke: (method, args) async {
              switch (method) {
                case 'quota':
                  return {'used': 0, 'limit': 1048576};
                case 'changes':
                  final cursor = (args as Map?)?['cursor'] as String?;
                  return cursor == null || cursor.isEmpty
                      ? {
                          'entries': [
                            {'op': 'upsert', 'header': item},
                          ],
                          'nextCursor': '1',
                        }
                      : {'entries': <Object?>[], 'nextCursor': null};
                case 'list':
                  return {
                    'items': [item],
                  };
                case 'meta':
                  return item;
                case 'download':
                  return {'base64': base64Encode(mailBytes)};
              }
              return null;
            },
          ),
          platformSupported: () => true,
          storeFactory: MemoryDriveSyncStore.new,
          identityResolver: () async => _identity,
          deviceId: 'device-ut',
          registrationPoll: const Duration(milliseconds: 10),
          registrationTimeout: const Duration(seconds: 5),
        );
        addTearDown(wiring.dispose);
        await wiring.start();

        final repository = FileMessagingRepository(
          env: wrapped,
          root: '/sessions/----/messages',
        );
        final pending = await repository.peek('owner/main');
        expect(pending, hasLength(1));
        expect(pending.single.text, 'from second device');
      },
    );

  test('a Drive-pulled user mail wakes the real owner AgentService', () async {
    AgentService.enableInboxWatcher = true;
    addTearDown(() => AgentService.enableInboxWatcher = false);
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _lazyProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final items = <Map<String, Object?>>[];
    final mailBytes = utf8.encode(
      '{"id":"m1","fromId":"Fa.app user","toId":"owner/main",'
      '"text":"from second device","sentAt":"2026-01-01T00:00:00Z",'
      '"hops":0,"kind":"user"}',
    );
    final wiring = DriveSyncWiring(
      productConfig: _lazyProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async {
          switch (method) {
            case 'quota':
              return {'used': 0, 'limit': 1048576};
            case 'list':
              return {'items': items};
            case 'meta':
              return items.first;
            case 'download':
              return {'base64': base64Encode(mailBytes)};
          }
          return null;
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => _identity,
      deviceId: 'device-ut',
      registrationPoll: const Duration(milliseconds: 10),
      registrationTimeout: const Duration(seconds: 5),
    );
    addTearDown(wiring.dispose);
    await wiring.start();

    final contexts = <Context>[];
    AssistantMessageEventStream recording(
      Model model,
      Context context, {
      CancelToken? cancelToken,
    }) {
      contexts.add(context);
      final stream = AssistantMessageEventStream();
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: [TextContent(text: 'owner answer')],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.stop,
            timestamp: DateTime.now(),
          ),
        ),
      );
      stream.end();
      return stream;
    }

    final owner = await AgentService.create(
      config: AgentConfig(
        providerKind: 'openai-completions',
        modelId: 'test-model',
        baseUrl: 'https://example.test',
        apiKey: '[REDACTED:Sensitive-Value]',
      ),
      env: wrapped,
      sessionsRoot: '/sessions',
      streamFunction: recording,
    );
    addTearDown(owner.dispose);
    await owner.initialize();
    final id = owner.currentSessionId!;
    items.add({
      'id': 'mail-1',
      'path': '/sessions/----/messages/${id}_main/inbox/1_test.json',
      'name': '1_test.json',
      'revision': 'rev-1',
      'size': mailBytes.length,
    });
    await wiring.controller!.pull();

    for (var i = 0; i < 500 && contexts.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(contexts, isNotEmpty);
    expect(
      contexts.first.messages
          .whereType<UserMessage>()
          .map((m) => m.content)
          .join('\n'),
      contains('from second device'),
    );
  });

  test('an opened session polls its canonical transcript mailbox', () async {
    final env = MemoryExecutionEnv(cwd: '/');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final session = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work/project'),
    );
    final metadata = await session.getMetadata();
    final owner = await AgentService.create(
      config: AgentConfig(
        providerKind: 'openai-completions',
        modelId: 'test-model',
        baseUrl: 'https://example.test',
        apiKey: '[REDACTED:Sensitive-Value]',
      ),
      env: env,
      sessionsRoot: '//sessions',
    );
    addTearDown(owner.dispose);
    await owner.initialize();
    await owner.loadSession(metadata);

    const root = '//sessions/--work-project--/messages';
    final canonical = FileMessagingRepository(env: env, root: root);
    final id = owner.currentSessionId!;
    await canonical.sendAtRoot(
      AgentMessage(
        id: 'canonical-mail',
        fromId: 'second-device',
        toId: '$id/main',
        text: 'canonical input',
        sentAt: DateTime.now().toUtc().toIso8601String(),
        kind: AgentMessageKind.user,
      ),
    );

    final manager = owner.subagentManager!;
    expect(await manager.pendingInbox(manager.selfId), hasLength(1));
  });
}
