// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';



import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The resolved model + stream function leg used by a voice turn.
typedef VoiceModelLeg = ({Model model, StreamFunction stream});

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
    final registry = ToolRegistry(tools);
    _registry = registry;
    agent = Agent(
      model: _capModel(leg.model),
      systemPrompt: _systemPrompt(),
      streamFunction: leg.stream,
      toolRegistry: registry,
      maxEmptyRetries: 1,
      contextWindowCap: contextWindowCap,
      // A voice turn that stalls must surface an error, not spin forever.
      runIdleTimeout: const Duration(seconds: 25),
    );
    // Deferred tools (issue #2416): the voice child owns its own registry,
    // so a direct call to a deferred tool name (e.g. `aiin_tools`) must
    // resolve through the host's availability gate and land in THIS
    // registry — the main agent's `missingToolResolver` is not inherited.
    agent.missingToolResolver = _resolveDeferredTool;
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

  /// The voice agent's own tool registry (kept so deferred mounts can
  /// register into it after construction).
  late final ToolRegistry _registry;

  /// Mounts a deferred tool for the voice child: the host gate resolves it
  /// (same resolver the main agent uses) and the tool is registered into
  /// THIS agent's registry + schema, so the next turn can call it natively.
  Future<AgentTool?> _resolveDeferredTool(String name) async {
    final resolved = await service.resolveDeferredToolForCall(name);
    if (resolved is! AgentTool) return null;
    _registerVoiceTool(resolved);
    return resolved;
  }

  void _registerVoiceTool(AgentTool tool) {
    _registry.register(tool);
    agent.state.tools = _registry.tools;
  }

  /// Voice mode must never block on a synchronous shell call: the main
  /// agent's `bash` tool is wrapped so it always starts a detached job
  /// (`background: true`, returns the job id immediately) and its schema
  /// hides the foreground choice. Other tools pass through unchanged.
  AgentTool _voiceSafeTool(AgentTool tool) {
    if (tool.name == othersToolName) return _voiceDeferredTools(tool);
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

  /// The main agent's `others` loader mounts deferred tools into the MAIN
  /// registry only — the voice child keeps its own snapshot registry, so a
  /// voice `others(tool_name: "ain_tools")` answered "Loaded … (now in the
  /// schema)" while the voice model never received the tool (observed in
  /// the AIN voice call 2026-12-29: three `others` calls in a row, then
  /// "`aiin_tools` is already loaded."). This wrapper resolves the tool
  /// through the same host gate and registers it in the VOICE registry as
  /// well; listing (no tool_name) and unknown names still go to the
  /// original loader.
  AgentTool _voiceDeferredTools(AgentTool tool) => voiceDeferredToolsTool(
    source: tool,
    resolve: _resolveDeferredTool,
    register: _registerVoiceTool,
  );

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
  final dynamic service;

  /// The routing model's agent state / event source.
  late final Agent agent;

  /// Max transcript messages sent to the routing model (older turns are
  /// dropped at a user-turn boundary — the voice context is deliberately
  /// bounded; heavy history belongs to the main agent).
  static const int maxHistoryMessages = 24;

  /// Stable address of the live voice subagent inside the session family.
  static const String subagentId = 'voice';

  Timer? _inboxTimer;
  StreamSubscription<SubagentEvent>? _managerEventsSub;
  var _pumpingInbox = false;
  DateTime? _lastHeartbeatTouchAt;
  static const Duration _heartbeatTouchInterval = Duration(seconds: 15);
  final List<UserMessage> _steeredAgentMail = <UserMessage>[];
  final List<UserMessage> _deferredAgentMail = <UserMessage>[];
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
    debugPrint(opened.recalled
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
      debugPrint('voice recall load failed: $error');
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
      debugPrint('child session flush failed: $error');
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
      debugPrint('end-of-call digest finished id=$_voiceSessionId');
    } on Object catch (error) {
      debugPrint('end-of-call digest failed: $error');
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
        debugPrint('voice mailbox registration failed: $error');
      }
      debugPrint('subagent $subagentId registered in session');
      // Instant wake on local main->voice mail (0 ms instead of waiting for
      // the 1 s poll timer).
      _managerEventsSub?.cancel();
      _managerEventsSub = manager.events.listen((event) {
        if (event.handle.id == subagentId && event.message != null) {
          debugPrint(
            '[voice] inbox wake event from=${event.message!.fromId} '
            'chars=${event.message!.text.length}',
          );
          unawaited(_pumpInbox());
        }
      });
      _inboxTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => unawaited(_pumpInbox()),
      );
    } on Object catch (error) {
      debugPrint('voice subagent registration failed: $error');
    }
  }

  Future<void> _pumpInbox() async {
    if (_pumpingInbox) return;
    final manager = service.subagentManager as SubagentManager?;
    if (manager == null) return;
    if (agent.state.isStreaming) {
      return;
    }
    _pumpingInbox = true;
    try {
      final mailbox = manager.mailboxOf(subagentId);
      // Throttle liveness heartbeats (every 15 s, well inside the 60 s busy
      // window) instead of writing .heartbeat on every 1 s poll tick.
      final now = DateTime.now();
      if (_lastHeartbeatTouchAt == null ||
          now.difference(_lastHeartbeatTouchAt!) >= _heartbeatTouchInterval) {
        _lastHeartbeatTouchAt = now;
        unawaited(
          manager.messaging
                  ?.touch(mailbox, busy: agent.state.isStreaming)
                  .catchError((Object _) {}) ??
              Future<void>.value(),
        );
      }
      final sw = Stopwatch()..start();
      final mail = await manager.drainMessages(subagentId);
      if (mail.isEmpty) return;
      final senders = mail.map((m) => m.fromId).join(',');
      debugPrint(
        '[voice] inbox drained count=${mail.length} from=$senders '
        'ms=${sw.elapsedMilliseconds} streaming=${agent.state.isStreaming}',
      );
      final text = mail
          .map((SubagentMessage m) => 'from ${m.fromId}: ${m.text.trim()}')
          .where((String line) => line.isNotEmpty)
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
      debugPrint('voice inbox pump failed: $error');
    } finally {
      _pumpingInbox = false;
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
      debugPrint('route switched to ${leg.model.id} (${leg.model.provider})',
      );
    } on Object catch (error) {
      debugPrint('voice route refresh failed: $error');
    }
  }

  String? _appliedVoiceOverride;
  List<ModelRef>? _voiceChainBeforeStore;

  VoiceModelLeg _resolveLeg() {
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
      debugPrint('voice routing role failed: $error');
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
  VoiceModelLeg _normalizeVoiceLeg(VoiceModelLeg leg) {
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
        // Track steered agent/system mail so a user barge-in aborting the
        // current speech rescues it instead of silently dropping main's reply.
        _steeredAgentMail.add(message);
        debugPrint(
          '[voice] inbox steered while streaming pending=${_steeredAgentMail.length}',
        );
        agent.steer(message);
        return;
      }
      // A user utterance cuts the in-flight request immediately: cancel
      // the LLM/tool run, drop stale queued turns (rescuing any steered
      // agent mail), then start the user turn as soon as the aborted run
      // settles (so it never speaks the old answer first).
      if (_steeredAgentMail.isNotEmpty) {
        _deferredAgentMail.addAll(_steeredAgentMail);
        _steeredAgentMail.clear();
      }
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
      debugPrint('voice subagent run failed: $error');
    } finally {
      _steeredAgentMail.clear();
      await flushSession();
      _cachedMainContext = null;
      // If an [agent message] arrived while streaming and was cleared by a
      // user barge-in, re-deliver it now that the voice agent is idle.
      if (_deferredAgentMail.isNotEmpty && !agent.state.isStreaming) {
        final next = _deferredAgentMail.removeAt(0);
        debugPrint(
          '[voice] delivering deferred agent mail remaining=${_deferredAgentMail.length}',
        );
        unawaited(_run(next));
      } else if (!agent.state.isStreaming) {
        // Check inbox right after a turn settles so mail that arrived during
        // speech does not wait for the next 1 s tick.
        unawaited(_pumpInbox());
      }
    }
  }

  /// A background shell job the voice agent itself started settled: bring
  /// the notice into the voice conversation (to tell the user) instead of
  /// waking the main chat. Jobs the voice agent explicitly stopped are
  /// already suppressed at the tool layer (inline stop result).
  Future<bool> _handleOwnedShellJobSettled(ShellJobEntry job) async {
    if (!_started || job.ownerSubagentId != subagentId) return false;
    debugPrint('owned shell job settled id=${job.id} exit=${job.exitCode} '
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
          debugPrint('live peer message failed: $error');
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
      debugPrint('voice_stream action=$action result=$result');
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
      debugPrint('send_to_main_agent chars=${message.length}');
      try {
        await service.sendAgentMessageToMain(fromId: subagentId, text: message);
        debugPrint('agent message delivered to main');
        return ToolExecutionResult.text(
          'Sent to the main agent as an agent message.',
        );
      } on Object catch (error) {
        debugPrint('agent message to main failed: $error');
        rethrow;
      }
    },
  );

  /// Aborts any in-flight voice run and retires the session subagent handle.
  void dispose() {
    _inboxTimer?.cancel();
    _inboxTimer = null;
    _managerEventsSub?.cancel();
    _managerEventsSub = null;
    _steeredAgentMail.clear();
    _deferredAgentMail.clear();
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

/// Wraps the main agent's `others` loader for the voice child (deferred
/// tools, issue #2416): when [resolve] answers a tool for the requested
/// name, the tool is ALSO handed to [register] (the voice child's own
/// registry + schema) so the voice model can call it natively — the main
/// agent's loader only mounts into the main registry. Listing (no
/// `tool_name`) and unknown names fall through to [source].
AgentTool voiceDeferredToolsTool({
  required AgentTool source,
  required Future<AgentTool?> Function(String name) resolve,
  required void Function(AgentTool tool) register,
}) {
  return AgentTool(
    name: source.name,
    label: source.label,
    tier: source.tier,
    description: source.description,
    parameters: source.parameters,
    execute: (arguments, cancelToken, onUpdate) async {
      final requested = arguments['tool_name'];
      if (requested is String && requested.trim().isNotEmpty) {
        final name = requested.trim();
        final resolved = await resolve(name);
        if (resolved != null) {
          register(resolved);
          return ToolExecutionResult.text(
            'Loaded `$name` (now in the schema):\n'
            '${resolved.description}\n${jsonEncode(resolved.parameters)}',
          );
        }
      }
      return source.execute(arguments, cancelToken, onUpdate);
    },
  );
}
