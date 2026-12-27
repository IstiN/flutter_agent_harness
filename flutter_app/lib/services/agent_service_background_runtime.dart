import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_background_runtime.dart';
import 'package:fa_ui/fa_ui.dart' show FaChatMessage;

import 'agent_service.dart';

/// Phase 3 projection client: the background runtime prepares the
/// transcript view model; this extension only copies prepared rows into
/// the existing [FaChatMessage] list the widgets already render.
extension AgentServiceBackgroundRuntime on AgentService {
  /// Starts the background runtime when [AgentService.backgroundAgentRuntimeEnabled]
  /// is set. Falls back to inline (null client) when the worker fails.
  Future<bool> startBackgroundAgentRuntimeIfEnabled() async {
    if (!AgentService.backgroundAgentRuntimeEnabled) return false;
    if (backgroundAgentRuntime != null) return true;
    if (!backgroundAgentRuntimeAvailable) return false;
    final model = agent.state.model;
    final client = await startBackgroundAgentRuntime(
      config: {
        'coalesceMs': 32,
        'model': {
          'id': model.id,
          'api': model.api,
          'provider': model.provider,
          'baseUrl': model.baseUrl,
          'contextWindow': model.contextWindow,
          'maxTokens': model.maxTokens,
        },
      },
    );
    if (client == null) return false;
    backgroundAgentRuntime = client;
    final kind = providerKindValue;
    if (kind != 'webllm' && kind != 'transformers_js') {
      await client.configure({
        'providerKind': kind,
        'apiKey': activeApiKey,
        'model': {
          'id': model.id,
          'api': model.api,
          'provider': model.provider,
          'baseUrl': model.baseUrl,
          'contextWindow': model.contextWindow,
          'maxTokens': model.maxTokens,
        },
      });
    }
    client.views.listen((view) {
      preparedAgentView = view;
      applyPreparedAgentView(view);
    });
    return true;
  }

  Future<void> sendThroughBackgroundRuntime(
    AgentRuntimeClient client,
    String text,
  ) async {
    try {
      if (isStreaming) {
        await client.steer(text);
      } else {
        isStreaming = true;
        await client.prompt(text);
      }
    } on Object catch (error) {
      this.error = 'Background agent failed: $error';
      notifyListeners();
    } finally {
      if (!client.view.running) isStreaming = false;
    }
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
}
