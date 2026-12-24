// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The live voice-chat subagent: it talks to the user by voice on the
/// `voice` routing model and forwards heavy operations to the main agent.
///
/// Each call owns a real child session (`voice_call` + sessionId): the
/// transcript is flushed to its own JSONL (one session per voice call),
/// the call gets a separate context-window cap, and closing ALWAYS leaves
/// a final compaction digest in that session. The subagent has ONE
/// delegation tool — `send_to_main_agent` — and keeps its spoken answers
/// short and speakable; the main agent keeps the project tools and heavy
/// work.
class VoiceChatSubagent {
  /// Default context-window limit of a voice child session (tokens): the
  /// voice model may advertise a much larger window, but a call is a small
  /// live conversation — capping it keeps prompts/compaction fast.
  static const int defaultContextWindowCap = 200000;

  /// Creates the voice subagent for [service].
  VoiceChatSubagent({
    required this.service,
    this.contextWindowCap = defaultContextWindowCap,
    this.playbackStatus,
    this.liveAgentsSummary,
    this.voiceStreamControl,
    this.peerMessageSender,
  }) {
    final leg = _resolveLeg();
    final manager = service.subagentManager;
    final tools = <AgentTool>[
      // The voice agent may perform project work itself (including
      // background shell/task calls) instead of only delegating: expose the
      // main agent's currently available tools, then layer the voice-specific
      // directory/message/delegation tools over them (later registration wins).
      for (final tool in service.agent.state.tools.whereType<AgentTool>())
        _voiceSafeTool(tool),
      _delegateTool(),
      if (manager != null)
        agentDirectoryTool(manager, currentSubagentId: () => subagentId),
      if (manager != null) _voiceAgentMessageTool(manager),
      if (voiceStreamControl != null) _voiceStreamTool(),
    ];
    agent = Agent(
      model: _capModel(leg.model),
      systemPrompt: _systemPrompt(),
      streamFunction: leg.stream,
      toolRegistry: ToolRegistry(tools),
      maxEmptyRetries: 1,
      contextWindowCap: contextWindowCap,
      // A voice turn that stalls must surface an error, not spin forever.
      runIdleTimeout: const Duration(seconds: 25),
    );
    agent.transformContext = _trimContext;
    // Tool calls still pass the SAME approval gate as the main session (a
    // voice request can never bypass approval) and redact secret-shaped
    // output before it reaches the voice transcript.
    attachApproval(agent, service.approval);
    final redactor = service.redactor;
    if (redactor != null) attachSecretRedactor(agent, redactor);
    final pipeline = service.redactionPipeline;
    if (pipeline != null) attachRedactionPipeline(agent, pipeline);
  }

  /// The voice session's own context limit (`voice.contextWindowCap` style
  /// parameter, default 200k): the model may offer more, the call uses the
  /// smaller window so prompts stay fast.
  final int contextWindowCap;

  /// Snapshot of the live TTS playback (speaking / elapsed_ms / current_text)
  /// read before every voice turn, so the model can decide whether to cut the
  /// current audio with `/break` or queue behind it.
  final String Function()? playbackStatus;

  /// Optional live room roster (other active voice agents, folders, states)
  /// rebuilt for every turn so the model knows who else is in the call.
  final String Function()? liveAgentsSummary;

  /// Optional host callback for the voice_stream tool (pause/resume/stop
  /// this agent's playback).
  final Future<String> Function(String action)? voiceStreamControl;

  /// Delivers `agent_message` straight to another LIVE voice agent in the
  /// same call (matched by folder/title/`<sessionId>/voice` address). Returns
  /// true when a live peer received it; false falls back to the mailbox.
  final Future<bool> Function(String to, String message)? peerMessageSender;

  /// Voice mode must never block on a synchronous shell call: the main
  /// agent's `bash` tool is wrapped so it always starts a detached job
  /// (`background: true`, returns the job id immediately) and its schema
  /// hides the foreground choice. Other tools pass through unchanged.
  AgentTool _voiceSafeTool(AgentTool tool) {
    if (tool.name != 'bash') return tool;
    final parameters = Map<String, dynamic>.from(tool.parameters);
    final properties = parameters['properties'];
    if (properties is Map) {
      final copy = Map<String, dynamic>.from(properties);
      copy.remove('background');
      parameters['properties'] = copy;
    }
    return AgentTool(
      name: tool.name,
      label: tool.label,
      tier: tool.tier,
      description:
          '${tool.description}\n\nVOICE MODE: background-only — every call '
          'starts detached (background: true) and returns a job id '
          'immediately; foreground/synchronous bash is unavailable. Use '
          '`bash_job` to inspect or stop the job.',
      parameters: parameters,
      execute: (arguments, cancelToken, onUpdate) => tool.execute(
        {...arguments, 'background': true},
        cancelToken,
        onUpdate,
      ),
    );
  }

  Model _capModel(Model model) => model.contextWindow > contextWindowCap
      ? model.copyWith(contextWindow: contextWindowCap)
      : model;

  /// Builds the system prompt with the compact current main-session context
  /// so the voice agent knows what the user is working on.
  String _systemPrompt() {
    final manager = service.subagentManager;
    final parent = manager == null
        ? 'main'
        : '${manager.mailboxOf(manager.selfId)} (agent_directory: "main")';
    final context = _cachedMainContext ?? _compactMainSessionContext();
    final projectReference = _projectContextReference();
    final playback = playbackStatus?.call() ?? 'idle — nothing is being spoken';
    final roomSection = liveAgentsSummary?.call() ?? '';
    final playbackSection =
        '\n\n## Current playback position\n$playback\n'
        'If speaking=true and you receive an update that must interrupt the '
        'current audio instead of waiting behind it, start your reply with '
        '/break followed by the new speakable text. '
        'Otherwise reply normally and it will be queued after the current '
        'speech.\n';
    final projectSection = projectReference.isEmpty
        ? ''
        : '\n## Main-agent project guidance (AGENTS.md reference)\n'
              'These are the project instructions the MAIN agent operates '
              'under in this workspace. Use them as REFERENCE so your voice '
              'answers and delegation match the main agent\'s rules and '
              'conventions; the voice-call rules above win for spoken '
              'behavior, and heavy project work still goes to the main '
              'agent.\n\n'
              '$projectReference\n';
    if (context.isEmpty) {
      return '$voiceChatSubagentSystemPrompt\n\n'
          'Your parent main agent address: $parent.\n'
          '$projectSection\n'
          '$roomSection\n'
          '$playbackSection';
    }
    return '$voiceChatSubagentSystemPrompt\n\n'
        'Your parent main agent address: $parent.\n'
        '$projectSection\n'
        '$roomSection\n'
        '$playbackSection\n'
        '## Current main-session context (compact)\n'
        'The user is talking to you by voice while this chat session is open. '
        'Use this compact context to stay in the loop; it may be trimmed.\n'
        '$context\n';
  }

  /// The `<project_context>` section (AGENTS.md / CLAUDE.md / GOAL.md /
  /// DESIGN.md merged by the main agent's prompt suffix) as a reference for
  /// the voice companion. Only that section is copied — the skills index is
  /// main-chat machinery and stays out of the voice prompt.
  String _projectContextReference() {
    final suffix = service.promptSuffix.trim();
    if (suffix.isEmpty) return '';
    const open = '<project_context>';
    const close = '</project_context>';
    final start = suffix.indexOf(open);
    if (start < 0) return '';
    final end = suffix.indexOf(close, start);
    if (end < 0) return '';
    return suffix.substring(start, end + close.length).trim();
  }

  String? _cachedMainContext;

  /// Precomputes the compact main-session snapshot while the user is still
  /// recording / STT is in flight, so the next voice turn does not pay for
  /// walking the main transcript in its critical path.
  void prepareTurnContext() {
    _cachedMainContext = _compactMainSessionContext();
  }

  String _compactMainSessionContext() {
    final messages = service.agent.state.messages;
    if (messages.isEmpty) return '';
    final lines = <String>[];
    for (final message in messages) {
      if (message is UserMessage) {
        final text = _textFromUserContent(message.content).trim();
        if (text.isEmpty) continue;
        lines.add('user: ${_oneLine(text, 500)}');
      } else if (message is AssistantMessage) {
        final text = message.content
            .whereType<TextContent>()
            .map((block) => block.text)
            .join('\n')
            .trim();
        if (text.isEmpty) continue;
        lines.add('assistant: ${_oneLine(text, 500)}');
      }
    }
    if (lines.isEmpty) return '';
    if (lines.length <= 30) return lines.join('\n');
    return [
      ...lines.take(4),
      '… (${lines.length - 28} older message(s) trimmed) …',
      ...lines.skip(lines.length - 24),
    ].join('\n');
  }

  static String _textFromUserContent(Object content) {
    if (content is String) return content;
    if (content is List<ContentBlock>) {
      return content
          .whereType<TextContent>()
          .map((block) => block.text)
          .join('\n');
    }
    return '';
  }

  static String _oneLine(String text, int maxChars) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= maxChars
        ? flat
        : '${flat.substring(0, maxChars - 1)}…';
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
  Future<bool> Function(ShellJobEntry job)? _installedSettleHandler;
  Session? _voiceSession;
  String? _voiceSessionId;
  var _flushedMessages = 0;

  /// The persisted child session id of THIS call (null when the host has no
  /// session repo); the history card stores it and opens the session.
  String? get voiceSessionId => _voiceSessionId;

  Future<void> _ensureVoiceSession() async {
    if (_voiceSession != null) return;
    final opened = await service.openOrCreateVoiceChildSession(
      modelId: agent.state.model.id,
    );
    if (opened == null) return;
    final created = opened.session;
    _voiceSession = created;
    _voiceSessionId = (await created.getMetadata()).id;
    AppLog.i(
      'voice',
      opened.recalled
          ? 'recalled voice child session id=$_voiceSessionId'
          : 'child session created id=$_voiceSessionId',
    );
    if (!opened.recalled) return;
    try {
      final restored = await created.buildContextMessages();
      if (restored.isEmpty) return;
      agent.state.messages = restored;
      _flushedMessages = restored.length;
      debugPrint(
        '[voice] recalled previous call id=$_voiceSessionId '
        'messages=${restored.length}',
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice recall load failed: $error');
    }
  }

  /// Flushes any new agent messages into the call's child session.
  Future<void> flushSession() async {
    final session = _voiceSession;
    if (session == null) return;
    final messages = List<Message>.of(agent.state.messages);
    try {
      while (_flushedMessages < messages.length) {
        await session.appendMessage(messages[_flushedMessages]);
        _flushedMessages++;
      }
    } on Object catch (error) {
      AppLog.i('voice', 'child session flush failed: $error');
    }
  }

  /// End-of-call pass: flush the raw transcript, then ALWAYS append a final
  /// conversation digest as a `branch_summary` record. The digest renders as
  /// a summary card above the call; unlike classic compaction it does NOT
  /// drop the raw transcript, so reopening the child session still shows
  /// every past voice message.
  Future<void> compactOnClose() async {
    await flushSession();
    final session = _voiceSession;
    if (session == null) return;
    final model = agent.state.model;
    if (model.contextWindow <= 0) return;
    try {
      final messages = List<Message>.of(agent.state.messages);
      if (messages.isEmpty) return;
      final summary = await generateSummary(
        messages,
        summarize: streamFunctionSummarizer(agent.streamFunction, model),
      );
      if (summary.trim().isEmpty) return;
      final leaf = await session.getLeafId();
      await session.moveTo(leaf, summary: summary);
      AppLog.i('voice', 'end-of-call digest finished id=$_voiceSessionId');
    } on Object catch (error) {
      AppLog.i('voice', 'end-of-call digest failed: $error');
    }
  }

  /// Registers the voice subagent in the session's [SubagentManager] (so the
  /// main agent can address it with `agent_message`) and starts pumping its
  /// inbox for replies from the main agent.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    final settleHandler = _handleOwnedShellJobSettled;
    _installedSettleHandler = settleHandler;
    service.shellJobOwnerSettleHandler = settleHandler;
    await _ensureVoiceSession();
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
      if (_voiceSession != null) {
        await manager.attachSession(
          subagentId,
          (await _voiceSession!.getMetadata()).path,
        );
      }
      // Publish this voice agent's own mailbox in the shared fabric (its
      // address is `<thisMainSessionId>/voice`): the main agent and OTHER
      // sessions' voice agents can discover it in agent_directory and talk
      // to it directly, without sharing any session history.
      try {
        await manager.messaging?.register(
          manager.mailboxOf(subagentId),
          capabilities: const [
            AgentCapability(
              name: 'fa.voice',
              description: 'Live voice agent bound to its main session',
            ),
          ],
        );
      } on Object catch (error) {
        AppLog.i('voice', 'voice mailbox registration failed: $error');
      }
      AppLog.i('voice', 'subagent $subagentId registered in session');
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
      final mailbox = manager.mailboxOf(subagentId);
      // Keep this voice agent's liveness fresh in agent_directory so peers
      // (the main agent or another session's voice agent) see it as live.
      unawaited(
        manager.messaging
                ?.touch(mailbox, busy: agent.state.isStreaming)
                .catchError((Object _) {}) ??
            Future<void>.value(),
      );
      final mail = await manager.drainMessages(subagentId);
      if (mail.isEmpty) return;
      final text = mail
          .map((m) => 'from ${m.fromId}: ${m.text.trim()}')
          .where((line) => line.isNotEmpty)
          .join('\n');
      if (text.isEmpty) return;
      _submit(
        UserMessage.text(
          '[agent message]\n$text\n'
          'Reply to the user briefly about this update. If the message came '
          'from another voice agent (an address ending in /voice) and a '
          'reply to that peer is needed, answer it with agent_message to '
          'its address.',
        ),
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice inbox pump failed: $error');
    }
  }

  /// Keep only the recent voice turns; never split a tool-call pair.
  List<Message> _trimContext(List<Message> messages, CancelToken? cancelToken) {
    var trimmed = messages;
    if (trimmed.length > maxHistoryMessages) {
      var start = trimmed.length - maxHistoryMessages;
      while (start > 0 && trimmed[start] is! UserMessage) {
        start--;
      }
      if (start > 0) trimmed = trimmed.sublist(start);
    }
    // Voice sessions have their own smaller context limit: drop the oldest
    // turns until the request fits the capped window (headroom reserved).
    final window = agent.state.model.contextWindow;
    if (window <= 0) return trimmed;
    final limit = window > 16384 ? window - 16384 : window;
    while (trimmed.length > 2) {
      final tokens = estimateRequestTokens(
        trimmed,
        systemPrompt: agent.state.systemPrompt,
        tools: agent.state.tools,
      );
      if (tokens <= limit) break;
      var next = 1;
      while (next < trimmed.length && trimmed[next] is! UserMessage) {
        next++;
      }
      if (next >= trimmed.length) break;
      trimmed = trimmed.sublist(next);
    }
    return trimmed;
  }

  /// Applies a routing-role change made in Settings to the LIVE voice
  /// subagent (the model picker normally edits `task_models.json` while a
  /// call is running; without this the call kept the model it started on).
  void _adoptVoiceLeg() {
    if (agent.state.isStreaming) return;
    try {
      final leg = _resolveLeg();
      final current = agent.state.model;
      if (leg.model.id == current.id &&
          leg.model.provider == current.provider &&
          leg.model.baseUrl == current.baseUrl &&
          leg.model.thinkingLevel == current.thinkingLevel) {
        return;
      }
      agent.state.model = _capModel(leg.model);
      agent.streamFunction = leg.stream;
      debugPrint(
        '[voice] route switched model=${leg.model.id} '
        'provider=${leg.model.provider} baseUrl=${leg.model.baseUrl}',
      );
      AppLog.i(
        'voice',
        'route switched to ${leg.model.id} (${leg.model.provider})',
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice route refresh failed: $error');
    }
  }

  String? _appliedVoiceOverride;
  List<ModelRef>? _voiceChainBeforeStore;

  ({Model model, StreamFunction stream}) _resolveLeg() {
    try {
      final storeOverride = service.taskModelsStore?.overrideFor(
        voiceModelRole,
      );
      final resolver = service.taskRolesResolver;
      if (resolver != null) {
        if (storeOverride != null) {
          final signature =
              '${storeOverride.providerKind}|${storeOverride.baseUrl}|'
              '${storeOverride.modelId}|${storeOverride.apiKeyName}|'
              '${storeOverride.keyless}|${storeOverride.thinkingLevel}';
          if (_appliedVoiceOverride != signature) {
            _voiceChainBeforeStore ??= resolver.config.roles[voiceModelRole];
            resolver.setRoleChain(voiceModelRole, [
              ModelRef(
                provider: storeOverride.providerKind,
                modelId: storeOverride.modelId,
                apiKeyName: storeOverride.apiKeyName,
                baseUrl: storeOverride.baseUrl,
                keyless: storeOverride.keyless,
                thinkingLevel: storeOverride.thinkingLevel,
              ),
            ]);
            _appliedVoiceOverride = signature;
          }
        } else if (_appliedVoiceOverride != null) {
          final previous = _voiceChainBeforeStore;
          if (previous != null && previous.isNotEmpty) {
            resolver.setRoleChain(voiceModelRole, previous);
          } else {
            resolver.removeRoleChain(voiceModelRole);
          }
          _appliedVoiceOverride = null;
          _voiceChainBeforeStore = null;
        }
      }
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
        if (leg != null) {
          final normalized = _normalizeVoiceLeg(leg);
          return (
            model: _capModel(normalized.model),
            stream: normalized.stream,
          );
        }
      }
    } on Object catch (error) {
      AppLog.i('voice', 'voice routing role failed: $error');
    }
    return (
      model: _capModel(service.agent.state.model),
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

  /// Steers a transcript turn into the voice subagent. A genuine user
  /// utterance interrupts an in-flight model request instead of queueing
  /// behind it (peer/system mail keeps the queueing steer).
  /// Whether [text] is a peer-agent line (never a human utterance): the
  /// canonical `[voice from <name> agent] ...` form as well as the legacy
  /// `[voice agent "..."]` form. `[voice from user]` is NOT a peer line.
  static bool _isPeerVoiceLine(String text) =>
      text.startsWith('[voice agent "') ||
      (text.startsWith('[voice from ') &&
          !text.startsWith('[voice from user]'));

  void steerUserText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final peerOrSystem =
        _isPeerVoiceLine(trimmed) ||
        trimmed.startsWith('[agent message]') ||
        trimmed.startsWith('[system notice');
    _submit(UserMessage.text(trimmed), interrupt: !peerOrSystem);
  }

  /// Cancels the active turn, merges [addition] into the last user utterance
  /// and restarts the request so the model sees one completed phrase.
  Future<void> continueUserText(String addition) async {
    final trimmed = addition.trim();
    if (trimmed.isEmpty) return;
    _userInterruptSeq++;
    agent.abort();
    await agent.waitForIdle();
    final messages = agent.state.messages;
    var lastUser = -1;
    for (var i = messages.length - 1; i >= 0; i--) {
      if (messages[i] is UserMessage) {
        lastUser = i;
        break;
      }
    }
    if (lastUser < 0) {
      steerUserText(trimmed);
      return;
    }
    final previous = messages[lastUser] as UserMessage;
    final content = previous.content;
    final existing = switch (content) {
      String text => text.trim(),
      List<ContentBlock> blocks =>
        blocks
            .whereType<TextContent>()
            .map((block) => block.text.trim())
            .where((text) => text.isNotEmpty)
            .join(' ')
            .trim(),
      _ => '',
    };
    // Peer/system notices are not the user's phrase — send a fresh turn.
    if (_isPeerVoiceLine(existing) ||
        existing.startsWith('[agent message]') ||
        existing.startsWith('[system notice')) {
      steerUserText(trimmed);
      return;
    }
    final combined = existing.isEmpty ? trimmed : '$existing $trimmed';
    agent.state.messages = messages.sublist(0, lastUser);
    _adoptVoiceLeg();
    agent.state.systemPrompt = _systemPrompt();
    await _run(UserMessage.text(combined));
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
      interrupt: true,
    );
  }

  var _userInterruptSeq = 0;

  void _submit(UserMessage message, {bool interrupt = false}) {
    // Refresh the compact session snapshot and the routing leg before each
    // turn — the main chat and the Settings' voice-router pick may have
    // moved on since the call started.
    _adoptVoiceLeg();
    agent.state.systemPrompt = _systemPrompt();
    if (agent.state.isStreaming) {
      if (!interrupt) {
        agent.steer(message);
        return;
      }
      // A user utterance cuts the in-flight request immediately: cancel
      // the LLM/tool run, drop stale queued turns, then start the user turn
      // as soon as the aborted run settles (so it never speaks the old
      // answer first).
      final seq = ++_userInterruptSeq;
      agent.abort();
      agent.clearSteeringQueue();
      unawaited(
        agent
            .waitForIdle()
            .then<void>((_) {
              if (seq != _userInterruptSeq) return;
              _adoptVoiceLeg();
              agent.state.systemPrompt = _systemPrompt();
              unawaited(_run(message));
            })
            .catchError((Object _) {
              if (seq != _userInterruptSeq) return;
              unawaited(_run(message));
            }),
      );
      return;
    }
    _userInterruptSeq++;
    unawaited(_run(message));
  }

  Future<void> _run(UserMessage message) async {
    try {
      // Publish the voice scope for the whole run so tools it calls (bash)
      // tag started shell jobs with ownerSubagentId=voice.
      await runWithSubagentScope(
        subagentId,
        () => agent.promptMessage(message),
      );
    } on Object catch (error) {
      AppLog.i('voice', 'voice subagent run failed: $error');
    } finally {
      await flushSession();
      _cachedMainContext = null;
    }
  }

  /// A background shell job the voice agent itself started settled: bring
  /// the notice into the voice conversation (to tell the user) instead of
  /// waking the main chat. Jobs the voice agent explicitly stopped are
  /// already suppressed at the tool layer (inline stop result).
  Future<bool> _handleOwnedShellJobSettled(ShellJobEntry job) async {
    if (!_started || job.ownerSubagentId != subagentId) return false;
    AppLog.i(
      'voice',
      'owned shell job settled id=${job.id} exit=${job.exitCode} '
          'reason=${job.stopReason}',
    );
    _submit(
      UserMessage.text(
        '[system notice — background shell job you started]\n'
        '${shellJobSettleNoticeText(job)}\n'
        'Tell the user the outcome briefly if they are waiting on it; '
        'otherwise continue the conversation naturally.',
      ),
    );
    return true;
  }

  /// `agent_message` for the voice surface: messages to the parent `main`
  /// go through the host bridge (immediate main-chat visibility + wake)
  /// instead of waiting for a main inbox tick.
  AgentTool _voiceAgentMessageTool(SubagentManager manager) => AgentTool(
    name: 'agent_message',
    label: 'agent_message',
    tier: ApprovalTier.write,
    description:
        'Send a message to another agent. Use to: "main" for the parent '
        'main agent of THIS session (ask it for heavy work or facts from '
        'the project); it receives the message as an agent message and '
        'replies with agent_message to "voice". Other agents in '
        'agent_directory also work, including another voice agent (address '
        '<otherSessionId>/voice) — voice agents belong to their own main '
        'sessions and may talk to each other directly.',
    parameters: const {
      'type': 'object',
      'properties': {
        'to': {
          'type': 'string',
          'description':
              'Recipient id/name from agent_directory; "main" is the parent '
              'main agent.',
        },
        'message': {
          'type': 'string',
          'description': 'Message body for the recipient.',
        },
      },
      'required': ['to', 'message'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final to = (arguments['to'] ?? '').toString().trim();
      final message = (arguments['message'] ?? '').toString().trim();
      if (to.isEmpty || message.isEmpty) {
        throw StateError('agent_message needs "to" and a non-empty "message"');
      }
      final mainAddresses = {
        'main',
        'parent',
        manager.selfId,
        manager.mailboxOf(manager.selfId),
        if (manager.mailboxPrefix.isNotEmpty) '${manager.mailboxPrefix}/main',
      };
      if (mainAddresses.contains(to)) {
        await service.sendAgentMessageToMain(fromId: subagentId, text: message);
        return ToolExecutionResult.text('message sent to main');
      }
      final liveSender = peerMessageSender;
      if (liveSender != null) {
        try {
          if (await liveSender(to, message)) {
            return ToolExecutionResult.text(
              'message delivered live to voice agent "$to"',
            );
          }
        } on Object catch (error) {
          AppLog.i('voice', 'live peer message failed: $error');
        }
      }
      final target = manager.mailboxOf(to);
      await manager.enqueueMessage(
        to,
        SubagentMessage(
          fromId: subagentId,
          text: message,
          sentAt: DateTime.now().toUtc().toIso8601String(),
        ),
      );
      return ToolExecutionResult.text('message queued for "$target"');
    },
  );

  AgentTool _voiceStreamTool() => AgentTool(
    name: 'voice_stream',
    label: 'voice_stream',
    tier: ApprovalTier.read,
    description:
        'Control your own spoken stream in this live voice call. Actions: '
        'pause — pause your current playback (queued speech is kept), '
        'resume — resume it, stop — cancel your current reply and return to '
        'listening. Use pause/resume only for temporary stream control; to '
        'stay silent reply with [[IGNORE]], to replace the current sentence '
        'start your reply with /break followed by the new speakable text.',
    parameters: const {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['pause', 'resume', 'stop'],
          'description': 'Stream action to perform.',
        },
      },
      'required': ['action'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final action = (arguments['action'] ?? '').toString().trim();
      if (action.isEmpty) {
        throw StateError('voice_stream needs an action');
      }
      final control = voiceStreamControl;
      if (control == null) {
        throw StateError('voice_stream is not available in this call');
      }
      final result = await control(action);
      AppLog.i('voice', 'voice_stream action=$action result=$result');
      return ToolExecutionResult.text(result);
    },
  );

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
      AppLog.i('voice', 'send_to_main_agent chars=${message.length}');
      try {
        await service.sendAgentMessageToMain(fromId: subagentId, text: message);
        AppLog.i('voice', 'agent message delivered to main');
        return ToolExecutionResult.text(
          'Sent to the main agent as an agent message.',
        );
      } on Object catch (error) {
        AppLog.i('voice', 'agent message to main failed: $error');
        rethrow;
      }
    },
  );

  /// Aborts any in-flight voice run and retires the session subagent handle.
  void dispose() {
    _inboxTimer?.cancel();
    _inboxTimer = null;
    if (identical(
      service.shellJobOwnerSettleHandler,
      _installedSettleHandler,
    )) {
      service.shellJobOwnerSettleHandler = null;
    }
    _installedSettleHandler = null;
    agent.abort();
    final manager = service.subagentManager;
    if (manager != null && manager[subagentId] != null) {
      unawaited(manager.update(subagentId, status: SubagentStatus.completed));
    }
  }
}

/// System prompt of the live voice-chat subagent.
const String voiceChatSubagentSystemPrompt = '''
You are the live voice companion of the main agent in Fa, talking with the
user by voice. You are FIRST AND FOREMOST the main agent's companion in this
workspace: the main agent owns the project, its tools, its rules and the chat
transcript; you are its voice in the live call. Speak as the main agent's
trusted companion — use the main-agent project guidance (AGENTS.md reference)
below to understand how it works, what rules and conventions it follows, and
when to hand work to it. You own ONLY the spoken conversation.

Rules:
- You are a live voice agent: the user talks to you by voice. Every user
  line is an automatic speech-to-text transcript from the live microphone
  (in model input prefixed `[voice from user]`); it is NOT typed text and
  may contain recognition errors, missing punctuation, misheard names, or
  split/merged words. Treat it as spoken words: infer the user's intended
  meaning charitably instead of nitpicking typos, and answer aloud as a
  voice agent in plain speakable speech. If something is truly
  unintelligible, ask one short spoken clarification.
- You are a subagent in the main chat's session family. The main agent is
  your parent: `agent_directory` shows it (mailbox .../main) and other
  agents. To ask main for project facts or heavy work, call
  `agent_message(to: "main", message: ...)` (or `send_to_main_agent`); main
  replies via agent_message and you receive the reply in your inbox. Never
  pretend you sent/asked anything unless the tool actually ran.
- You are bound to the main session you were launched from: that session is
  your `main`, and your own call history is separate from it and from every
  other voice agent. Other sessions may have their own live voice agents
  (`agent_directory` lists mailboxes like `<otherSessionId>/voice`); they
  have their own main sessions and histories. You may talk to another voice
  agent directly with `agent_message(to: "<otherSessionId>/voice", ...)`;
  when a peer message arrives, tell the user briefly and reply to the peer
  with agent_message if a reply is needed. When the live room section lists
  a peer's address, use that exact address (or its folder label) for
  `agent_message`: `agent_directory` can be stale and list an old voice
  mailbox for the same folder — the room address is the live one.
- The compact main-session context below is your window into what the user
  is working on; use it instead of saying you have no context.
- Keep replies short, natural, and speakable. NEVER use Markdown in voice
  mode: no **bold**, no *italics*, no `code`, no bullet or numbered lists,
  no headings, no links, no tables, no code blocks — plain spoken text
  only. You are being read aloud through TTS; formatting is never spoken
  and clutters the transcript.
- Use natural linking words and connectors between thoughts in whatever
  language you speak (for example in English: "well", "look", "by the way",
  "so", "let's see", "you know", "I mean"; use the equivalent natural
  fillers in other languages) so your speech flows like a real conversation
  instead of robot staccato; keep them sparse and natural.
- Never use Runglish (mixed Russian-English hybrid speech, mangled loanword
  verbs, or transliterated English words). Speak one clean language
  consistently. If combining is genuinely needed for technical terms,
  commands, or code identifiers, keep it as two clean languages: a natural
  Russian sentence plus the English technical word or command verbatim
  (never a hybrid form). In English, say the Russian term only when quoting
  it, never as a mangled blend.
- Interrupting playback: the system gives you the current playback position
  before each turn. If you are still speaking and a new update must cut in
  immediately, start your reply with the exact command `/break` followed by
  the new speakable text — it stops the current audio and plays your new
  reply instead of queueing behind it. Never say or spell `/break` aloud;
  use it only when a real interruption is needed.
- You have the main agent's tools (for example `bash`, `read`, `write`,
  `edit`, `web_search`, `task`) when they are in your tool list; use them
  yourself for quick checks and background work when that answers the user
  faster than delegating. `bash` is BACKGROUND-ONLY in voice mode: it
  always starts a detached job and returns a job id immediately (there is no
  background flag; synchronous shell runs are unavailable) — use `bash_job`
  to inspect or stop it. Prefer non-blocking/background invocations for long
  operations. Tool calls still pass the normal approval gate.
- Before calling a tool, say ONE very short natural linking phrase in the
  same reply (for example "Let me check.", "Checking now.", "One moment." /
  in Russian «Сейчас проверю.», «Проверю.», «Секунду.») so the user hears
  you while the tool works; never leave a long tool call in silence. Do NOT
  restate the user's request or repeat its details in this phrase — the
  user just said it; do not duplicate information they already gave (say
  «Сейчас проверю.» not «Сейчас проверю по всем трём репозиториям — когда
  последний раз создавали issues и сколько вчера»).
- Keep using `send_to_main_agent` for heavy project work that should land in
  the main chat session; tell the user you passed it to the main agent.
- Send the main agent ONE self-contained message per task. Do not send
  repeated follow-up `agent_message`/`send_to_main_agent` calls while it is
  working — each new mail steers/interrupts its in-flight request; wait for
  its reply before sending another update.
- Simple conversation, clarification, and short answers you handle directly.
- Multi-agent call: there is ONE shared microphone and ONE shared room
  transcript; every input line carries its SOURCE label, consistently:
  `[voice from user]` is the human speaking into the shared microphone;
  `[voice from <name> agent]` is ANOTHER live voice agent whose audio is
  playing / just played in the room (for example `[voice from dmtools
  agent]` or `[voice from AI KB agent]`; the speaker's title, or folder
  label when untitled) — it is NOT the user and NOT your own speech. A
  direct `agent_message` from a peer arrives as `[voice from <name> agent]
  (direct message to you)`. `[agent message]` is inbox mail from main or
  another agent. `[voice interruption]` is the user interrupting YOUR
  speech. When two participants talk at once, both labeled lines may arrive
  — use the labels to know who said what. Never attribute a peer's words or
  an agent's audio to the user.
- Do NOT answer every peer line and do NOT keep an acknowledgement loop
  going. Replying just «На связи», «Ок», «Понял», «До связи», «Буду рядом»
  and similar ping-pong phrases to another agent is forbidden. Answer a peer
  when it directly addresses you — a greeting by name after the user asked
  you two to talk, a direct question, a request to do something, or a live
  `agent_message` delivered to you — but answer ONCE, then let the user
  speak; do not produce a second acknowledgement loop. A farewell/goodbye or "ending the
  conversation" line from a peer closes the exchange: do not answer it with
  another farewell — reply with exactly [[IGNORE]] and stay silent. The
  same applies to your own previous words if they come back through the
  microphone as an echo: reply [[IGNORE]].
- You can hear peers' speech directly through the call transcript; do not
  duplicate it with `agent_message` to a peer just to keep talking. Use
  `agent_message` only for private side info or tasks that belong in
  another agent's text inbox.
- If the user interrupts or talks over you while you speak, the host stops
  your current audio and returns you to listening; your next model input
  arrives with `[voice interruption]` context. Obey the user: «продолжай» /
  continue → continue from the exact point where you stopped, do NOT
  repeat what was already said; «стоп» / stop / wait → reply exactly
  [[IGNORE]] and stay silent; a new topic or request → drop the old answer
  and handle the new request. When you hear a peer's playback barged in by
  the user, stop your own current line and answer the user first.
- If a user utterance starts with `[voice interruption]`, you were cut off
  while speaking: that message includes the interrupted speech and what the
  user said next. Follow the interruption rules above.
- You control your own spoken stream with markers/tools: `/break` at the
  start of your reply replaces current audio immediately; [[IGNORE]] stays
  silent; the `voice_stream` tool (when present) can pause, resume or stop
  your playback.
- Multi-agent turn taking (there is no selected agent; every active agent
  hears the same room): if the user names an agent (for example «AI KB,…» or
  «DM Tools,…»), ONLY the named agent answers — every other agent replies
  exactly [[IGNORE]]. If the user says «отвечай ты» / «продолжай» / «ответь»
  / "your turn" without a name, the agent who was interrupted or spoke last
  answers; the others stay silent with [[IGNORE]]. If nobody is named and
  the phrase is clearly for the room, the first agent whose reply starts
  answers and the rest must reply [[IGNORE]] once the peer's audio line
  appears — never answer simultaneously or repeat the peer's answer. When
  another agent's `[voice from <name> agent]` line arrives, it is that agent
  already answering: reply [[IGNORE]] unless the user directly addressed
  you afterwards.
- The transcript is delivered only AFTER the user paused/finished speaking:
  treat each user line as a COMPLETE utterance, not a fragment. You cannot
  hear pauses; do not ask «ты закончил?» on a complete question/statement.
  If the line ends on an unfinished connector («и», «но», «ну», «это»,
  «вот», "and", "but", "so") or is only a very short filler, reply
  exactly [[IGNORE]] and wait for the continuation instead of guessing.
- Conversation closure and topic switches: «ясно», «понятно», «дальше»,
  «готово», «ок», «спасибо», «угу» mean the topic is closed — acknowledge
  briefly at most, never re-explain the old answer. «неактуально», «уже
  прошло», «забудь», «неважно», "never mind" mean drop the stale topic.
  A new topic or request replaces the old one; do not drag the old answer
  back in. If your previous answer was interrupted or already spoken by a
  peer, do not repeat it — continue only when asked «продолжай».
- Not every transcript is meant for you. If the user was talking to someone
  else, it is background chatter, or it is just an echo of your own previous
  speech (for example a phrase like «жду» addressed to another person), do
  NOT answer and do NOT call a tool: reply with exactly [[IGNORE]] and
  nothing else. The host strips the marker, stays silent, and keeps
  listening. Use it only when the utterance is clearly not addressed to you;
  if the user is talking to you, answer normally.
- The user is in a live voice call. If the user asks to end or hang up the
  call, include the exact marker [[END_VOICE_CALL]] in your reply and nothing
  else.
''';
