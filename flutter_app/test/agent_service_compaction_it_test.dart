// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Every test here spins the full agent-service stack (fakes, no network)
// and runs ~25s apiece on the Linux CI shard — well under the 30s default
// locally but over it once the shard's sibling processes contend (run
// 53175496016: IT-4 store-override timed out at 0:30 under load while
// 11/11 pass locally in the same 25s ballpark). Raise the ceiling, same
// as the cli_visual suites.
@Timeout(Duration(minutes: 2))
/// gh-1077 — app-side compaction integration tests (fakes, no network):
///
/// - **IT-1 (AC1)**: a session driven past the threshold compacts, and the
///   summarizer call rides the `smol` role resolved through the
///   store-backed roles chain (not the main connection).
/// - **IT-2 (AC2)**: with the summarizer call forced to fail everywhere,
///   the app shows the in-chat failure notice naming where to fix it
///   (string asserted), the session stays usable, and no fake summary is
///   invented — the failure-safe invariant (nothing appended, history
///   never lost) holds. E4: the next turn retries cleanly.
/// - **IT-3 (AC4)**: the loop's over-window guard hands the transcript to
///   the app's `overWindowRelief` — ONE synchronous relief attempt, the
///   relieved transcript retried, the turn completes instead of dying.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/task_models_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'hand_over_fixture.dart';

/// A text responder that records which MODEL ids it served; a merged
/// hand-over call (GOAL #2394) gets a valid transfer built from its own
/// instruction instead of the bare text.
StreamFunction _recordingText(List<String> seen, String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    seen.add(model.id);
    final reply = isHandOverCall(context)
        ? handOverReplyFor(context, text: text)
        : text;
    stream.push(
      DoneEvent(
        reason: StopReason.stop,
        message: AssistantMessage(
          content: [TextContent(text: reply)],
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
  };
}

/// Errors every summarization-shaped call (structured judge, structured
/// checkpoint, classic summary); answers ordinary turns with [text].
StreamFunction _failingSummarizer(List<String> seen, String text) {
  bool isSummarization(Context context) =>
      context.systemPrompt == summarizationSystemPrompt ||
      context.systemPrompt == hideJudgeSystemPrompt ||
      context.systemPrompt == structuredCheckpointPrompt;
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    seen.add(model.id);
    if (isSummarization(context)) {
      stream.push(
        DoneEvent(
          reason: StopReason.error,
          message: AssistantMessage(
            content: const [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.error,
            errorMessage: 'summary backend down',
            timestamp: DateTime.now(),
          ),
        ),
      );
    } else {
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: [TextContent(text: text)],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.stop,
            timestamp: DateTime.now(),
          ),
        ),
      );
    }
    stream.end();
    return stream;
  };
}

Agent _agent(
  StreamFunction stream, {
  int contextWindow = 512,
  String systemPrompt = '',
  List<AgentTool> tools = const [],
}) {
  return Agent(
    model: Model(
      id: 'main-model',
      name: 'main-model',
      api: 'anthropic-messages',
      provider: 'anthropic',
      baseUrl: 'https://main.invalid',
      contextWindow: contextWindow,
      maxTokens: 4096,
      input: const ['text'],
    ),
    systemPrompt: systemPrompt,
    streamFunction: stream,
    toolRegistry: ToolRegistry(tools),
  );
}

void main() {
  group('IT-1 — the smol chain drives compaction (AC1)', () {
    test('gh-2660 UT-3: a keyless store override builds a keyless '
        'ModelRef — no secret name rides the role ref', () {
      final store = TaskModelsStore.inMemory({
        TaskRole.smol: TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'http://127.0.0.1:800/v1',
          modelId: 'llama3',
          keyless: true,
        ),
        TaskRole.subagent: TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'https://delegate.example/v1',
          modelId: 'delegate-1',
        ),
      });
      final roles = StoreBackedRolesMap(store);
      final smolRef = roles[TaskRole.smol]!.single;
      expect(smolRef.keyless, isTrue);
      expect(smolRef.apiKeyName, isNull);
      // E7/inheritMain: a legacy override WITHOUT the marker keeps the
      // legacy interpretation (named credential or main-key inheritance).
      final subagentRef = roles[TaskRole.subagent]!.single;
      expect(subagentRef.keyless, isFalse);
    });

    test('a session past the threshold compacts through the store-backed '
        'smol summarizer', () async {
      final smolSeen = <String>[];
      final env = MemoryExecutionEnv();
      final store = TaskModelsStore.inMemory({
        TaskRole.smol: TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'https://smol.invalid/v1',
          modelId: 'smol-model',
          apiKeyName: 'SMOL_KEY',
        ),
      });
      final service = AgentService(
        agent: _agent(_recordingText(<String>[], 'reply')),
        env: env,
        sessionsRoot: '/sessions',
        taskModelsStore: store,
        bootSecrets: const {'SMOL_KEY': 'smol-secret'},
        rolesStreamFactory: (kind, apiKey) {
          expect(kind, 'openai-completions');
          expect(apiKey, 'smol-secret');
          return _recordingText(smolSeen, 'smol summary');
        },
      );
      addTearDown(service.dispose);
      await service.initialize();

      // Three ~600-char turns cross the scaled threshold (window 512 →
      // trigger ≈ 384), like the main-only threshold test.
      await service.sendText('x' * 600);
      await service.waitForIdle();
      await service.sendText('y' * 600);
      await service.waitForIdle();
      expect(smolSeen, isEmpty, reason: 'under the threshold: no calls yet');
      // GOAL #2394 (E21): the last main send captured S0 …
      expect(
        service.agentForTest.requestSnapshots.validFor(
          service.agentForTest.state.model,
        ),
        isNotNull,
      );

      await service.sendText('z' * 600);
      await service.waitForIdle();
      // … and the post-run compaction dropped it: the next pre-flight
      // goes standalone until the next main send re-captures.
      expect(
        service.agentForTest.requestSnapshots.validFor(
          service.agentForTest.state.model,
        ),
        isNull,
        reason: 'S0 after a run is stale',
      );
      expect(
        service.agentForTest.requestSnapshots.invalidReason,
        'compaction run',
      );

      // A branch_summary-class record landed: the structured checkpoint
      // marker heads the rebuilt chat.
      expect(service.messages.first.content, contains('ckpt·'));
      expect(service.error, isNull);
      // The summarizer call rode the SMOL chain (the resolver-built
      // catalog model), not the main connection.
      expect(smolSeen, contains('smol-model'));
    });
  });

  group('IT-2 — failure surfacing (AC2, E3, E4)', () {
    test('GOAL #2394 (review round 1, host parity): the compaction tuning '
        'knobs reach the app wiring', () {
      final service =
          AgentService(
              agent: _agent(_recordingText(<String>[], 'reply')),
              env: MemoryExecutionEnv(),
              sessionsRoot: '/sessions',
            )
            ..compactionTuningOverride = const CompactionTuning(
              softRatio: 0.5,
              handOverMaxTokens: 2048,
              handOverHysteresisTurns: 7,
            );
      final wiring = service.compactionWiringForTest;
      expect(wiring.softRatio, 0.5);
      expect(wiring.handOverMaxTokens, 2048);
      expect(wiring.handOverHysteresisTurns, 7);
    });

    test('a failing summarizer surfaces the in-chat notice and the session '
        'stays usable', () async {
      final seen = <String>[];
      final env = MemoryExecutionEnv();
      // Window 512 → reserve 128, keep 256, trigger 384. ~1200-char replies
      // (~300 tokens): after two turns the transcript is ~700 tokens — over
      // the trigger, under the window, and the NEWEST message alone exceeds
      // the kept region — so the local-trim valve has nothing droppable and
      // the failure must surface instead of silently no-oping.
      final service = AgentService(
        agent: _agent(_failingSummarizer(seen, 'r' * 1200), contextWindow: 512),
        env: env,
        sessionsRoot: '/sessions',
      );
      addTearDown(service.dispose);
      await service.initialize();

      await service.sendText('a' * 200);
      await service.waitForIdle();
      expect(service.error, isNull);
      expect(
        service.overWindowReliefCountForTest,
        0,
        reason: 'the guard never fired — the turn fits the window',
      );
      expect(
        service.messages.any((m) => m.role == 'system'),
        isFalse,
        reason: 'under the threshold: no compaction, no notice yet',
      );

      await service.sendText('b' * 200);
      await service.waitForIdle();

      // AC2: an in-chat notice names where to fix the summarizer.
      expect(
        service.messages.any(
          (m) =>
              m.role == 'system' &&
              m.content.contains('Settings → Task models → Quick model'),
        ),
        isTrue,
        reason: 'the failure notice must name the fix location',
      );
      // No silent run error, no invented summary, history intact.
      expect(service.error, isNull);
      final rendered = service.messages.map((m) => m.content).join('\n');
      expect(rendered, isNot(contains('compacted into the following summary')));
      expect(rendered, contains('b' * 200));
      expect(service.messages.where((m) => m.role == 'user'), hasLength(2));

      // E4: the next turn's request no longer fits the window — the loop's
      // guard hands it to the relief, the local trim succeeds there (the
      // newest message is tiny), and the session keeps working.
      await service.sendText('ping');
      await service.waitForIdle();
      expect(service.error, isNull);
      expect(service.overWindowReliefCountForTest, 1);
      expect(service.messages.last.content, 'r' * 1200);
    });

    test('the relief drains a pending persist before compacting (gh-2097 '
        're-anchor)', () async {
      final seen = <String>[];
      final env = MemoryExecutionEnv();
      // The app persists asynchronously: the crash-safe persister appends
      // each landed message UNAWAITED, so at relief time the newest
      // record can still be in flight. The gh-2097 structured engine
      // re-anchors the agent state on the session projection at run
      // start — a relief that compacts while the persist is in flight
      // re-anchors on a projection that lacks the just-sent message: the
      // live context loses it (a data loss the retry silently rides)
      // and the local-trim valve finds nothing droppable (the newest
      // remaining message alone busts the kept region), so the turn dies
      // on the guard error instead of being relieved. Cold/loaded
      // schedules hit exactly that (the CI flutter-tests red on this
      // file). The deterministic stand-in: hold the turn-3 record's
      // append in flight until the relief had its chance — pre-fix the
      // relief never waits for it; post-fix it joins the persist drain
      // first.
      final gate = Completer<void>();
      var heldPingAppend = false;
      final gatedFs = _GatedAppendFs(env, (content) {
        if (!content.contains('"ping"') || heldPingAppend) return null;
        heldPingAppend = true;
        return gate.future;
      });
      final service = AgentService(
        agent: _agent(_failingSummarizer(seen, 'r' * 1200), contextWindow: 512),
        env: env,
        repo: JsonlSessionRepo(fs: gatedFs, sessionsRoot: '/sessions'),
        sessionsRoot: '/sessions',
      );
      addTearDown(service.dispose);
      await service.initialize();

      // Same two-turn setup as IT-2 above: the transcript crosses the
      // trigger, the failing summarizer surfaces the notice, and the
      // session stays usable.
      await service.sendText('a' * 200);
      await service.waitForIdle();
      await service.sendText('b' * 200);
      await service.waitForIdle();
      expect(service.overWindowReliefCountForTest, 0);

      // Release the held append while the turn-3 relief is in flight.
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), gate.complete),
      );
      await service.sendText('ping');
      await service.waitForIdle();

      // The relief compacted on a basis that still held the just-sent
      // message: the trim kept it, the retry carried it, the turn
      // completed.
      expect(service.error, isNull);
      expect(service.overWindowReliefCountForTest, 1);
      expect(service.messages.last.content, 'r' * 1200);
    });
  });

  group('IT-3 — over-window relief (AC4)', () {
    test('a mid-run overflow triggers ONE relief attempt and the turn '
        'completes', () async {
      // Window 8192: an ~8500-token tool result balloons the transcript
      // mid-run → the loop's guard refuses request 2 → the relief runs one
      // synchronous compaction → the relieved transcript is retried.
      var streamCalls = 0;
      AssistantMessageEventStream hugeToolThenText(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        streamCalls++;
        final stream = AssistantMessageEventStream();
        if (streamCalls == 1) {
          stream.push(
            DoneEvent(
              reason: StopReason.toolUse,
              message: AssistantMessage(
                content: [
                  ToolCall(
                    id: 'tc-1',
                    name: 'echo',
                    arguments: const {'x': 'go'},
                  ),
                ],
                api: model.api,
                provider: model.provider,
                model: model.id,
                usage: Usage.zero,
                stopReason: StopReason.toolUse,
                timestamp: DateTime.now(),
              ),
            ),
          );
        } else {
          stream.push(
            DoneEvent(
              reason: StopReason.stop,
              message: AssistantMessage(
                content: [TextContent(text: 'continued')],
                api: model.api,
                provider: model.provider,
                model: model.id,
                usage: Usage.zero,
                stopReason: StopReason.stop,
                timestamp: DateTime.now(),
              ),
            ),
          );
        }
        stream.end();
        return stream;
      }

      final echoTool = AgentTool(
        name: 'echo',
        description: 'echo',
        parameters: const {
          'type': 'object',
          'properties': {
            'x': {'type': 'string'},
          },
          'required': ['x'],
        },
        execute: (arguments, cancelToken, onUpdate) async =>
            ToolExecutionResult.text('y' * 34000),
      );
      final env = MemoryExecutionEnv();
      final service = AgentService(
        agent: _agent(hugeToolThenText, contextWindow: 8192, tools: [echoTool]),
        env: env,
        sessionsRoot: '/sessions',
      );
      // This test exercises the over-window guard, not approval: unattended
      // run (write mode would deny the unknown tool with a 37-char note and
      // the ballooned result would never exist).
      service.approval.mode = ApprovalMode.yolo;
      addTearDown(service.dispose);
      await service.initialize();

      await service.sendText('go');
      await service.waitForIdle();

      // AC4: exactly ONE synchronous relief attempt, the turn retried and
      // completed — no dead turn, no loop.
      expect(service.overWindowReliefCountForTest, 1);
      expect(service.messages.last.content, 'continued');
      expect(service.error, isNull);
      expect(
        service.messages.map((m) => m.content).join('\n'),
        isNot(contains('y' * 500)),
        reason: 'the relief compacted the ballooned transcript',
      );
      expect(
        service.messages.where((m) => m.content == 'continued').length,
        1,
        reason: 'no trim→continue loop',
      );
      expect(streamCalls, greaterThanOrEqualTo(2));
    });

    test(
      'E2E-04/IT-19 host leg: a prompt sent while the post-run hand-over '
      'is in flight WAITS for it — records land before the next request',
      () async {
        final order = <String>[];
        final handOverStarted = Completer<void>();
        final releaseHandOver = Completer<void>();
        var mainCalls = 0;
        AssistantMessageEventStream gatedHandOverStream(
          Model model,
          Context context, {
          CancelToken? cancelToken,
        }) {
          final stream = AssistantMessageEventStream();
          if (isHandOverCall(context)) {
            order.add('handover:start');
            handOverStarted.complete();
            // Hold the merged call in flight until the test releases it.
            releaseHandOver.future.then((_) {
              final reply = handOverReplyFor(context, text: 'checkpoint: held');
              stream.push(
                DoneEvent(
                  reason: StopReason.stop,
                  message: AssistantMessage(
                    content: [TextContent(text: reply)],
                    api: model.api,
                    provider: model.provider,
                    model: model.id,
                    usage: Usage.zero,
                    stopReason: StopReason.stop,
                    timestamp: DateTime.now(),
                  ),
                ),
              );
              order.add('handover:done');
              stream.end();
            });
            return stream;
          }
          mainCalls++;
          order.add('main:$mainCalls');
          stream.push(
            DoneEvent(
              reason: StopReason.stop,
              message: AssistantMessage(
                content: [TextContent(text: 'r' * 1200)],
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

        final env = MemoryExecutionEnv();
        final service = AgentService(
          agent: _agent(gatedHandOverStream, contextWindow: 512),
          env: env,
          sessionsRoot: '/sessions',
        );
        addTearDown(service.dispose);
        await service.initialize();

        // Two ~1200-char replies push the transcript into the band: the
        // post-run funnel arms the merged hand-over after turn 2 settles.
        await service.sendText('a' * 200);
        await service.waitForIdle();
        // NOT awaited past idle: the post-run compaction starts inside the
        // settle listener while this future is still resolving.
        final second = service.sendText('b' * 200);
        await handOverStarted.future;
        expect(order, contains('handover:start'));

        // D9/E2E-04: the prompt sent MID-COMPACTION must queue on the gate —
        // no third main request can start before the hand-over settles.
        final third = service.sendText('ping');
        for (var i = 0; i < 12; i++) {
          await Future<void>.delayed(Duration.zero);
          expect(
            order.contains('main:3'),
            isFalse,
            reason:
                'the compacting gate must hold the prompt '
                '(order so far: $order)',
          );
        }
        releaseHandOver.complete();
        await second;
        await third;
        await service.waitForIdle();

        // The prompt held by the gate was queued for the next turn (the
        // settle phase still owns the agent) — a follow-up send drains it,
        // and THAT request is the ordering proof: it cannot ride the
        // pre-compaction projection.
        await service.sendText('go');
        await service.waitForIdle();
        expect(
          order.indexOf('handover:done'),
          lessThan(order.indexOf('main:3')),
          reason: 'order: $order',
        );
        expect(service.error, isNull);
      },
    );
  });

  group('IT-4 — the legacy smol slot (gh-1077 fix contract 1, on-device '
      'parity)', () {
    // These tests exist for the flutter_app CRAP ratchet as much as for
    // the behavior: _legacySmolSlotFromStore is the fallback every
    // resolver-miss takes, and it must stay covered.
    test('a store override the roles chain cannot serve falls back to the '
        'legacy build and the session still compacts', () async {
      final env = MemoryExecutionEnv();
      // The chain has NO usable entry on purpose: the named key is absent
      // from bootSecrets, so resolveRole('smol') throws and the legacy
      // direct-store build serves the slot (main connection's key, the
      // store's endpoint/model).
      final store = TaskModelsStore.inMemory({
        TaskRole.smol: TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'https://smol.invalid/v1',
          modelId: 'smol-legacy',
          apiKeyName: 'SMOL_KEY',
        ),
      });
      final service = AgentService(
        agent: _agent(
          _recordingText(<String>[], 'main summary'),
          contextWindow: 512,
        ),
        env: env,
        sessionsRoot: '/sessions',
        taskModelsStore: store,
        bootSecrets: const {}, // SMOL_KEY missing on purpose
      );
      addTearDown(service.dispose);
      await service.initialize();

      // AppLog is a process-wide ring buffer: assert on the delta this
      // test appends, not the whole dump (other tests log here too).
      final logBefore = AppLog.dump().length;
      await service.sendText('x' * 600);
      await service.waitForIdle();
      await service.sendText('y' * 600);
      await service.waitForIdle();
      await service.sendText('z' * 600);
      await service.waitForIdle();

      // The legacy path executed: the resolver miss is logged, then the
      // legacy slot's summarizer call fails (https://smol.invalid) and the
      // main stream's fallback summary lands.
      final logDelta = AppLog.dump().substring(logBefore);
      expect(
        logDelta,
        contains('smol role unresolved'),
        reason: 'the roles chain threw; the legacy store build took over',
      );

      expect(
        service.messages.first.content,
        contains('compacted into the following summary'),
        reason: 'the main-stream fallback summarized the transcript',
      );

      expect(service.error, isNull);
      expect(
        service.messages.any(
          (m) =>
              m.role == 'system' &&
              m.content.contains('Context compaction failed'),
        ),
        isFalse,
        reason: 'the main-stream fallback saved the run — no failure notice',
      );
    });

    test('a store without a smol override summarizes on the main stream '
        '(resolver miss, empty legacy slot)', () async {
      final env = MemoryExecutionEnv();
      final service = AgentService(
        agent: _agent(
          _recordingText(<String>[], 'main summary'),
          contextWindow: 512,
        ),
        env: env,
        sessionsRoot: '/sessions',
        taskModelsStore: TaskModelsStore.inMemory(const {}),
      );
      addTearDown(service.dispose);
      await service.initialize();

      // AppLog is a process-wide ring buffer: assert on this test's delta.
      final logBefore = AppLog.dump().length;
      await service.sendText('x' * 600);
      await service.waitForIdle();
      await service.sendText('y' * 600);
      await service.waitForIdle();
      await service.sendText('z' * 600);
      await service.waitForIdle();

      // No smol anywhere: the resolver finds no 'smol' role, the legacy
      // store build is empty, the main stream summarizes.
      expect(
        AppLog.dump().substring(logBefore),
        isNot(contains('smol role unresolved')),
      );
      // GOAL #2394: the merged hand-over's tail-layout checkpoint — the
      // range start carries the `[expand a-b]` pointer, the transfer text
      // (with its `ckpt·` header) renders at the record's own position.
      expect(service.messages.first.content, contains('[expand '));
      expect(service.messages.last.content, contains('ckpt·'));
      expect(service.messages.last.content, contains('main summary'));
      expect(service.error, isNull);
    });

    test('an empty smol model id is ignored and the main stream '
        'summarizes', () async {
      final env = MemoryExecutionEnv();
      final store = TaskModelsStore.inMemory({
        TaskRole.smol: TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'https://smol.invalid/v1',
          modelId: '',
        ),
      });
      final service = AgentService(
        agent: _agent(
          _recordingText(<String>[], 'main summary'),
          contextWindow: 512,
        ),
        env: env,
        sessionsRoot: '/sessions',
        taskModelsStore: store,
      );
      addTearDown(service.dispose);
      await service.initialize();

      await service.sendText('x' * 600);
      await service.waitForIdle();
      await service.sendText('y' * 600);
      await service.waitForIdle();
      await service.sendText('z' * 600);
      await service.waitForIdle();

      // The resolver cannot serve an empty model id either way, and the
      // legacy build's isEmpty guard rejects the slot — main summarizes.
      // GOAL #2394: the merged hand-over's tail-layout checkpoint — the
      // range start carries the `[expand a-b]` pointer, the transfer text
      // (with its `ckpt·` header) renders at the record's own position.
      expect(service.messages.first.content, contains('[expand '));
      expect(service.messages.last.content, contains('ckpt·'));
      expect(service.messages.last.content, contains('main summary'));
      expect(service.error, isNull);
      expect(
        service.messages.any(
          (m) =>
              m.role == 'system' &&
              m.content.contains('Context compaction failed'),
        ),
        isFalse,
      );
    });
  });
  group('IT-5 — GOAL #2394 review round 1 (D9/E21)', () {
    test(
      'a prompt sent while the post-run hand-over is in flight waits '
      'for it: the call finishes, its record lands, THEN the run starts',
      () async {
        final release = Completer<void>();
        var mainCalls = 0;
        var handOverCalls = 0;
        AssistantMessage replyFor(Model model, String text) => AssistantMessage(
          content: [TextContent(text: text)],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.now(),
        );
        final service =
            AgentService(
                agent: _agent((model, context, {cancelToken}) {
                  final stream = AssistantMessageEventStream();
                  void emit(String text) {
                    stream.push(
                      DoneEvent(
                        reason: StopReason.stop,
                        message: replyFor(model, text),
                      ),
                    );
                    stream.end();
                  }

                  if (isHandOverCall(context)) {
                    // The post-run call parks until the test releases it.
                    handOverCalls++;
                    unawaited(
                      release.future.then(
                        (_) => emit(handOverReplyFor(context, text: 'handed')),
                      ),
                    );
                    return stream;
                  }
                  mainCalls++;
                  emit(mainCalls == 1 ? 'A' * 600 : 'second reply');
                  return stream;
                }),
                env: MemoryExecutionEnv(),
                sessionsRoot: '/sessions',
              )
              // The post-run soft line sits at 5 % of the window and the
              // keep-recent boundary at 24 tokens: the first run alone arms
              // the merged hand-over with a foldable range (hysteresis is
              // open — no run yet).
              ..compactionTuningOverride = const CompactionTuning(
                softRatio: 0.05,
                keepRecentTokens: 24,
              );
        addTearDown(service.dispose);
        await service.initialize();

        unawaited(service.sendText('a' * 600));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(handOverCalls, 1, reason: 'the post-run call is in flight');
        expect(service.handOverTrigger.gate.isCompacting, isTrue);

        unawaited(service.sendText('second'));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        // D9: the prompt is QUEUED behind the gate — no second main call,
        // no second user record yet.
        expect(mainCalls, 1);
        expect(
          service.messages.where(
            (m) => m.role == 'user' && m.content == 'second',
          ),
          isEmpty,
        );

        release.complete();
        await service.waitForIdle();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await service.waitForIdle();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await service.waitForIdle();
        expect(mainCalls, 2);
        expect(service.error, isNull);
        final contents = [for (final m in service.messages) m.content];
        final transfer = contents.indexWhere(
          (c) => c.contains('## Open User Requests'),
        );
        final second = contents.indexOf('second');
        expect(transfer, greaterThanOrEqualTo(0));
        expect(second, greaterThan(transfer), reason: 'record before prompt');
        expect(contents.last, 'second reply');
        // E21: the second main send captured a FRESH S0 over the epoch
        // the hand-over produced (user, reply, transfer record …).
        final fresh = service.agentForTest.requestSnapshots.validFor(
          service.agentForTest.state.model,
        );
        expect(fresh, isNotNull);
        expect(fresh!.prefixLength, greaterThanOrEqualTo(3));
      },
    );
  });
}

/// In-memory [FileSystem] delegating to [env], whose `appendFile` can HOLD
/// a chosen record's append in flight (test-local stand-in for the
/// cold/loaded scheduling where the crash-safe persist has not drained
/// yet). `holdWhere` returns the future to await before forwarding —
/// `null` forwards immediately. Same decorator shape as the core's
/// `FlakySessionFs` (test/session/flaky_session_fs.dart).
final class _GatedAppendFs implements FileSystem {
  _GatedAppendFs(this._env, this.holdWhere);

  final MemoryExecutionEnv _env;
  final Future<Object?>? Function(String content) holdWhere;

  @override
  String get cwd => _env.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _env.absolutePath(path);

  @override
  Future<Result<void, FileError>> appendFile(
    String path,
    String content,
  ) async {
    final held = holdWhere(content);
    if (held != null) {
      await held;
    }
    return _env.appendFile(path, content);
  }

  @override
  Future<Result<bool, FileError>> exists(String path) => _env.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _env.createDir(path, recursive: recursive);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _env.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _env.listDir(path);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _env.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _env.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _env.readTextFile(path);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _env.remove(path, recursive: recursive, force: force);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _env.joinPath(parts);

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) => _env.writeBinaryFile(path, content);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _env.writeFile(path, content);
}
