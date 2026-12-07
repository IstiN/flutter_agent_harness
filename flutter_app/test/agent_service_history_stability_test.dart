// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2651 — chat history stability during streaming: a mid-run
/// transcript rebuild (the over-window relief / compaction path) must
/// keep the full visible history INCLUDING the live rows the records
/// cannot know yet — the streaming assistant/thinking bubbles and the
/// in-flight tool tiles (the same contract `_applyJumpedTailView`
/// already honors for the jump-to-tail path).
library;

import 'dart:io' as io;

import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_test/flutter_test.dart';

const _iso = '2026-01-01T00:00:00.000Z';

String _header(String id, String timestamp) =>
    '{"type":"session","version":3,"id":"$id","timestamp":"$timestamp",'
    '"cwd":"/work"}\n';

String _userMessage(String id, String parentId, String text) =>
    '{"type":"message","id":"$id","parentId":$parentId,"timestamp":"$_iso",'
    '"message":{"role":"user","content":[{"type":"text","text":'
    '"$text"}]}}\n';

String _assistantMessage(String id, String parentId, String text) =>
    '{"type":"message","id":"$id","parentId":$parentId,"timestamp":"$_iso",'
    '"message":{"role":"assistant","content":[{"type":"text","text":'
    '"$text"}]}}\n';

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

Agent _createAgent() {
  return Agent(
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
  );
}

AgentService _service(io.Directory tmp) {
  final service = AgentService(
    agent: _createAgent(),
    env: LocalExecutionEnv(cwd: tmp.path),
    sessionsRoot: tmp.path,
    repo: JsonlSessionRepo(
      fs: LocalFileSystem(cwd: tmp.path),
      sessionsRoot: tmp.path,
    ),
    watchExternalSessions: false,
    includeSharedSessionRoots: false,
  );
  return service;
}

void main() {
  test('gh-2651 AC3: relaunching with a 40-message session restores the '
      'full prior history (no truncation to a last-N window)', () async {
    final tmp = await io.Directory.systemTemp.createTemp('fa_gh2651');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } on io.FileSystemException {
        // Best effort: a leaked temp dir must not fail the suite.
      }
    });
    final buffer = StringBuffer(_header('session-a', '2026-01-01T00:00:00Z'));
    for (var i = 0; i < 20; i++) {
      final userId = 'a${i * 2}';
      final replyId = 'a${i * 2 + 1}';
      // Records CHAIN on the branch (parentId = the previous record):
      // the tree walk renders the parent chain of the leaf, so an
      // unlinked record is a side branch and never renders.
      buffer
        ..write(
          _userMessage(
            userId,
            i == 0 ? 'null' : '"a${i * 2 - 1}"',
            'prompt $i',
          ),
        )
        ..write(_assistantMessage(replyId, '"$userId"', 'reply $i'));
    }
    await io.File(
      '${tmp.path}/session-a.jsonl',
    ).writeAsString(buffer.toString());
    final service = _service(tmp);
    addTearDown(service.dispose);
    await service.initialize();
    final stored = (await service.listSessions()).single;
    // A small session (40 records << the 200-record chunk / 600-record
    // residency) opens FULL: every persisted message renders.
    await service.loadSession(stored);
    final prompts = service.messages
        .where((m) => m.role == 'user')
        .map((m) => m.content)
        .toList();
    expect(
      prompts,
      hasLength(20),
      reason: 'all 20 user prompts render after the relaunch (40 records)',
    );
    expect(prompts.first, contains('prompt 0'));
    expect(prompts.last, contains('prompt 19'));
    expect(
      service.messages.where((m) => m.role == 'assistant'),
      hasLength(20),
      reason: 'all 20 assistant replies render after the relaunch',
    );
  });

  test('gh-2651: a mid-run transcript rebuild keeps the live rows '
      '(streaming bubbles + in-flight tool tiles)', () async {
    final tmp = await io.Directory.systemTemp.createTemp('fa_gh2651');
    addTearDown(() async {
      try {
        await tmp.delete(recursive: true);
      } on io.FileSystemException {
        // Best effort: a leaked temp dir must not fail the suite.
      }
    });
    await io.File('${tmp.path}/session-a.jsonl').writeAsString(
      _header('session-a', '2026-01-01T00:00:00.000Z') +
          _userMessage('a1', 'null', 'first prompt') +
          _userMessage('a2', '"a1"', 'second prompt'),
    );
    final service = _service(tmp);
    addTearDown(service.dispose);
    await service.initialize();
    final stored = (await service.listSessions()).single;
    await service.loadSession(stored);
    // Baseline: whatever the presentation projection yields for the two
    // seeded records (consecutive user prompts may merge).
    final historyBaseline = service.messages.length;
    expect(historyBaseline, greaterThanOrEqualTo(1));

    // An active run: the live rows the events feed appended (not records
    // yet — they persist at their turn boundaries).
    final thinking = FahChatMessage(role: 'thinking', content: 'mulling it');
    service
      ..currentThinkingMessage = thinking
      ..currentAssistantMessage = FahChatMessage(role: 'assistant', content: '')
      ..messages.addAll([thinking, service.currentAssistantMessage!]);
    service.currentAssistantMessage!.content = 'partial reply';
    final tile = FahChatMessage(role: 'system', content: '[bash] ls');
    service
      ..inFlightToolRows.add((toolName: 'bash', row: tile))
      ..messages.add(tile);
    expect(service.messages, hasLength(historyBaseline + 3));

    // The mid-run rebuild (over-window relief runs while the agent is
    // mid-task): history must stay AND the live rows must survive.
    await service.rebuildTranscriptFromSession();

    expect(
      service.messages.length,
      greaterThanOrEqualTo(historyBaseline),
      reason: 'the persisted history stays in the list',
    );
    expect(
      service.messages.contains(service.currentAssistantMessage),
      isTrue,
      reason:
          'the streaming assistant bubble survives the rebuild — '
          'finalizeAssistant keeps mutating it in place; if it leaves the '
          'list, the rest of the streamed reply renders nowhere',
    );
    expect(
      service.messages.contains(thinking),
      isTrue,
      reason: 'the thinking bubble survives the rebuild',
    );
    expect(
      service.messages.contains(tile),
      isTrue,
      reason: 'the in-flight tool tile survives the rebuild',
    );
  });
}
