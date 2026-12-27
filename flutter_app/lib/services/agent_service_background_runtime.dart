import 'dart:async';

import 'package:fa_ui/fa_ui.dart' show FaChatMessage;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_background_runtime.dart';
import 'agent_service.dart';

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

    final model = agent.state.model;
    final sandboxRoot = env is MemoryExecutionEnv ? null : env.cwd;
    final client = await startBackgroundAgentRuntime(
      config: {
        'unified': true,
        'coalesceMs': 32,
        'persistSessions': true,
        'approvalMode': approval.mode.name,
        'systemPrompt': agent.state.systemPrompt,
        'includeEcho': false,
        if (sandboxRoot != null && sandboxRoot.isNotEmpty)
          'sandboxRoot': sandboxRoot,
        'model': _runtimeModelMap(model),
      },
      hostHandler: _handleBackgroundHostCall,
    );
    if (client == null) return false;
    backgroundAgentRuntime = client;
    await syncBackgroundRuntimeConfig();
    client.views.listen((view) {
      preparedAgentView = view;
      applyPreparedAgentView(view);
    });
    return true;
  }

  /// Propagates provider/model/key/systemPrompt/approvalMode changes to the
  /// running background runtime (called on boot and on [reconfigure]).
  Future<void> syncBackgroundRuntimeConfig() async {
    final client = backgroundAgentRuntime;
    if (client == null) return;
    final kind = providerKindValue;
    if (kind == 'webllm' || kind == 'transformers_js') return;
    final model = agent.state.model;
    await client.configure({
      'providerKind': kind,
      'apiKey': activeApiKey,
      'systemPrompt': agent.state.systemPrompt,
      'approvalMode': approval.mode.name,
      'model': _runtimeModelMap(model),
    });
  }

  /// Disposes the background runtime when [AgentService] shuts down.
  Future<void> disposeBackgroundRuntime() async {
    final client = backgroundAgentRuntime;
    backgroundAgentRuntime = null;
    if (client != null) {
      await client.close();
    }
  }

  Future<void> sendThroughBackgroundRuntime(
    AgentRuntimeClient client,
    String text, {
    String? sessionId,
  }) async {
    try {
      if (isStreaming && sessionId == null) {
        await client.steer(text);
      } else {
        if (sessionId == null) isStreaming = true;
        await client.prompt(text, sessionId: sessionId);
      }
    } on Object catch (error) {
      this.error = 'Background agent failed: $error';
      notifyListeners();
    } finally {
      if (sessionId == null && !client.view.running) isStreaming = false;
    }
  }

  /// Runs a voice subagent turn inside the shared background runtime under a
  /// dedicated `voice` session so voice turns, main agent turns, and Drive
  /// sync never touch or block the Flutter UI thread.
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
          final prompt = approval.prompt;
          if (prompt == null) {
            return RuntimeHostResult.ok(
              id: call.id,
              result: {'approved': false, 'decision': 'deny'},
            );
          }
          final tierName = call.args['tier'] as String?;
          final tier = ApprovalTier.values.firstWhere(
            (t) => t.name == tierName,
            orElse: () => ApprovalTier.exec,
          );
          final decision = await prompt(
            ApprovalRequest(
              toolName: '${call.args['toolName'] ?? call.args['title'] ?? 'tool'}',
              tier: tier,
              arguments: call.args['arguments'] is Map
                  ? (call.args['arguments']! as Map).cast<String, dynamic>()
                  : const <String, dynamic>{},
              reason: '${call.args['reason'] ?? call.args['body'] ?? ''}',
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: {
              'approved': decision != ApprovalDecision.deny,
              'decision': decision.name,
            },
          );
        }
        return RuntimeHostResult.ok(
          id: call.id,
          result: {'deferred': true},
        );
      case RuntimeHostService.pluginTool:
        final name = '${call.args['tool'] ?? ''}';
        final args = call.args['args'] is Map
            ? (call.args['args']! as Map).cast<String, dynamic>()
            : <String, dynamic>{};
        final result = await agent.toolExecutor(
          ToolCall(id: 'host-${call.id}', name: name, arguments: args),
          null,
          null,
        );
        final text = result.content
            .whereType<TextContent>()
            .map((b) => b.text)
            .join('\n');
        return RuntimeHostResult.ok(id: call.id, result: {'text': text});
      case RuntimeHostService.fileEnv:
        if (call.method == 'exec') {
          final cmd = '${call.args['command'] ?? ''}';
          final res = await env.exec(cmd);
          return switch (res) {
            Ok(:final value) => RuntimeHostResult.ok(
              id: call.id,
              result: {
                'exitCode': value.exitCode,
                'stdout': value.stdout,
                'stderr': value.stderr,
              },
            ),
            Err(:final error) => RuntimeHostResult.failure(
              id: call.id,
              error: RuntimeError(code: 'exec', message: '$error'),
            ),
          };
        }
        return RuntimeHostResult.failure(
          id: call.id,
          error: const RuntimeError(
            code: 'unsupported',
            message: 'unsupported fileEnv method',
          ),
        );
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

  static Map<String, Object?> _runtimeModelMap(Model model) => {
    'id': model.id,
    'api': model.api,
    'provider': model.provider,
    'baseUrl': model.baseUrl,
    'contextWindow': model.contextWindow,
    'maxTokens': model.maxTokens,
  };
}
