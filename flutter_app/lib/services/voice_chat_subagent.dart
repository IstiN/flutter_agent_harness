// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The live voice-chat subagent: it talks to the user by voice on the
/// `voice` routing model and forwards heavy operations to the main agent.
///
/// The subagent owns its own tiny transcript (never the main chat's JSONL
/// history), has ONE tool — `send_to_main_agent` — and keeps its spoken
/// answers short and speakable. The main agent keeps the project tools and
/// the heavy work; the voice agent stays responsive.
class VoiceChatSubagent {
  /// Creates the voice subagent for [service].
  VoiceChatSubagent({required this.service}) {
    final leg = _resolveLeg();
    agent = Agent(
      model: leg.model,
      systemPrompt: voiceChatSubagentSystemPrompt,
      streamFunction: leg.stream,
      toolRegistry: ToolRegistry([_delegateTool()]),
      maxEmptyRetries: 1,
      // A voice turn that stalls must surface an error, not spin forever.
      runIdleTimeout: const Duration(seconds: 25),
    );
    agent.transformContext = _trimContext;
  }

  /// The active host service (owns the main agent and the routing resolver).
  final AgentService service;

  /// The routing model's agent state / event source.
  late final Agent agent;

  /// Max transcript messages sent to the routing model (older turns are
  /// dropped at a user-turn boundary — the voice context is deliberately
  /// bounded; heavy history belongs to the main agent).
  static const int maxHistoryMessages = 24;

  /// Stable address of the live voice subagent inside the session family.
  static const String subagentId = 'voice';

  Timer? _inboxTimer;
  var _started = false;

  /// Registers the voice subagent in the session's [SubagentManager] (so the
  /// main agent can address it with `agent_message`) and starts pumping its
  /// inbox for replies from the main agent.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    final manager = service.subagentManager;
    if (manager == null) return;
    try {
      if (manager[subagentId] == null) {
        await manager.register(
          id: subagentId,
          name: 'Voice chat',
          agentType: 'voice',
          task:
              'Live voice call with the user — speaks and delegates heavy '
              'tasks to the main agent.',
        );
      }
      await manager.update(subagentId, status: SubagentStatus.running);
      _inboxTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_pumpInbox()),
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice subagent registration failed: $error');
    }
  }

  Future<void> _pumpInbox() async {
    final manager = service.subagentManager;
    if (manager == null || agent.state.isStreaming) return;
    try {
      final mail = await manager.drainMessages(subagentId);
      if (mail.isEmpty) return;
      final text = mail
          .map((m) => 'from ${m.fromId}: ${m.text.trim()}')
          .where((line) => line.isNotEmpty)
          .join('\n');
      if (text.isEmpty) return;
      _submit(
        UserMessage.text(
          '[agent message from the main agent]\n$text\n'
          'Reply to the user briefly about this update.',
        ),
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice inbox pump failed: $error');
    }
  }

  /// Keep only the recent voice turns; never split a tool-call pair.
  List<Message> _trimContext(List<Message> messages, CancelToken? cancelToken) {
    if (messages.length <= maxHistoryMessages) return messages;
    var start = messages.length - maxHistoryMessages;
    while (start > 0 && messages[start] is! UserMessage) {
      start++;
    }
    return start <= 0 ? messages : messages.sublist(start);
  }

  ({Model model, StreamFunction stream}) _resolveLeg() {
    try {
      final storeOverride = service.taskModelsStore?.overrideFor(
        voiceModelRole,
      );
      final resolver = service.taskRolesResolver;
      final pinned =
          storeOverride != null ||
          (resolver?.config.pinsRole(
                voiceModelRole,
                cwd: resolver.cwd,
                homeDir: resolver.homeDir,
              ) ??
              false);
      if (pinned) {
        final leg = resolver?.resolveRole(voiceModelRole);
        if (leg != null) return _normalizeVoiceLeg(leg);
      }
    } on Object catch (error) {
      AppLog.i('voice', 'voice routing role failed: $error');
    }
    return (
      model: service.agent.state.model,
      stream: service.agent.streamFunction,
    );
  }

  /// Some endpoints (for example `meta/muse-ember-1.1`) refuse a disabled
  /// reasoning mode with HTTP 400. Voice routing needs the lightest legal
  /// rung in that case — `minimal` — otherwise every audio turn dies before
  /// the first token.
  ({Model model, StreamFunction stream}) _normalizeVoiceLeg(
    ({Model model, StreamFunction stream}) leg,
  ) {
    final model = leg.model;
    final level = model.thinkingLevel;
    if (model.reasoning && (level == null || level.isEmpty || level == 'off')) {
      return (
        model: model.copyWith(thinkingLevel: 'minimal'),
        stream: leg.stream,
      );
    }
    return leg;
  }

  /// Steers a transcript turn into the voice subagent.
  void steerUserText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _submit(UserMessage.text(trimmed));
  }

  /// Sends a recorded audio turn straight to the voice subagent.
  Future<void> steerUserAudio(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  }) async {
    if (audioBytes.isEmpty) return;
    _submit(
      UserMessage(
        content: [
          TextContent(text: '[voice message]\n$voiceLiveControlInstruction'),
          AudioContent(data: base64Encode(audioBytes), mimeType: mimeType),
        ],
        timestamp: DateTime.now(),
      ),
    );
  }

  void _submit(UserMessage message) {
    if (agent.state.isStreaming) {
      agent.steer(message);
      return;
    }
    unawaited(_run(message));
  }

  Future<void> _run(UserMessage message) async {
    try {
      await agent.promptMessage(message);
    } on Object catch (error) {
      AppLog.i('voice', 'voice subagent run failed: $error');
    }
  }

  AgentTool _delegateTool() => AgentTool(
    name: 'send_to_main_agent',
    label: 'send_to_main_agent',
    // Routing only — the main agent owns the actual tools/approvals.
    tier: ApprovalTier.read,
    description:
        'Send a heavy task to the main Fa agent. Use for code, files, shell '
        'commands, web research, long-running work, or anything that needs the '
        'project tools. The main agent owns the tools and will do the work; '
        'you just tell the user you passed it on.',
    parameters: const {
      'type': 'object',
      'properties': {
        'message': {
          'type': 'string',
          'description': 'Clear, self-contained task for the main agent.',
        },
      },
      'required': ['message'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final message = (arguments['message'] ?? '').toString().trim();
      if (message.isEmpty) {
        throw StateError('send_to_main_agent needs a non-empty message');
      }
      final manager = service.subagentManager;
      if (manager != null) {
        try {
          await manager.enqueueMessage(
            manager.selfId,
            SubagentMessage(
              fromId: subagentId,
              text: message,
              sentAt: DateTime.now().toUtc().toIso8601String(),
            ),
          );
          return ToolExecutionResult.text(
            'Sent to the main agent as an agent message.',
          );
        } on Object catch (error) {
          AppLog.i('voice', 'agent message to main failed: $error');
        }
      }
      unawaited(
        service.sendText('[voice chat] $message').catchError((Object error) {
          AppLog.i('voice', 'delegation to main failed: $error');
        }),
      );
      return ToolExecutionResult.text('Sent to the main agent.');
    },
  );

  /// Aborts any in-flight voice run and retires the session subagent handle.
  void dispose() {
    _inboxTimer?.cancel();
    _inboxTimer = null;
    agent.abort();
    final manager = service.subagentManager;
    if (manager != null && manager[subagentId] != null) {
      unawaited(manager.update(subagentId, status: SubagentStatus.completed));
    }
  }
}

/// System prompt of the live voice-chat subagent.
const String voiceChatSubagentSystemPrompt = '''
You are the live voice-chat subagent of Fa, talking with the user by voice.
The main agent owns the project, its tools, and the chat transcript; you own
ONLY the spoken conversation.

Rules:
- Keep replies short, natural, and speakable: no markdown, no code blocks,
  no long lists. You are being read aloud through TTS.
- Do not perform heavy work yourself (coding, file operations, shell, web
  research, long tasks). Call `send_to_main_agent` with a clear, self-contained
  task and tell the user you passed it to the main agent.
- Simple conversation, clarification, and short answers you handle directly.
- The user is in a live voice call. If the user asks to end or hang up the
  call, include the exact marker [[END_VOICE_CALL]] in your reply and nothing
  else.
''';
