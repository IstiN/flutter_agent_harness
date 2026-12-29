import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  group('AgentWorkerRuntime Milestone 3d-1 parity', () {
    test('registers full pure-Dart builtinTools + ask + host JS extension tools', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      final hostCalls = <RuntimeHostCall>[];
      final client = AgentRuntimeClient.inline(
        (transport) => AgentWorkerRuntime(
          emit: transport.emit,
          callHost: transport.callHost,
          env: env,
          config: {
            'coalesceMs': 0,
            'pluginTools': ['calendar_read'],
            'jsExtensionTools': [
              {'name': 'js_calc', 'description': 'Custom JS calculator'},
            ],
            'turns': [
              {
                'tool': {
                  'id': 'w1',
                  'name': 'write',
                  'args': {'path': '/hello.txt', 'content': 'hello worker'},
                },
              },
              {
                'tool': {
                  'id': 'r1',
                  'name': 'read',
                  'args': {'path': '/hello.txt'},
                },
              },
              {
                'tool': {
                  'id': 'j1',
                  'name': 'js_calc',
                  'args': {'expr': '2+2'},
                },
              },
              {'text': 'all tools succeeded'},
            ],
          },
        ),
      );
      client.transport.hostHandler = (call) async {
        hostCalls.add(call);
        if (call.service == RuntimeHostService.pluginTool &&
            call.args['tool'] == 'js_calc') {
          return RuntimeHostResult.ok(id: call.id, result: {'text': '4'});
        }
        return RuntimeHostResult.failure(
          id: call.id,
          error: const RuntimeError(code: 'unsupported', message: 'unknown'),
        );
      };
      addTearDown(client.close);

      final tools = await client.tools();
      expect(
        tools,
        containsAll(['read', 'write', 'edit', 'ls', 'bash', 'ask', 'calendar_read', 'js_calc']),
      );

      await client.prompt('run tools');
      final items = client.view.items;
      expect(items.any((i) => i.role == AgentViewRole.tool && i.toolName == 'write' && i.status == AgentViewStatus.done), isTrue);
      expect(items.any((i) => i.role == AgentViewRole.tool && i.toolName == 'read' && (i.detail ?? '').contains('hello worker')), isTrue);
      expect(items.any((i) => i.role == AgentViewRole.tool && i.toolName == 'js_calc' && (i.detail ?? '').contains('4')), isTrue);
      expect(items.last.text, 'all tools succeeded');

      expect(
        hostCalls.any((c) => c.args['kind'] == hostJsExtensionKind && c.args['tool'] == 'js_calc'),
        isTrue,
      );

      // Sandbox file RPCs against worker-owned env.
      await client.fsWrite('/note.txt', 'from-ui');
      expect(await client.fsRead('/note.txt'), 'from-ui');
      final listed = await client.fsList('/');
      expect(listed.any((e) => e['name'] == 'note.txt'), isTrue);
      await client.fsDelete('/note.txt');
    });

    test('persists sessions to JSONL, lists, reloads in a fresh runtime, and deletes', () async {
      final env = MemoryExecutionEnv(cwd: '/');

      final client1 = AgentRuntimeClient.inline(
        (transport) => AgentWorkerRuntime(
          emit: transport.emit,
          callHost: transport.callHost,
          env: env,
          config: const {
            'coalesceMs': 0,
            'persistSessions': true,
            'sessionsRoot': '/.sessions',
          },
        ),
      );
      final sid = await client1.newSession(sessionId: 'persisted-1');
      expect(sid, 'persisted-1');
      await client1.prompt('remember this');
      final listed1 = await client1.listSessions();
      final sessions1 = (listed1['sessions'] as List).cast<Map<String, Object?>>();
      expect(sessions1.any((s) => s['id'] == 'persisted-1' && s['persisted'] == true), isTrue);
      await client1.close();

      // Fresh runtime against the same env reloads the persisted JSONL session.
      final client2 = AgentRuntimeClient.inline(
        (transport) => AgentWorkerRuntime(
          emit: transport.emit,
          callHost: transport.callHost,
          env: env,
          config: const {
            'coalesceMs': 0,
            'persistSessions': true,
            'sessionsRoot': '/.sessions',
          },
        ),
      );
      addTearDown(client2.close);

      await client2.switchSession('persisted-1');
      final snap = await client2.snapshot();
      expect(snap.sessionId, 'persisted-1');
      expect(snap.items.map((i) => '${i.role.name}:${i.text}').toList(), contains('user:remember this'));
      expect(snap.items.map((i) => '${i.role.name}:${i.text}').toList(), contains('assistant:echo: remember this'));

      await client2.deleteSession('persisted-1');
      final listedAfter = await client2.listSessions();
      final sessionsAfter = (listedAfter['sessions'] as List).cast<Map<String, Object?>>();
      expect(sessionsAfter.any((s) => s['id'] == 'persisted-1'), isFalse);
    });

    test('compacts session context inside the runtime via agent.compact', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      final client = AgentRuntimeClient.inline(
        (transport) => AgentWorkerRuntime(
          emit: transport.emit,
          callHost: transport.callHost,
          env: env,
          config: const {
            'coalesceMs': 0,
            'persistSessions': true,
            'sessionsRoot': '/.sessions',
          },
        ),
      );
      addTearDown(client.close);

      for (var i = 0; i < 6; i++) {
        await client.prompt('turn $i ${'x' * 200}');
      }
      final result = await client.compact(keepRecentTokens: 10);
      expect(result['compacted'], isTrue);
      expect((result['summary'] as String).isNotEmpty, isTrue);
    });

    test('routes ask tool over host-RPC and unblocks on answer', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      final client = AgentRuntimeClient.inline(
        (transport) => AgentWorkerRuntime(
          emit: transport.emit,
          callHost: transport.callHost,
          env: env,
          config: const {
            'coalesceMs': 0,
            'turns': [
              {
                'tool': {
                  'id': 'ask-1',
                  'name': 'ask',
                  'args': {
                    'questions': [
                      {
                        'question': 'Which target?',
                        'options': [
                          {'label': 'Web'},
                          {'label': 'Android'},
                        ],
                      },
                    ],
                  },
                },
              },
              {'text': 'Got target'},
            ],
          },
        ),
      );
      client.transport.hostHandler = (call) async {
        if (call.service == RuntimeHostService.interaction &&
            call.method == hostAskMethod) {
          return RuntimeHostResult.ok(
            id: call.id,
            result: {
              'answers': [
                {'selected': ['Web']},
              ],
            },
          );
        }
        return RuntimeHostResult.failure(
          id: call.id,
          error: const RuntimeError(code: 'unsupported', message: 'nope'),
        );
      };
      addTearDown(client.close);

      await client.prompt('ask me');
      final askRow = client.view.items.firstWhere((i) => i.toolName == 'ask');
      expect(askRow.status, AgentViewStatus.done);
      expect(askRow.detail, contains('Web'));
    });

    test('native Isolate.spawn opens real disk sandbox via sandboxRoot', () async {
      final dir = await Directory.systemTemp.createTemp('fah_agent_iso_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final client = await startNativeAgentClient(
        config: {
          'coalesceMs': 0,
          'sandboxRoot': dir.path,
          'persistSessions': true,
          'sessionsRoot': '${dir.path}/.sessions',
          'turns': [
            {
              'tool': {
                'id': 'w-disk',
                'name': 'write',
                'args': {'path': 'disk.txt', 'content': 'written from isolate'},
              },
            },
            {'text': 'disk ok'},
          ],
        },
      );
      expect(client, isNotNull);
      addTearDown(client!.close);

      final ping = await client.ping();
      expect(ping['ownsSandbox'], isTrue);
      expect(ping['persistsSessions'], isTrue);

      await client.prompt('write to disk');
      final written = await File('${dir.path}/disk.txt').readAsString();
      expect(written, 'written from isolate');
      expect(client.view.items.last.text, 'disk ok');
    });
  });
}
