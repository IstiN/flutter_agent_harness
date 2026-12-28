import 'dart:async';

import 'package:fa_ui/fa_ui.dart' show FaChatMessage;
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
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
    if (!_canStartBackgroundRuntime()) return false;

    final startSw = Stopwatch()..start();
    final isWebMemory = kIsWeb || env is MemoryExecutionEnv;
    final config = _backgroundRuntimeStartConfig();
    final client = await startBackgroundAgentRuntime(
      config: config,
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
          'pluginTools=${(config['pluginTools'] as List?)?.length ?? 0}',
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

  bool _canStartBackgroundRuntime() {
    if (!backgroundAgentRuntimeAvailable) return false;
    return !_onDeviceProviderKinds.contains(providerKindValue);
  }

  Map<String, Object?> _backgroundRuntimeStartConfig() {
    final isWebMemory = kIsWeb || env is MemoryExecutionEnv;
    final sandboxRoot = isWebMemory ? null : env.cwd;
    final hostTools = _hostPluginToolsPayload();
    return {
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
      'model': _runtimeModelMap(agent.state.model),
    };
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
      final promptResult = await _dispatchBackgroundTurn(
        client,
        text,
        sessionId: sessionId,
        steer: steer,
      );
      final persistedAdded = await _persistMainBackgroundTurn(
        sessionId,
        promptResult,
      );
      AppLog.i(
        'agent-comm',
        'bg-turn done session=$target steer=$steer '
            'ms=${sw.elapsedMilliseconds} items=${client.view.items.length} '
            'persisted=$persistedAdded',
      );
    } on Object catch (error) {
      _reportBackgroundTurnError(client, target, sw, error);
    } finally {
      _finishBackgroundTurn(client, sessionId);
    }
  }

  Future<int> _persistMainBackgroundTurn(
    String? sessionId,
    Map<String, Object?>? promptResult,
  ) async {
    if (sessionId != null || promptResult == null) return 0;
    return _persistBackgroundTurnMessages(promptResult);
  }

  Future<Map<String, Object?>?> _dispatchBackgroundTurn(
    AgentRuntimeClient client,
    String text, {
    required String? sessionId,
    required bool steer,
  }) async {
    if (sessionId != null) return client.prompt(text, sessionId: sessionId);
    if (steer) {
      await client.steer(text);
      return null;
    }
    isStreaming = true;
    return client.prompt(text);
  }

  void _reportBackgroundTurnError(
    AgentRuntimeClient client,
    String target,
    Stopwatch sw,
    Object error,
  ) {
    AppLog.i(
      'agent-comm',
      'bg-turn error session=$target ms=${sw.elapsedMilliseconds} err=$error',
    );
    if (backgroundAgentRuntime == client) {
      this.error = 'Background agent failed: $error';
      notifyListeners();
    }
  }

  void _finishBackgroundTurn(AgentRuntimeClient client, String? sessionId) {
    if (backgroundAgentRuntime != client || sessionId != null) return;
    _stopBackgroundStreaming(client);
  }

  void _stopBackgroundStreaming(AgentRuntimeClient client) {
    if (client.view.running) return;
    isStreaming = false;
    notifyListeners();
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
    final added = _decodeBackgroundMessages(promptResult['newMessages']);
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

  List<Message> _decodeBackgroundMessages(Object? raw) {
    if (raw is! List) return const [];
    return raw
        .whereType<Map>()
        .map(_decodeBackgroundMessage)
        .whereType<Message>()
        .toList();
  }

  Message? _decodeBackgroundMessage(Map entry) {
    try {
      return messageFromJson(entry.cast<String, dynamic>());
    } on FormatException catch (error) {
      AppLog.i('agent-comm', 'bg-turn decode message skipped: $error');
      return null;
    }
  }

  Future<String?> runVoiceTurnInBackgroundRuntime(String text) async {
    final client = backgroundAgentRuntime;
    if (client == null) return null;
    final result = await client.prompt(text, sessionId: 'voice');
    final rawView = result['view'];
    if (rawView is! Map) return null;
    final view = AgentViewModel.fromMap(rawView.cast<String, Object?>());
    return view.items.reversed
        .where((item) => item.role == AgentViewRole.assistant)
        .firstOrNull
        ?.text;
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

  /// Exposes host RPC handling to unit tests.
  @visibleForTesting
  Future<RuntimeHostResult> handleBackgroundHostCallForTest(
    RuntimeHostCall call,
  ) => _handleBackgroundHostCall(call);

  Future<RuntimeHostResult> _handleBackgroundHostCall(
    RuntimeHostCall call,
  ) async {
    final handlers =
        <
          RuntimeHostService,
          FutureOr<RuntimeHostResult> Function(RuntimeHostCall)
        >{
          RuntimeHostService.token: (call) => RuntimeHostResult.ok(
            id: call.id,
            result: {'token': activeApiKey},
          ),
          RuntimeHostService.interaction: _handleBackgroundInteraction,
          RuntimeHostService.pluginTool: _handleBackgroundPluginTool,
          RuntimeHostService.fileEnv: _handleBackgroundFileEnv,
          RuntimeHostService.driveProvider: (call) => RuntimeHostResult.failure(
            id: call.id,
            error: const RuntimeError(
              code: 'unsupported',
              message: 'driveProvider is handled by DriveSyncWiring',
            ),
          ),
        };
    return handlers[call.service]!(call);
  }

  Future<RuntimeHostResult> _handleBackgroundInteraction(
    RuntimeHostCall call,
  ) async {
    if (call.method != hostApprovalMethod) {
      return RuntimeHostResult.ok(id: call.id, result: {'deferred': true});
    }
    return _handleBackgroundApproval(call);
  }

  Future<RuntimeHostResult> _handleBackgroundApproval(
    RuntimeHostCall call,
  ) async {
    final toolName = '${call.args['toolName'] ?? call.args['title'] ?? 'tool'}';
    final tierName = call.args['tier'] as String? ?? 'exec';
    if (approval.mode == ApprovalMode.yolo) {
      return _autoApproveBackgroundCall(call, toolName, tierName);
    }
    if (approval.prompt == null) {
      return _denyBackgroundApproval(call, toolName, tierName);
    }
    return _promptBackgroundApproval(call, toolName, tierName);
  }

  RuntimeHostResult _denyBackgroundApproval(
    RuntimeHostCall call,
    String toolName,
    String tierName,
  ) {
    AppLog.i(
      'agent-comm',
      'approval denied(no-prompt) tool=$toolName tier=$tierName mode=${approval.mode.name}',
    );
    return RuntimeHostResult.ok(
      id: call.id,
      result: {'approved': false, 'decision': 'deny'},
    );
  }

  RuntimeHostResult _autoApproveBackgroundCall(
    RuntimeHostCall call,
    String toolName,
    String tierName,
  ) {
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

  Future<RuntimeHostResult> _promptBackgroundApproval(
    RuntimeHostCall call,
    String toolName,
    String tierName,
  ) async {
    final tier = ApprovalTier.values.firstWhere(
      (t) => t.name == tierName,
      orElse: () => ApprovalTier.exec,
    );
    final beforeMode = approval.mode;
    final sw = Stopwatch()..start();
    final decision = await approval.prompt!(
      ApprovalRequest(
        toolName: toolName,
        tier: tier,
        arguments: _backgroundCallMap(call.args['arguments']),
        reason: '${call.args['reason'] ?? call.args['body'] ?? ''}',
      ),
    );
    _syncBackgroundApproval(toolName, decision, beforeMode);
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

  void _syncBackgroundApproval(
    String toolName,
    ApprovalDecision decision,
    ApprovalMode beforeMode,
  ) {
    if (decision == ApprovalDecision.approveAlways) {
      approval.allowAlways(toolName);
      unawaited(syncBackgroundRuntimeConfig());
      return;
    }
    if (approval.mode != beforeMode) {
      unawaited(syncBackgroundRuntimeConfig());
    }
  }

  Future<RuntimeHostResult> _handleBackgroundPluginTool(
    RuntimeHostCall call,
  ) async {
    final sw = Stopwatch()..start();
    final name = '${call.args['tool'] ?? ''}';
    final args = _backgroundCallMap(call.args['args']);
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
    _logBackgroundPluginTool(name, args, text, sw, resynced: resynced);
    return RuntimeHostResult.ok(id: call.id, result: {'text': text});
  }

  void _logBackgroundPluginTool(
    String name,
    Map<String, dynamic> args,
    String text,
    Stopwatch sw, {
    required bool resynced,
  }) {
    final compactText = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final preview = _backgroundPreview(compactText, 120, '…');
    final detail = _backgroundToolDetail(name, args, preview);
    AppLog.i(
      'agent-comm',
      'host-tool $name$detail ok=${!compactText.startsWith('error:')} '
          'ms=${sw.elapsedMilliseconds} resynced=$resynced',
    );
  }

  String _backgroundToolDetail(
    String name,
    Map<String, dynamic> args,
    String preview,
  ) {
    if (name == 'agent_message') {
      final chars = (args['message']?.toString() ?? '').length;
      return ' to=${args['to']} msgChars=$chars result="$preview"';
    }
    if (name == 'others') return ' tool_name=${args['tool_name']}';
    return '';
  }

  Future<RuntimeHostResult> _handleBackgroundFileEnv(
    RuntimeHostCall call,
  ) async {
    final sw = Stopwatch()..start();
    final res = await FileEnvHostHandler(env).handle(call);
    final ms = sw.elapsedMilliseconds;
    if (call.method == 'exec') {
      final rawCmd = '${call.args['command'] ?? ''}';
      final preview = _backgroundPreview(rawCmd, 80, '...');
      AppLog.i('perf', 'rpc fileEnv.exec ms=$ms ok=${res.isOk} cmd="$preview"');
      return res;
    }
    if (ms >= 50) {
      AppLog.i(
        'perf',
        'rpc slow fileEnv.${call.method} ms=$ms path=${call.args['path']}',
      );
    }
    return res;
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

const Set<String> _onDeviceProviderKinds = {'webllm', 'transformers_js'};

Map<String, dynamic> _backgroundCallMap(Object? value) =>
    value is Map ? value.cast<String, dynamic>() : <String, dynamic>{};

String _backgroundPreview(String text, int limit, String suffix) =>
    text.length > limit ? '${text.substring(0, limit)}$suffix' : text;
