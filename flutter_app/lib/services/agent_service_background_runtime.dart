import 'dart:async';

import 'package:fa_ui/fa_ui.dart' show FaChatMessage;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_background_runtime.dart';
import 'agent_service.dart';
import 'app_log.dart';

/// Phase 3 unified background runtime client (no feature flag):
/// the background Dart runtime (compiled Web Worker on Web, `Isolate.spawn`
/// on Android/iOS/Windows/macOS/Linux) owns agent execution, pure-Dart tools,
/// JSONL sessions, compaction, and Markdown AST pre-parsing. This extension
/// copies ready-to-render [AgentViewModel] snapshots into [FaChatMessage]s and
/// serves host-RPC calls for approvals, ask dialogs, plugin/JS tools and auth.
extension AgentServiceBackgroundRuntime on AgentService {
  /// Starts the background runtime by default. Falls back gracefully to the
  /// inline agent only when the platform cannot spawn a Worker/Isolate or
  /// when an on-device browser engine (WebLLM / Transformers.js) is active.
  Future<bool> startBackgroundRuntime() async {
    if (backgroundAgentRuntime != null) return true;
    if (!backgroundAgentRuntimeAvailable) return false;
    final kind = providerKindValue;
    if (kind == 'webllm' || kind == 'transformers_js') return false;

    final startSw = Stopwatch()..start();
    final model = agent.state.model;
    final isWebMemory = kIsWeb || env is MemoryExecutionEnv;
    final sandboxRoot = isWebMemory ? null : env.cwd;
    final hostTools = _hostPluginToolsPayload();
    final client = await startBackgroundAgentRuntime(
      config: {
        // On Web the main tab already owns PersistentWebExecutionEnv +
        // DriveSyncWiring's worker; never restore a duplicate sandbox copy
        // or spawn a nested IdbFsSnapshotStore/fah_cpu_worker in the agent
        // worker. Route sandbox file/exec calls via FileEnvHostHandler RPC.
        'unified': false,
        'useHostEnv': isWebMemory,
        'initDrive': false,
        'coalesceMs': 32,
        'persistSessions': !isWebMemory,
        'approvalMode': approval.mode.name,
        if (approval.alwaysAllowedTools.isNotEmpty)
          'alwaysAllowedTools': approval.alwaysAllowedTools,
        'systemPrompt': agent.state.systemPrompt,
        'includeEcho': false,
        if (hostTools.isNotEmpty) 'pluginTools': hostTools,
        if (sandboxRoot != null && sandboxRoot.isNotEmpty)
          'sandboxRoot': sandboxRoot,
        'model': _runtimeModelMap(model),
      },
      hostHandler: _handleBackgroundHostCall,
    );
    if (client == null) {
      AppLog.i(
        'perf',
        'bg-runtime start failed ms=${startSw.elapsedMilliseconds}',
      );
      return false;
    }
    backgroundAgentRuntime = client;
    await syncBackgroundRuntimeConfig(
      syncHistory: agent.state.messages.isNotEmpty,
    );
    AppLog.i(
      'perf',
      'bg-runtime started ms=${startSw.elapsedMilliseconds} '
          'useHostEnv=$isWebMemory approval=${approval.mode.name} '
          'pluginTools=${hostTools.length}',
    );
    var viewSeq = 0;
    client.views.listen((view) {
      if (backgroundAgentRuntime != client) return;
      preparedAgentView = view;
      final sw = Stopwatch()..start();
      applyPreparedAgentView(view);
      final applyMs = sw.elapsedMilliseconds;
      viewSeq++;
      if (applyMs >= 16 || viewSeq % 25 == 0) {
        AppLog.i(
          'perf',
          'bg-view apply rev=${view.revision} items=${view.items.length} '
              'running=${view.running} applyMs=$applyMs seq=$viewSeq',
        );
      }
    });
    return true;
  }

  /// Propagates provider/model/key/systemPrompt/approvalMode changes to the
  /// running background runtime (called on boot and on [reconfigure]).
  Future<void> syncBackgroundRuntimeConfig({bool syncHistory = false}) async {
    final client = backgroundAgentRuntime;
    if (client == null) return;
    final kind = providerKindValue;
    if (kind == 'webllm' || kind == 'transformers_js') return;
    final model = agent.state.model;
    final sw = Stopwatch()..start();
    final hostTools = _hostPluginToolsPayload();
    final historyPayload = syncHistory
        ? [for (final msg in agent.state.messages) msg.toJson()]
        : null;
    try {
      await client.configure({
        'providerKind': kind,
        'apiKey': activeApiKey,
        'systemPrompt': agent.state.systemPrompt,
        'approvalMode': approval.mode.name,
        'alwaysAllowedTools': approval.alwaysAllowedTools,
        if (hostTools.isNotEmpty) 'pluginTools': hostTools,
        'history': ?historyPayload,
        'model': _runtimeModelMap(model),
      });
    } on Object {
      // Best-effort: runtime may be disposing/closed.
      return;
    }
    AppLog.i(
      'agent-comm',
      'bg-runtime configure ms=${sw.elapsedMilliseconds} '
          'approval=${approval.mode.name} model=${model.id} '
          'pluginTools=${hostTools.length}'
          '${historyPayload != null ? ' history=${historyPayload.length}' : ''}',
    );
  }

  /// Disposes the background runtime when [AgentService] shuts down.
  Future<void> disposeBackgroundRuntime() async {
    final client = backgroundAgentRuntime;
    backgroundAgentRuntime = null;
    if (client != null) {
      await client.close();
    }
  }

  /// Routes [trimmed] through the live background runtime (steering when a
  /// run is in flight). Matches _sendFreshPrompt's non-blocking contract:
  /// callers like send_to_main_agent (VoiceChatSubagent) await sendText()
  /// expecting immediate dispatch, never blocking voice for the full main
  /// turn. Returns false when the agent runs inline.
  bool trySendThroughBackgroundRuntime(String trimmed) {
    final background = backgroundAgentRuntime;
    if (background == null) return false;
    if (isStreaming) {
      unawaited(sendThroughBackgroundRuntime(background, trimmed, steer: true));
    } else {
      isStreaming = true;
      notifyListeners();
      unawaited(sendThroughBackgroundRuntime(background, trimmed));
    }
    return true;
  }

  /// Cancels the background run when the runtime is live. Returns false
  /// when the agent runs inline (the caller aborts the inline agent).
  bool tryAbortBackgroundRuntime() {
    final background = backgroundAgentRuntime;
    if (background == null) return false;
    // A transport that already closed (dispose/session switch) must not
    // surface as an unhandled async error from a fire-and-forget abort.
    unawaited(
      background.cancel().catchError((Object e) {
        AppLog.i('perf', 'bg-runtime cancel failed: $e');
      }),
    );
    return true;
  }

  Future<void> sendThroughBackgroundRuntime(
    AgentRuntimeClient client,
    String text, {
    String? sessionId,
    bool steer = false,
  }) async {
    final sw = Stopwatch()..start();
    final target = sessionId ?? 'main';
    AppLog.i(
      'agent-comm',
      'bg-turn start session=$target steer=$steer chars=${text.length}',
    );
    try {
      Map<String, Object?>? promptResult;
      if (steer && sessionId == null) {
        await client.steer(text);
      } else {
        if (sessionId == null) isStreaming = true;
        promptResult = await client.prompt(text, sessionId: sessionId);
      }
      var persistedAdded = 0;
      if (sessionId == null && promptResult != null) {
        persistedAdded = await _persistBackgroundTurnMessages(promptResult);
      }
      AppLog.i(
        'agent-comm',
        'bg-turn done session=$target steer=$steer '
            'ms=${sw.elapsedMilliseconds} items=${client.view.items.length} '
            'persisted=$persistedAdded',
      );
    } on Object catch (error) {
      AppLog.i(
        'agent-comm',
        'bg-turn error session=$target ms=${sw.elapsedMilliseconds} err=$error',
      );
      if (backgroundAgentRuntime == client) {
        this.error = 'Background agent failed: $error';
        notifyListeners();
      }
    } finally {
      if (backgroundAgentRuntime == client &&
          sessionId == null &&
          !client.view.running) {
        isStreaming = false;
        notifyListeners();
      }
    }
  }

  /// Runs a voice subagent turn inside the shared background runtime under a
  /// dedicated `voice` session so voice turns, main agent turns, and Drive
  /// sync never touch or block the Flutter UI thread.
  /// Copies the messages produced by a background-runtime turn onto the
  /// host [agent.state.messages] and flushes them through [persist] so the
  /// session JSONL (and Drive sync) always retain background-executed turns.
  Future<int> _persistBackgroundTurnMessages(
    Map<String, Object?> promptResult,
  ) async {
    final raw = promptResult['newMessages'];
    if (raw is! List || raw.isEmpty) return 0;
    final added = <Message>[];
    for (final entry in raw) {
      if (entry is Map) {
        try {
          added.add(messageFromJson(entry.cast<String, dynamic>()));
        } on FormatException catch (error) {
          AppLog.i('agent-comm', 'bg-turn decode message skipped: $error');
        }
      }
    }
    if (added.isEmpty) return 0;
    final sw = Stopwatch()..start();
    agent.state.messages = [...agent.state.messages, ...added];
    try {
      await persist();
      AppLog.i(
        'agent-comm',
        'bg-turn persisted session=$currentSessionId added=${added.length} '
            'total=${agent.state.messages.length} ms=${sw.elapsedMilliseconds}',
      );
    } on Object catch (error) {
      AppLog.i(
        'agent-comm',
        'bg-turn persist failed session=$currentSessionId err=$error',
      );
    }
    return added.length;
  }

  Future<String?> runVoiceTurnInBackgroundRuntime(String text) async {
    final client = backgroundAgentRuntime;
    if (client == null) return null;
    final result = await client.prompt(text, sessionId: 'voice');
    final rawView = result['view'];
    if (rawView is Map) {
      final view = AgentViewModel.fromMap(rawView.cast<String, Object?>());
      for (var i = view.items.length - 1; i >= 0; i--) {
        if (view.items[i].role == AgentViewRole.assistant) {
          return view.items[i].text;
        }
      }
    }
    return null;
  }

  void applyPreparedAgentView(AgentViewModel view) {
    messages
      ..clear()
      ..addAll([
        for (final item in view.items)
          FaChatMessage(
            id: item.id,
            role: switch (item.role) {
              AgentViewRole.user => 'user',
              AgentViewRole.tool => 'tool',
              AgentViewRole.system => 'system',
              AgentViewRole.thinking => 'assistant',
              AgentViewRole.assistant => 'assistant',
            },
            content: item.role == AgentViewRole.tool
                ? (item.detail == null || item.detail!.isEmpty
                      ? item.text
                      : '${item.text}\n${item.detail}')
                : item.text,
            toolName: item.toolName,
            isError: item.status == AgentViewStatus.error,
            preparedMarkdown: item.markdown,
          ),
      ]);
    isStreaming = view.running;
    notifyListeners();
  }

  Future<RuntimeHostResult> _handleBackgroundHostCall(
    RuntimeHostCall call,
  ) async {
    switch (call.service) {
      case RuntimeHostService.token:
        return RuntimeHostResult.ok(
          id: call.id,
          result: {'token': activeApiKey},
        );
      case RuntimeHostService.interaction:
        if (call.method == hostApprovalMethod) {
          final toolName =
              '${call.args['toolName'] ?? call.args['title'] ?? 'tool'}';
          final tierName = call.args['tier'] as String? ?? 'exec';
          if (approval.mode == ApprovalMode.yolo) {
            AppLog.i(
              'agent-comm',
              'approval auto-approved tool=$toolName tier=$tierName mode=yolo',
            );
            unawaited(syncBackgroundRuntimeConfig());
            return RuntimeHostResult.ok(
              id: call.id,
              result: {
                'approved': true,
                'decision': ApprovalDecision.approveAlways.name,
                'approvalMode': approval.mode.name,
              },
            );
          }
          final prompt = approval.prompt;
          if (prompt == null) {
            AppLog.i(
              'agent-comm',
              'approval denied(no-prompt) tool=$toolName tier=$tierName mode=${approval.mode.name}',
            );
            return RuntimeHostResult.ok(
              id: call.id,
              result: {'approved': false, 'decision': 'deny'},
            );
          }
          final tier = ApprovalTier.values.firstWhere(
            (t) => t.name == tierName,
            orElse: () => ApprovalTier.exec,
          );
          final beforeMode = approval.mode;
          final sw = Stopwatch()..start();
          final decision = await prompt(
            ApprovalRequest(
              toolName: toolName,
              tier: tier,
              arguments: call.args['arguments'] is Map
                  ? (call.args['arguments']! as Map).cast<String, dynamic>()
                  : const <String, dynamic>{},
              reason: '${call.args['reason'] ?? call.args['body'] ?? ''}',
            ),
          );
          if (decision == ApprovalDecision.approveAlways) {
            approval.allowAlways(toolName);
          }
          if (approval.mode != beforeMode ||
              decision == ApprovalDecision.approveAlways) {
            unawaited(syncBackgroundRuntimeConfig());
          }
          AppLog.i(
            'agent-comm',
            'approval prompted tool=$toolName tier=$tierName '
                'mode=${beforeMode.name}->${approval.mode.name} '
                'decision=${decision.name} ms=${sw.elapsedMilliseconds}',
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: {
              'approved': decision != ApprovalDecision.deny,
              'decision': decision.name,
              'approvalMode': approval.mode.name,
            },
          );
        }
        return RuntimeHostResult.ok(id: call.id, result: {'deferred': true});
      case RuntimeHostService.pluginTool:
        final sw = Stopwatch()..start();
        final name = '${call.args['tool'] ?? ''}';
        final args = call.args['args'] is Map
            ? (call.args['args']! as Map).cast<String, dynamic>()
            : <String, dynamic>{};
        final beforeToolsCount = agent.state.tools.length;
        final result = await agent.toolExecutor(
          ToolCall(id: 'host-${call.id}', name: name, arguments: args),
          null,
          null,
        );
        final resynced =
            name == 'others' || agent.state.tools.length != beforeToolsCount;
        // Lazy tool loaders (like `others`) mutate host `agent.state.tools`;
        // re-sync immediately so newly loaded tools (e.g. agent_message) are
        // visible in the worker's LLM schema on the very next turn.
        if (resynced) {
          await syncBackgroundRuntimeConfig();
        }
        final text = result.content
            .whereType<TextContent>()
            .map((b) => b.text)
            .join('\n');
        final compactText = text.replaceAll(RegExp(r'\s+'), ' ').trim();
        final preview = compactText.length > 120
            ? '${compactText.substring(0, 120)}…'
            : compactText;
        final detail = switch (name) {
          'agent_message' =>
            ' to=${args['to']} msgChars=${(args['message']?.toString() ?? '').length} '
                'result="$preview"',
          'others' => ' tool_name=${args['tool_name']}',
          _ => '',
        };
        AppLog.i(
          'agent-comm',
          'host-tool $name$detail ok=${!compactText.startsWith('error:')} '
              'ms=${sw.elapsedMilliseconds} resynced=$resynced',
        );
        return RuntimeHostResult.ok(id: call.id, result: {'text': text});
      case RuntimeHostService.fileEnv:
        final sw = Stopwatch()..start();
        final res = await FileEnvHostHandler(env).handle(call);
        final ms = sw.elapsedMilliseconds;
        if (call.method == 'exec') {
          final rawCmd = '${call.args['command'] ?? ''}';
          final preview = rawCmd.length > 80
              ? '${rawCmd.substring(0, 80)}...'
              : rawCmd;
          AppLog.i(
            'perf',
            'rpc fileEnv.exec ms=$ms ok=${res.isOk} cmd="$preview"',
          );
        } else if (ms >= 50) {
          AppLog.i(
            'perf',
            'rpc slow fileEnv.${call.method} ms=$ms path=${call.args['path']}',
          );
        }
        return res;
      case RuntimeHostService.driveProvider:
        return RuntimeHostResult.failure(
          id: call.id,
          error: const RuntimeError(
            code: 'unsupported',
            message: 'driveProvider is handled by DriveSyncWiring',
          ),
        );
    }
  }

  static const Set<String> _workerBuiltinToolNames = {
    'read',
    'write',
    'edit',
    'bash',
    'grep',
    'glob',
    'find',
    'ls',
    'ask',
    'web_search',
    'web_fetch',
    'shell_job',
    'shell_jobs',
  };

  List<Map<String, Object?>> _hostPluginToolsPayload() => [
    for (final tool in agent.state.tools)
      if (!_workerBuiltinToolNames.contains(tool.name))
        {
          'name': tool.name,
          'description': tool.description,
          'parameters': tool.parameters,
          'tier': tool is AgentTool ? tool.tier.name : ApprovalTier.exec.name,
        },
  ];

  static Map<String, Object?> _runtimeModelMap(Model model) => {
    'id': model.id,
    'api': model.api,
    'provider': model.provider,
    'baseUrl': model.baseUrl,
    'contextWindow': model.contextWindow,
    'maxTokens': model.maxTokens,
  };
}
