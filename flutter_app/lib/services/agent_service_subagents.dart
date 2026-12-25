// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/foundation.dart';
import 'package:fa/apps/dynamic_messages.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_service.dart';

/// Result of opening/recalling the voice child session.
typedef OpenedVoiceChildSession = ({Session session, bool recalled});

typedef StringStringPair = (String, String);

/// Subagent observe/send surface of [AgentService] (the settings
/// Agents section) plus the dynamic-messages host factory and the
/// widget secret-request backend (issue #102). The private managers
/// stay on the class; static helpers are qualified with
/// [AgentService] (extensions resolve unqualified statics of the
/// extended type only via the class name).
extension AgentServiceSubagents on AgentService {
  /// The session's retained-subagent registry (null before the agent is
  /// built). The settings Agents section renders the live tree from it.
  SubagentManager? get subagentManager => subagentManagerValue;

  /// Test-only injection: the lightweight constructor (pre-built agent)
  /// never builds the messaging fabric, so widget tests that exercise
  /// subagent surfaces (badge, task list) install a bare manager here.
  @visibleForTesting
  set subagentManager(SubagentManager? manager) =>
      subagentManagerValue = manager;

  /// Creates the persisted child session for ONE voice call (1 session per
  /// voice session): its own subagent JSONL hanging off the parent, using
  /// the host's child-session factory when wired (same path a task child
  /// takes) and the repo directly in lightweight/test services. Returns
  /// null when the host cannot create sessions.
  Future<Session?> createVoiceChildSession({required String modelId}) async {
    final manager = subagentManagerValue;
    final parentId = manager?.parentSessionId ?? sessionId ?? 'main';
    final childId = 'voice-${DateTime.now().microsecondsSinceEpoch}';
    try {
      return await repo.create(
        JsonlSessionCreateOptions(
          cwd: env.sessionCwd,
          metadata: {
            'agent': 'subagent',
            'id': childId,
            'parent': parentId,
            'model': modelId,
            'name': 'Voice call',
          },
        ),
      );
    } on Object {
      return null;
    }
  }

  /// Opens the main session's most recent persisted voice-call child
  /// session when one exists (recall across calls), otherwise creates a
  /// fresh one. The returned `recalled` flag tells the caller whether the
  /// session already carries history to restore into the live voice agent.
  Future<OpenedVoiceChildSession?> openOrCreateVoiceChildSession({
    required String modelId,
  }) async {
    final manager = subagentManagerValue;
    final parentId = manager?.parentSessionId ?? sessionId ?? 'main';
    try {
      final sessions = await repo.list();
      final candidates = sessions.where((metadata) {
        final meta = metadata.metadata;
        if (meta == null) return false;
        if (meta['agent'] != 'subagent' || meta['name'] != 'Voice call') {
          return false;
        }
        if (meta['parent'] != parentId) return false;
        final cwd = metadata.cwd.trim().replaceAll(RegExp(r'[\\/]+$'), '');
        final wanted = env.sessionCwd.trim().replaceAll(RegExp(r'[\\/]+$'), '');
        return cwd == wanted;
      }).toList();
      if (candidates.isNotEmpty) {
        candidates.sort((a, b) {
          final at = a.lastUpdatedAt ?? a.createdAt;
          final bt = b.lastUpdatedAt ?? b.createdAt;
          return bt.compareTo(at);
        });
        final existing = await repo.open(candidates.first);
        debugPrint(
          '[voice] recall previous call id=${candidates.first.id} '
          'created='
          '${candidates.first.createdAt.toIso8601String()}',
        );
        return (session: existing, recalled: true);
      }
    } on Object catch (error) {
      debugPrint('[voice] recall lookup failed: $error');
    }
    final created = await createVoiceChildSession(modelId: modelId);
    if (created == null) return null;
    return (session: created, recalled: false);
  }

  /// Reads the last [tail] messages of subagent [id]'s session as
  /// `(role, text)` pairs (settings Agents section → observe). Empty when
  /// the child session is unavailable or the id is unknown.
  Future<List<StringStringPair>> observeSubagent(
    String id, {
    int tail = 20,
  }) async {
    final handle = subagentManagerValue?[id];
    if (handle == null) return const [];
    try {
      return await _observeSubagentSessionTail(handle, tail);
    } on Object {
      return const [];
    }
  }

  /// The try-body of [observeSubagent]: verify the child session file
  /// still exists, open it, and return its tail pairs. Throws on any
  /// backend failure — the caller degrades to empty.
  Future<List<StringStringPair>> _observeSubagentSessionTail(
    SubagentHandle handle,
    int tail,
  ) async {
    final exists = await env.fileInfo(handle.sessionId);
    if (exists.valueOrNull == null) return const [];
    final session = await repo.open(subagentSessionMetadata(handle));
    return AgentService.tailMessagePairs(
      await session.buildContextMessages(),
      tail,
    );
  }

  /// Sends a follow-up message to subagent [id] (settings Agents section →
  /// send): appends to the child session and marks it resumed. Falls back to
  /// the sibling pending-queue when the session is unavailable.
  Future<void> sendToSubagent(String id, String message) async {
    final handle = subagentManagerValue?[id];
    if (handle == null) {
      throw StateError('no subagent "$id"');
    }
    AgentService.ensureSendableSubagent(handle, id);
    try {
      final session = await repo.open(subagentSessionMetadata(handle));
      await session.appendMessage(UserMessage.text(message));
    } on Object {
      // Fall back to the sibling pending queue when the session is gone.
      await subagentManagerValue!.enqueueMessage(
        id,
        SubagentMessage(
          fromId: 'parent',
          text: message,
          sentAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
      return;
    }
    await subagentManagerValue!.update(id, status: SubagentStatus.running);
  }

  /// The child-transcript metadata both observe and send open the session
  /// with (epoch creation time; the path IS the session id).
  /// Internal: shared across the agent_service facade files.
  SessionMetadata subagentSessionMetadata(SubagentHandle handle) {
    return SessionMetadata(
      id: handle.sessionId,
      createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      cwd: env.sessionCwd,
      path: handle.sessionId,
    );
  }

  /// Internal: shared across the agent_service facade files.
  DynamicMessagesService buildDynamicMessages() => DynamicMessagesService(
    env: env,
    sendText: sendText,
    sessionIdOf: () => sessionId,
    sessionFileOf: () => sessionFile,
    mediaGatewayOf: () => mediaGatewayValue,
    videoReaderOf: () => videoReaderValue,
    hostSecretsOf: hostSecrets,
    llmHandlerOf: () => completeOnce,
    asrTranscriberOf: resolveAsrTranscriber,
    resolveHostSecretDefault: _requestSecretForWidget,
  );

  /// The `jsr.fa.keys.request` backend for widget engines without a tile-
  /// supplied requester: the same secret sheet the `request_secret` tool
  /// drives, with grants routed through the session's persist+activate
  /// flow (JsAppView parity).
  Future<RequestSecretResult?> _requestSecretForWidget(
    String name,
    String reason,
  ) async {
    final result = await secretRequestHandler?.call(name, reason);
    if (result == null) return null;
    return acceptSecretGrant(result);
  }
}
