// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — the app-level WT-3 twin (review round 1, thread 1): drives
/// the REAL host resolver [AgentService.expandCompactionRange] against a
/// real session store and asserts the revealed rows land in
/// `service.messages` IMMEDIATELY — above the control, control flipped
/// to its revealed state — without waiting for the next unrelated
/// rebuild. The fa_ui widget test's fake resolver performs the insert
/// itself; only this twin proves the host actually does it (AC3, E2
/// "never a dead button").
library;

import 'package:fa/services/agent_service.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AssistantMessage _assistant(String text, {List<ToolCall>? calls}) {
  return AssistantMessage(
    content: [
      TextContent(text: text),
      ...?calls,
    ],
    api: 'anthropic-messages',
    provider: 'p',
    model: 'm1',
    usage: Usage.zero,
    stopReason: StopReason.stop,
    timestamp: DateTime.utc(2026),
  );
}

ToolCall _call(String id, String name) =>
    ToolCall(id: id, name: name, arguments: {'path': 'x.dart'});

ToolResultMessage _result(String callId, String name, String text) {
  return ToolResultMessage(
    toolCallId: callId,
    toolName: name,
    content: [TextContent(text: text)],
    isError: false,
    timestamp: DateTime.utc(2026),
  );
}

Agent _agent() {
  return Agent(
    model: Model(
      id: 'main-model',
      name: 'main-model',
      api: 'anthropic-messages',
      provider: 'anthropic',
      baseUrl: 'https://main.invalid',
      contextWindow: 200000,
      maxTokens: 4096,
      input: const ['text'],
    ),
    systemPrompt: '',
    streamFunction: (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: [TextContent(text: 'reply')],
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
    },
    toolRegistry: ToolRegistry(const []),
  );
}

void main() {
  late MemoryExecutionEnv env;
  late JsonlSessionRepo repo;

  setUp(() {
    env = MemoryExecutionEnv();
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  });

  /// The bug-fix shaped history: user ask, assistant call(read), result,
  /// assistant text, assistant call(bash)+result, user thanks.
  Future<List<String>> sessionWithHistory(Session session) async {
    final ids = <String>[];
    ids.add(
      await session.appendMessage(UserMessage.text('fix the login crash')),
    );
    ids.add(
      await session.appendMessage(
        _assistant('looking', calls: [_call('c1', 'read')]),
      ),
    );
    ids.add(await session.appendMessage(_result('c1', 'read', 'x' * 16000)));
    ids.add(
      await session.appendMessage(_assistant('found it — token expiry check')),
    );
    ids.add(
      await session.appendMessage(
        _assistant('run tests', calls: [_call('c2', 'bash')]),
      ),
    );
    ids.add(await session.appendMessage(_result('c2', 'bash', 'y' * 12000)));
    ids.add(await session.appendMessage(UserMessage.text('thanks')));
    return ids;
  }

  test('WT-3 twin: the host resolver inserts the revealed rows above the '
      'control in the live transcript immediately', () async {
    // The session on disk: 7-record history + a tail-layout checkpoint
    // (GOAL #2394 fold pointer naming the covered span by stable ids).
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final ids = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'hand-over text rides the tail',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
      layout: compactCheckpointLayoutTail,
    );
    final metadata = await session.getMetadata();

    final service = AgentService(
      agent: _agent(),
      env: env,
      sessionsRoot: '/sessions',
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    addTearDown(service.dispose);
    await service.initialize();
    await service.loadSession(metadata);

    // The transcript renders the fold pointer as the compactionExpand
    // control (AC2) — never a user bubble.
    final controlAt = service.messages.indexWhere(
      (m) => m.data is FaChatExpandControl,
    );
    expect(controlAt, greaterThanOrEqualTo(0));
    final control = service.messages[controlAt].data! as FaChatExpandControl;
    expect(control.hasPayload, isTrue);
    expect(control.revealed, isFalse);
    final countBefore = service.messages.length;

    // THE REAL HOST RESOLVER (AgentService._expandCompactionRange).
    final revealed = await service.expandCompactionRange!(control);
    expect(revealed, isNotNull);
    expect(revealed!, isNotEmpty);

    // AC3 end-to-end: the rows are IN service.messages NOW — inserted
    // ABOVE the control — and the control flipped to revealed. No
    // waiting for the next unrelated rebuild.
    final atAfter = service.messages.indexWhere(
      (m) => m.data is FaChatExpandControl,
    );
    expect(
      atAfter,
      controlAt + revealed.length,
      reason: 'revealed rows sit above the control, control shifted down',
    );
    expect(service.messages.length, countBefore + revealed.length);
    final controlAfter = service.messages[atAfter].data! as FaChatExpandControl;
    expect(controlAfter.revealed, isTrue);
    for (var i = 0; i < revealed.length; i++) {
      expect(
        service.messages[controlAt + i].content,
        revealed[i].content,
        reason: 'revealed row $i landed in the transcript immediately',
      );
    }
  });

  test('WT-3 twin (E2): an unresolvable control resolves null — no rows '
      'appear and the transcript is untouched', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final ids = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'hand-over text rides the tail',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
      layout: compactCheckpointLayoutTail,
    );
    final metadata = await session.getMetadata();

    final service = AgentService(
      agent: _agent(),
      env: env,
      sessionsRoot: '/sessions',
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    addTearDown(service.dispose);
    await service.initialize();
    await service.loadSession(metadata);

    final countBefore = service.messages.length;
    // A control naming unknown records: the explicit unavailable path.
    final ghost = const FaChatExpandControl(recordIds: ['ghost-1', 'ghost-2']);
    expect(await service.expandCompactionRange!(ghost), isNull);
    expect(service.messages.length, countBefore);
  });

  test('WT-4: a transcript rebuild keeps the revealed rows above the '
      'control (no silent un-reveal)', () async {
    // gh-2554 AC3 persistence: paging (a second load), a persist flush or
    // a branch switch rebuilds the transcript from the session records;
    // the previously revealed history must survive that rebuild above its
    // control — never silently un-reveal.
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final ids = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'hand-over text rides the tail',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
      layout: compactCheckpointLayoutTail,
    );
    final metadata = await session.getMetadata();

    final service = AgentService(
      agent: _agent(),
      env: env,
      sessionsRoot: '/sessions',
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    addTearDown(service.dispose);
    await service.initialize();
    await service.loadSession(metadata);

    final controlAt = service.messages.indexWhere(
      (m) => m.data is FaChatExpandControl,
    );
    final control = service.messages[controlAt].data! as FaChatExpandControl;
    final revealed = await service.expandCompactionRange!(control);
    expect(revealed, isNotNull);
    final revealedCount = revealed!.length;

    // The rebuild trigger: a reload of the same session (the persist
    // flush / branch-switch shape) — the transcript is rebuilt from the
    // records via buildChatTranscriptRows and the revealed rows must be
    // re-spliced above the control from the reveal cache.
    await service.loadSession(metadata);

    final controlAtAfterRebuild = service.messages.indexWhere(
      (m) => m.data is FaChatExpandControl,
    );
    expect(controlAtAfterRebuild, greaterThanOrEqualTo(0));
    expect(
      controlAtAfterRebuild,
      greaterThanOrEqualTo(revealedCount),
      reason: 'the revealed rows sit above the control after the rebuild',
    );
    for (var i = 0; i < revealedCount; i++) {
      expect(
        service.messages[controlAtAfterRebuild - revealedCount + i].content,
        revealed[i].content,
        reason: 'revealed row $i survives the rebuild above the control',
      );
    }
  });
}
