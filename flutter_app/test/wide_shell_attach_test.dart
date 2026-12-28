// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

StreamFunction _singleTextResponse(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final message = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    stream.push(DoneEvent(reason: StopReason.stop, message: message));
    stream.end();
    return stream;
  };
}

AgentService _fakeService(ExecutionEnv env) {
  return AgentService(
    agent: Agent(
      model: Model(
        id: 'test-model',
        api: 'test-api',
        provider: 'test',
        baseUrl: 'https://example.com',
        contextWindow: 100000,
        maxTokens: 4096,
      ),
      systemPrompt: 'You are Fa.',
      streamFunction: _singleTextResponse('ok'),
      toolRegistry: ToolRegistry(const []),
    ),
    env: env,
    sessionsRoot: '/sessions',
    config: AgentConfig(
      providerKind: 'test',
      modelId: 'test-model',
      baseUrl: 'https://example.com',
      apiKey: '',
    ),
  );
}

/// A live-lease open uses the SAME ordinary ChatScreen and composer. The
/// existing owner remains the only writer; the second device forwards
/// input and follows the normal transcript projection without any popup.
void main() {
  // 14:32 wall-clock: the seeded sidecar mtime is always live.
  final DateTime now = DateTime(2026, 9, 15, 14, 32);

  testWidgets(
    'a live-lease open attaches instead of a second writer; the composer '
    'mails the owner through the fabric',
    (tester) async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final store = FileSessionLeaseStore(env: env, now: () => now);
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      await session.appendSessionName('steered');
      final meta = await session.getMetadata();
      final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;

      // A live CLI lease on the session (heartbeat fresh, host cli).
      final sidecar = store.sidecarPath(meta.path);
      await env.writeFile(
        sidecar,
        const JsonEncoder.withIndent('  ').convert({
          'host': 'cli',
          'sessionId': meta.id,
          'pid': 4242,
          'bootId': 'owner-boot',
          'heartbeatAt': now.toUtc().toIso8601String(),
          'acquiredAt': now.toUtc().toIso8601String(),
        }),
      );
      env.setMtime(sidecar, now.millisecondsSinceEpoch);

      final manager =
          FlutterSessionManager(
              env: env,
              sessionsRoot: '/sessions',
              leaseStore: store,
            )
            ..addSession('active-session', _fakeService(env))
            ..switchTo('active-session');

      await tester.pumpWidget(
        MaterialApp(home: WideLayoutShell(manager: manager)),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      // The persisted (live-leased) row is in the sidebar — open it.
      await tester.scrollUntilVisible(
        find.text('steered').last,
        120,
        scrollable: find
            .descendant(
              of: find.byType(WideLayoutShell),
              matching: find.byType(Scrollable),
            )
            .last,
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('steered').last);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));

      // The SAME ordinary chat/composer opens inline. No attached-view
      // model and absolutely no popup is allowed on the second device.
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(manager.active?.id, meta.id);
      expect(manager.active?.service.isRunningAgentAttached, isTrue);
      expect(manager.active?.service.runningAgentOwner?.pid, 4242);

      // The composer hands the message to the owner's mailbox — the
      // fabric inbox colocated with the session (root/slug from the
      // session path), attributed as the app viewer.
      await tester.enterText(find.byType(TextField).last, 'steer: run tests');
      // The primary button morphs voice-mode → Send once text lands
      // (animated switcher); let the Send glyph build before tapping.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.send_rounded));
      await tester.pump(const Duration(seconds: 1));

      final fabric = FileMessagingRepository(
        env: env,
        root: '/sessions/--work--/messages',
      );
      final mail = await fabric.peek('${meta.id}/main');
      expect(mail, hasLength(1));
      expect(mail.single.fromId, 'Fa.app user');
      expect(mail.single.kind, AgentMessageKind.user);
      expect(mail.single.text, 'steer: run tests');

      // Zero bytes to the session file: the app never became a writer.
      expect((await env.readTextFile(meta.path)).valueOrNull, bytesBefore);

      // The owner's next turn arrives in the SAME normal message list and
      // ChatScreen through the existing JSONL watch — no attached rows.
      await session.appendMessage(
        AssistantMessage(
          content: [TextContent(text: 'owner live answer')],
          api: 'test-api',
          provider: 'test',
          model: 'test-model',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.now(),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(
        manager.active?.service.messages.last.content,
        'owner live answer',
      );
      expect(find.text('owner live answer'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      manager.active?.service.dispose();
      manager.dispose();
      await tester.pump(const Duration(seconds: 3));
    },
  );
}
