/// Agent discovery and listing commands split from [AgentCli] to keep
/// agent_cli.dart under the repo's 2800-line size gate. A facade library
/// importing `agent_cli.dart`, so the extension reaches the class's
/// public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../task/task.dart';
import 'agent_tree.dart';
import '../task/agent_discovery.dart';
import '../task/subagent.dart';
import '../skills/skills.dart';
import '../context.dart';
import '../session/session_storage.dart';
import '../session/session_tree.dart';
import '../types.dart';
// The interactive dart_tui REPL is VM-only (raw terminal + FFI); web builds
// of the root library get a no-op stub with the same host-facing API.
// Pasteboard reads are VM-only (fa-clip/xclip/PowerShell); web builds get
// a stub that always reports unavailable.
// Pasteboard writes (`/provider export`, gh-1606) are VM-only
// (pbcopy/xclip/wl-copy/clip); web builds get a stub that always reports
// unavailable.

// The one-provider transfer container codec (issue #2090) and its `.fahx`
// envelope crypto — pure, shared with the headless export.
import 'tui_repl.dart';

import 'agent_cli.dart';

typedef ProjectRootsUserRoots = ({
  List<AgentRoot> projectRoots,
  List<AgentRoot> userRoots,
});

/// Implementation members of [AgentCli] for agent-type discovery and listing.
extension AgentCliAgentExt on AgentCli {
  /// Fire-and-forget discovery: scans project + user roots for agent .md
  /// files. [allowedSources] restricts which root sources are scanned
  /// (the third-party consent gate; `null` = all).
  Future<void> discoverAgentsFromRoots(
    ProjectRootsUserRoots roots, {
    Set<SkillSource>? allowedSources,
  }) async {
    final result = await discoverTaskAgents(
      config.env,
      projectRoots: roots.projectRoots,
      userRoots: roots.userRoots,
      allowedSources: allowedSources,
    );
    discoveredAgents = result.agents;
    for (final note in result.notes) {
      io.writeln('  agent discovery: $note');
    }
  }

  /// `/agents`: lists all available agent types (built-in + discovered).
  void listAgentTypes() {
    io.writeln('agent types:');
    _listBuiltinAgentTypes();
    _listDiscoveredAgentTypes();
  }

  void _listBuiltinAgentTypes() {
    for (final agent in builtinTaskAgentTypes) {
      io.writeln('  ${agent.name} (built-in)');
    }
  }

  void _listDiscoveredAgentTypes() {
    for (final agent in discoveredAgents) {
      io.writeln('  ${agent.name} — ${agent.description}');
    }
    if (discoveredAgents.isEmpty) {
      io.writeln(
        '  (no discovered types — add .fah/agents/<name>.md to extend)',
      );
    }
  }

  /// `/agents [types|<id>|open <id>]` — the agents tree panel (Variant B):
  /// - bare: the live tree — main + retained children with statuses; a TUI
  ///   picker when interactive, a text tree in line mode;
  /// - `types`: the agent-type catalog (built-in + discovered);
  /// - `<id>`: observe one child's session tail directly;
  /// - `open <id>`: switch the CLI session into the child's session.
  Future<void> handleAgentsCommand(String rest) async {
    final parts = rest.split(RegExp(r'\s+')).where((p) => p.isNotEmpty);
    final arg = parts.isEmpty ? '' : parts.first;
    if (arg == 'types') {
      listAgentTypes();
      return;
    }
    if (arg == 'open' && parts.length > 1) {
      await _openSubagentSession(parts.elementAt(1));
      return;
    }
    if (arg.isNotEmpty) {
      await _observeSubagent(arg);
      return;
    }
    await openAgentsHubOverlay();
  }

  /// The live agents tree: TUI picker of main + children, or a text dump in
  /// line mode. Rows carry a `mail:N` marker for pending inbox messages.
  @internal
  Future<void> agentsTreePanel() async {
    final children = subagentManager.handles;
    final inboxCounts = <String, int>{
      subagentManager.selfId: await subagentManager.pendingInboxCount(
        subagentManager.selfId,
      ),
      for (final h in children)
        h.id: await subagentManager.pendingInboxCount(h.id),
    };
    if (!useTui || tuiController == null) {
      _printAgentsTree(children, inboxCounts);
      return;
    }
    tuiController!.openPicker(
      'agents',
      'Agents',
      buildAgentTreeItems(
        children,
        modelId: agent.state.model.id,
        messageCount: agent.state.messages.length,
        inboxCounts: inboxCounts,
      ),
    );
  }

  /// Picker routing for the agents tree (main → info, child → observe view,
  /// noop → nothing).
  Future<void> pickAgentFromTree(String key) async {
    if (key == 'main') return _printMainInfo();
    if (key.startsWith('child:')) return _observeSubagent(key.substring(6));
  }

  /// Prints the main session's summary (bare selection of "main").
  Future<void> _printMainInfo() async {
    final model = agent.state.model;
    io.writeln('[main]');
    io.writeln('  model: ${model.id} (${model.provider})');
    io.writeln('  messages: ${agent.state.messages.length}');
    await _printMainSessionPath();
    io.writeln('  children: ${subagentManager.handles.length}');
    final inbox = await subagentManager.pendingInboxCount(
      subagentManager.selfId,
    );
    if (inbox > 0) io.writeln('  mail inbox: $inbox pending');
  }

  /// The `session:` line of the main summary — absent without a live
  /// session.
  Future<void> _printMainSessionPath() async {
    final session = this.session;
    if (session == null) return;
    final metadata = await session.getMetadata();
    io.writeln('  session: ${metadata.path}');
  }

  /// Text-mode agents tree (line mode or non-TUI fallback).
  void _printAgentsTree(
    List<SubagentHandle> children,
    Map<String, int> inboxCounts,
  ) {
    final mainInbox = inboxCounts[subagentManager.selfId] ?? 0;
    io.writeln(
      'main (orchestrator) · ${agent.state.model.id}'
      '${mainInbox > 0 ? ' · mail:$mainInbox' : ''}',
    );
    if (children.isEmpty) {
      io.writeln('  (no subagents yet)');
      return;
    }
    for (final h in children) {
      final inbox = inboxCounts[h.id] ?? 0;
      io.writeln(
        '  ${agentStatusIcon(h.status)} '
        '${h.agentType}:${h.id} — ${agentRowDescription(h)}'
        '${inbox > 0 ? ' · mail:$inbox' : ''}',
      );
    }
    io.writeln('  /agents <id> to observe · /agents types for the catalog');
  }

  /// Observes one child: prints its session tail, then (TUI) opens the
  /// action picker (send / back).
  Future<void> _observeSubagent(String id) async {
    final handle = subagentManager[id];
    if (handle == null) {
      io.writeln(
        'no subagent "$id" — available: '
        '${subagentManager.handles.map((h) => h.id).join(', ')}',
      );
      return;
    }
    await _printSubagentObservation(handle);
    if (!useTui || tuiController == null) return;
    tuiController!.openPicker('agentAction', 'agent $id', [
      MenuItem(
        key: 'open:$id',
        label: 'Open session',
        description: 'switch into this agent\'s session (/sessions to go back)',
      ),
      MenuItem(
        key: 'send:$id',
        label: 'Send message',
        description: 'steer / resume this agent',
      ),
      const MenuItem(key: 'back', label: 'Back', description: 'agents tree'),
    ]);
  }

  /// Prints one child's status row plus its session tail (the observe view's
  /// transcript part), then the pending inbox (messages addressed to the
  /// child but not yet consumed).
  Future<void> _printSubagentObservation(SubagentHandle handle) async {
    io.writeln(
      '${agentStatusIcon(handle.status)} '
      '${handle.agentType}:${handle.id} — ${agentRowDescription(handle)}',
    );
    final tail = await _readChildMessages(handle.sessionId, tail: 8);
    if (tail.isEmpty) {
      io.writeln('  (session transcript unavailable)');
    } else {
      for (final line in tail) {
        io.writeln('  $line');
      }
    }
    await _printPendingInbox(handle.id);
  }

  /// The pending inbox lines for one agent (`mail inbox (n): from …`).
  Future<void> _printPendingInbox(String id) async {
    final fabric = subagentManager.messaging;
    if (fabric == null) return;
    final pending = await fabric.peek(subagentManager.mailboxOf(id));
    if (pending.isEmpty) return;
    io.writeln('  mail inbox (${pending.length}):');
    for (final message in pending) {
      final text = message.text.replaceAll('\n', ' ');
      final preview = text.length > 60 ? '${text.substring(0, 60)}…' : text;
      io.writeln('    from ${message.fromId}: $preview');
    }
  }

  /// Picker routing for the child action picker.
  Future<void> pickAgentAction(String key) async {
    if (key == 'back') return agentsTreePanel();
    if (key.startsWith('send:')) {
      return _askAndSendSubagent(key.substring(5));
    }
    return _openSubagentSession(key.substring(5));
  }

  /// Switches the CLI session into the child's session (Variant B "select"):
  /// the user watches the subagent's transcript live and returns to the
  /// parent with `/sessions` or `/resume`.
  Future<void> _openSubagentSession(String id) async {
    final handle = subagentManager[id];
    final session = handle == null
        ? null
        : await openChildSession(handle.sessionId);
    if (handle == null || session == null) {
      io.writeln('cannot open session for "$id" (unavailable)');
      return;
    }
    final metadata = await session.getMetadata();
    await switchToMetadata(metadata, 'subagent ${handle.agentType}:$id');
  }

  /// The send flow of the child action picker: prompt for the message and
  /// deliver it to the child.
  Future<void> _askAndSendSubagent(String id) async {
    final message = await askLine('message for $id: ');
    if (message?.trim().isNotEmpty != true) return;
    await _sendToSubagent(id, message!.trim());
  }

  /// Delivers a message to a child: live sessions get it appended; the
  /// agent_message queue covers the sibling-family path.
  Future<void> _sendToSubagent(String id, String message) async {
    final handle = subagentManager[id];
    final guard = subagentReceiveGuard(handle, id);
    if (guard != null) {
      io.writeln(guard);
      return;
    }
    await _deliverToSubagent(handle!, id, message);
  }

  /// Appends [message] to the child's live session — falling back to the
  /// pending queue — and reports the outcome.
  Future<void> _deliverToSubagent(
    SubagentHandle handle,
    String id,
    String message,
  ) async {
    if (await _appendToChildSession(handle, message)) {
      await subagentManager.update(id, status: SubagentStatus.running);
      io.writeln('sent to "$id" — agent resumed');
    } else {
      await _queueSubagentMessage(id, message);
      io.writeln('queued for "$id" (session unavailable)');
    }
  }

  /// Appends [message] to the child's session file; false when the session
  /// is unavailable (caller falls back to the pending queue).
  Future<bool> _appendToChildSession(
    SubagentHandle handle,
    String message,
  ) async {
    final session = await openChildSession(handle.sessionId);
    if (session == null) return false;
    await session.appendMessage(UserMessage.text(message));
    return true;
  }

  /// Queues [message] for [id] through the sibling pending queue (the
  /// fallback when the child session file cannot be opened).
  Future<void> _queueSubagentMessage(String id, String message) async {
    await subagentManager.enqueueMessage(
      id,
      SubagentMessage(
        fromId: 'parent',
        text: message,
        sentAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
  }

  /// Reads the last [tail] messages of a child's session as
  /// `role: preview` lines (≤ 160 chars each).
  Future<List<String>> _readChildMessages(
    String sessionId, {
    int tail = 8,
  }) async {
    final session = await openChildSession(sessionId);
    if (session == null) return const [];
    final messages = await session.buildContextMessages();
    final last = messages.length > tail
        ? messages.sublist(messages.length - tail)
        : messages;
    return [for (final message in last) _previewMessageLine(message)];
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<Session?> openChildSession(String sessionId) async {
    try {
      final metadata = SessionMetadata(
        id: sessionId,
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        cwd: config.env.cwd,
        path: sessionId,
      );
      final exists = await config.env.fileInfo(sessionId);
      if (exists.valueOrNull == null) return null;
      // gh-1555 W1 (d7): the preview renders only the transcript TAIL —
      // open windowed so a child ledger past the gh-1073 full-open
      // backstop still previews (the full open refuses outright).
      return await repo.open(metadata, windowed: true);
    } on Object {
      return null;
    }
  }

  /// Test seam over [_readChildMessages] (gh-1555): drives the subagent
  /// transcript preview without booting the agents panel.
  @visibleForTesting
  Future<List<String>> readChildMessagesForTest(
    String sessionId, {
    int tail = 8,
  }) => _readChildMessages(sessionId, tail: tail);

  String _previewMessageLine(Message message) {
    final Object raw = switch (message) {
      UserMessage(:final content) => content,
      AssistantMessage(:final content) =>
        content.whereType<TextContent>().map((b) => b.text).join(' '),
      _ => message.role,
    };
    final text = raw is String ? raw : '$raw';
    final flat = text.replaceAll('\n', ' ').trim();
    final preview = flat.length > 160 ? '${flat.substring(0, 160)}…' : flat;
    return '${message.role}: $preview';
  }
}
