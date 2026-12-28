/// Ready-to-render agent view model (Phase 3, android_xcore principle).
///
/// The background Dart runtime (isolate on Android, iOS, macOS, Windows and
/// Linux; Dart Web Worker on Web; inline for tests and fallback) turns raw
/// [Agent] events into immutable [AgentViewModel] snapshots whose transcript
/// rows are already formatted: display text, one-line tool summaries, status
/// badges and timestamp labels. The UI thread only draws the prepared rows
/// and runs animations and input.
///
/// Snapshots are coalesced in the runtime by [AgentViewCoalescer] (one
/// emission per 16-50 ms window) and cross the transport either as a full
/// snapshot or as an [AgentViewDelta] against the previously emitted
/// revision, so streaming tokens never flood the UI.
///
/// Pure Dart: no Flutter imports.
library;

import 'dart:async';
import 'dart:convert';

import '../agent/agent_loop_events.dart';
import '../context.dart';
import '../types.dart';
import 'prepared_markdown.dart';

/// The split of one assistant message into streamed sections.
typedef _AssistantContentSections = ({
  StringBuffer thinking,
  StringBuffer text,
  List<ToolCall> calls,
});

/// Transcript row kind.
enum AgentViewRole { user, assistant, thinking, tool, system }

/// Transcript row status.
enum AgentViewStatus { pending, streaming, running, done, error, cancelled }

AgentViewRole _roleFromName(Object? name) => AgentViewRole.values.firstWhere(
  (role) => role.name == name,
  orElse: () => AgentViewRole.system,
);

AgentViewStatus _statusFromName(Object? name) =>
    AgentViewStatus.values.firstWhere(
      (status) => status.name == name,
      orElse: () => AgentViewStatus.done,
    );

String _two(int value) => value.toString().padLeft(2, '0');

/// Pre-formats a wall-clock timestamp as `HH:mm` (runtime local time).
String formatAgentViewTime(DateTime time) {
  final local = time.toLocal();
  return '${_two(local.hour)}:${_two(local.minute)}';
}

/// Pre-formats a tool call as a one-line summary: `name key=value ...`.
String formatAgentToolSummary(String toolName, Map<String, Object?> args) {
  final buffer = StringBuffer(toolName);
  var shown = 0;
  for (final entry in args.entries) {
    if (shown == 3) {
      buffer.write(' ...');
      break;
    }
    var value = entry.value is String
        ? entry.value! as String
        : jsonEncode(entry.value);
    value = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (value.length > 60) value = '${value.substring(0, 59)}...';
    buffer.write(' ${entry.key}=$value');
    shown++;
  }
  final summary = buffer.toString();
  return summary.length > 160 ? '${summary.substring(0, 159)}...' : summary;
}

/// Badge label for a row status.
String agentViewStatusBadge(AgentViewStatus status) => switch (status) {
  AgentViewStatus.pending => 'Pending',
  AgentViewStatus.streaming => 'Streaming',
  AgentViewStatus.running => 'Running',
  AgentViewStatus.done => 'Done',
  AgentViewStatus.error => 'Error',
  AgentViewStatus.cancelled => 'Cancelled',
};

/// One prepared transcript row.
final class AgentTranscriptItem {
  const AgentTranscriptItem({
    required this.id,
    required this.role,
    required this.text,
    required this.status,
    required this.statusBadge,
    required this.timestampMs,
    required this.timestampLabel,
    this.toolName,
    this.toolSummary,
    this.detail,
    this.markdown,
  });

  final String id;
  final AgentViewRole role;

  /// Display text, already flattened from content blocks.
  final String text;
  final AgentViewStatus status;

  /// Ready-to-draw badge, e.g. `Running`.
  final String statusBadge;
  final int timestampMs;

  /// Ready-to-draw time, e.g. `14:05`.
  final String timestampLabel;
  final String? toolName;

  /// Ready-to-draw one-line tool summary (`bash command=ls`).
  final String? toolSummary;

  /// Optional secondary text (tool output preview).
  final String? detail;

  /// Pre-parsed Markdown AST prepared in the background runtime so the UI
  /// thread renders directly without running a Markdown parser.
  final PreparedMarkdownDocument? markdown;

  AgentTranscriptItem copyWith({
    String? text,
    AgentViewStatus? status,
    String? detail,
    PreparedMarkdownDocument? markdown,
  }) {
    final nextStatus = status ?? this.status;
    return AgentTranscriptItem(
      id: id,
      role: role,
      text: text ?? this.text,
      status: nextStatus,
      statusBadge: agentViewStatusBadge(nextStatus),
      timestampMs: timestampMs,
      timestampLabel: timestampLabel,
      toolName: toolName,
      toolSummary: toolSummary,
      detail: detail ?? this.detail,
      markdown: markdown ?? this.markdown,
    );
  }

  Map<String, Object?> toMap() => {
    'id': id,
    'role': role.name,
    'text': text,
    'status': status.name,
    'statusBadge': statusBadge,
    'timestampMs': timestampMs,
    'timestampLabel': timestampLabel,
    if (toolName != null) 'toolName': toolName,
    if (toolSummary != null) 'toolSummary': toolSummary,
    if (detail != null) 'detail': detail,
    if (markdown != null) 'markdown': markdown!.toMap(),
  };

  factory AgentTranscriptItem.fromMap(Map<String, Object?> map) {
    final status = _statusFromName(map['status']);
    return AgentTranscriptItem(
      id: map['id'] as String? ?? '',
      role: _roleFromName(map['role']),
      text: map['text'] as String? ?? '',
      status: status,
      statusBadge:
          map['statusBadge'] as String? ?? agentViewStatusBadge(status),
      timestampMs: (map['timestampMs'] as num?)?.toInt() ?? 0,
      timestampLabel: map['timestampLabel'] as String? ?? '',
      toolName: map['toolName'] as String?,
      toolSummary: map['toolSummary'] as String?,
      detail: map['detail'] as String?,
      markdown: map['markdown'] is Map
          ? PreparedMarkdownDocument.fromMap(
              (map['markdown']! as Map).cast<String, Object?>(),
            )
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentTranscriptItem &&
      other.id == id &&
      other.role == role &&
      other.text == text &&
      other.status == status &&
      other.statusBadge == statusBadge &&
      other.detail == detail &&
      other.toolSummary == toolSummary;

  @override
  int get hashCode =>
      Object.hash(id, role, text, status, statusBadge, detail, toolSummary);
}

/// The tool currently executing, prepared for the activity indicator.
final class AgentActiveToolView {
  const AgentActiveToolView({
    required this.toolCallId,
    required this.toolName,
    required this.summary,
    required this.statusBadge,
    required this.startedAtMs,
  });

  final String toolCallId;
  final String toolName;
  final String summary;
  final String statusBadge;
  final int startedAtMs;

  Map<String, Object?> toMap() => {
    'toolCallId': toolCallId,
    'toolName': toolName,
    'summary': summary,
    'statusBadge': statusBadge,
    'startedAtMs': startedAtMs,
  };

  factory AgentActiveToolView.fromMap(Map<String, Object?> map) =>
      AgentActiveToolView(
        toolCallId: map['toolCallId'] as String? ?? '',
        toolName: map['toolName'] as String? ?? '',
        summary: map['summary'] as String? ?? '',
        statusBadge: map['statusBadge'] as String? ?? 'Running',
        startedAtMs: (map['startedAtMs'] as num?)?.toInt() ?? 0,
      );
}

/// An approval or ask prompt waiting for the UI.
final class AgentPendingInteractionView {
  const AgentPendingInteractionView({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
  });

  final String id;

  /// `approval` or `ask`.
  final String kind;
  final String title;
  final String body;

  Map<String, Object?> toMap() => {
    'id': id,
    'kind': kind,
    'title': title,
    'body': body,
  };

  factory AgentPendingInteractionView.fromMap(Map<String, Object?> map) =>
      AgentPendingInteractionView(
        id: map['id'] as String? ?? '',
        kind: map['kind'] as String? ?? 'approval',
        title: map['title'] as String? ?? '',
        body: map['body'] as String? ?? '',
      );

  @override
  bool operator ==(Object other) =>
      other is AgentPendingInteractionView &&
      other.id == id &&
      other.kind == kind &&
      other.title == title &&
      other.body == body;

  @override
  int get hashCode => Object.hash(id, kind, title, body);
}

/// Prepared Drive sync badge.
final class AgentDriveStatusView {
  const AgentDriveStatusView({
    required this.state,
    required this.label,
    this.pendingCount = 0,
  });

  final String state;
  final String label;
  final int pendingCount;

  Map<String, Object?> toMap() => {
    'state': state,
    'label': label,
    'pendingCount': pendingCount,
  };

  factory AgentDriveStatusView.fromMap(Map<String, Object?> map) =>
      AgentDriveStatusView(
        state: map['state'] as String? ?? 'idle',
        label: map['label'] as String? ?? '',
        pendingCount: (map['pendingCount'] as num?)?.toInt() ?? 0,
      );

  @override
  bool operator ==(Object other) =>
      other is AgentDriveStatusView &&
      other.state == state &&
      other.label == label &&
      other.pendingCount == pendingCount;

  @override
  int get hashCode => Object.hash(state, label, pendingCount);
}

/// Complete, ready-to-render snapshot of one agent session.
final class AgentViewModel {
  const AgentViewModel({
    required this.revision,
    required this.sessionId,
    required this.items,
    required this.running,
    required this.streaming,
    required this.statusLabel,
    this.activeTool,
    this.pendingInteractions = const [],
    this.driveStatus,
    this.errorText,
    this.sessionIds = const [],
  });

  factory AgentViewModel.empty({String sessionId = 'main'}) => AgentViewModel(
    revision: 0,
    sessionId: sessionId,
    items: const [],
    running: false,
    streaming: false,
    statusLabel: 'Idle',
    sessionIds: [sessionId],
  );

  final int revision;
  final String sessionId;
  final List<AgentTranscriptItem> items;
  final bool running;
  final bool streaming;

  /// Ready-to-draw header status (`Idle`, `Thinking...`, `Running bash`).
  final String statusLabel;
  final AgentActiveToolView? activeTool;
  final List<AgentPendingInteractionView> pendingInteractions;
  final AgentDriveStatusView? driveStatus;
  final String? errorText;
  final List<String> sessionIds;

  Map<String, Object?> toMap() => {
    'revision': revision,
    'sessionId': sessionId,
    'items': [for (final item in items) item.toMap()],
    'running': running,
    'streaming': streaming,
    'statusLabel': statusLabel,
    if (activeTool != null) 'activeTool': activeTool!.toMap(),
    'pendingInteractions': [
      for (final pending in pendingInteractions) pending.toMap(),
    ],
    if (driveStatus != null) 'driveStatus': driveStatus!.toMap(),
    if (errorText != null) 'errorText': errorText,
    'sessionIds': sessionIds,
  };

  factory AgentViewModel.fromMap(Map<String, Object?> map) => AgentViewModel(
    revision: (map['revision'] as num?)?.toInt() ?? 0,
    sessionId: map['sessionId'] as String? ?? 'main',
    items: List.unmodifiable([
      for (final item in (map['items'] as List?) ?? const [])
        AgentTranscriptItem.fromMap((item as Map).cast<String, Object?>()),
    ]),
    running: map['running'] == true,
    streaming: map['streaming'] == true,
    statusLabel: map['statusLabel'] as String? ?? 'Idle',
    activeTool: map['activeTool'] is Map
        ? AgentActiveToolView.fromMap(
            (map['activeTool']! as Map).cast<String, Object?>(),
          )
        : null,
    pendingInteractions: List.unmodifiable([
      for (final pending in (map['pendingInteractions'] as List?) ?? const [])
        AgentPendingInteractionView.fromMap(
          (pending as Map).cast<String, Object?>(),
        ),
    ]),
    driveStatus: map['driveStatus'] is Map
        ? AgentDriveStatusView.fromMap(
            (map['driveStatus']! as Map).cast<String, Object?>(),
          )
        : null,
    errorText: map['errorText'] as String?,
    sessionIds: List.unmodifiable([
      for (final id in (map['sessionIds'] as List?) ?? const []) '$id',
    ]),
  );
}

/// Change from one emitted revision to the next.
///
/// Rows are sent only when new or changed; [order] lists row ids when the
/// row set or order changed (session switch, new row).
final class AgentViewDelta {
  const AgentViewDelta({
    required this.baseRevision,
    required this.revision,
    required this.header,
    this.upserts = const [],
    this.order,
  });

  final int baseRevision;
  final int revision;

  /// Scalar fields of the new snapshot (everything except `items`).
  final Map<String, Object?> header;
  final List<AgentTranscriptItem> upserts;
  final List<String>? order;

  /// Computes the delta from [previous] to [next].
  factory AgentViewDelta.between(AgentViewModel previous, AgentViewModel next) {
    final before = {for (final item in previous.items) item.id: item};
    final upserts = <AgentTranscriptItem>[
      for (final item in next.items)
        if (before[item.id] != item) item,
    ];
    var sameOrder =
        previous.sessionId == next.sessionId &&
        previous.items.length == next.items.length;
    if (sameOrder) {
      for (var index = 0; index < next.items.length; index++) {
        if (previous.items[index].id != next.items[index].id) {
          sameOrder = false;
          break;
        }
      }
    }
    final header = next.toMap()..remove('items');
    return AgentViewDelta(
      baseRevision: previous.revision,
      revision: next.revision,
      header: header,
      upserts: upserts,
      order: sameOrder ? null : [for (final item in next.items) item.id],
    );
  }

  /// Applies this delta to [previous]. Throws [StateError] when [previous]
  /// is not the base revision.
  AgentViewModel apply(AgentViewModel previous) {
    if (previous.revision != baseRevision) {
      throw StateError(
        'view delta base $baseRevision does not match ${previous.revision}',
      );
    }
    final byId = {for (final item in previous.items) item.id: item};
    for (final item in upserts) {
      byId[item.id] = item;
    }
    final ids = order ?? [for (final item in previous.items) item.id];
    return AgentViewModel(
      revision: (header['revision'] as num?)?.toInt() ?? revision,
      sessionId: header['sessionId'] as String? ?? previous.sessionId,
      items: List.unmodifiable([
        for (final id in ids)
          if (byId[id] != null) byId[id]!,
      ]),
      running: header['running'] == true,
      streaming: header['streaming'] == true,
      statusLabel: header['statusLabel'] as String? ?? previous.statusLabel,
      activeTool: header['activeTool'] is Map
          ? AgentActiveToolView.fromMap(
              (header['activeTool']! as Map).cast<String, Object?>(),
            )
          : null,
      pendingInteractions: List.unmodifiable([
        for (final pending
            in (header['pendingInteractions'] as List?) ?? const [])
          AgentPendingInteractionView.fromMap(
            (pending as Map).cast<String, Object?>(),
          ),
      ]),
      driveStatus: header['driveStatus'] is Map
          ? AgentDriveStatusView.fromMap(
              (header['driveStatus']! as Map).cast<String, Object?>(),
            )
          : null,
      errorText: header['errorText'] as String?,
      sessionIds: List.unmodifiable([
        for (final id in (header['sessionIds'] as List?) ?? const []) '$id',
      ]),
    );
  }

  Map<String, Object?> toMap() => {
    'type': 'delta',
    'baseRevision': baseRevision,
    'revision': revision,
    'header': header,
    'upserts': [for (final item in upserts) item.toMap()],
    if (order != null) 'order': order,
  };

  factory AgentViewDelta.fromMap(Map<String, Object?> map) => AgentViewDelta(
    baseRevision: (map['baseRevision'] as num?)?.toInt() ?? 0,
    revision: (map['revision'] as num?)?.toInt() ?? 0,
    header: map['header'] is Map
        ? (map['header']! as Map).cast<String, Object?>()
        : const {},
    upserts: [
      for (final item in (map['upserts'] as List?) ?? const [])
        AgentTranscriptItem.fromMap((item as Map).cast<String, Object?>()),
    ],
    order: map['order'] is List
        ? [for (final id in map['order']! as List) '$id']
        : null,
  );
}

/// Builds [AgentViewModel] snapshots from [Agent] events and session state.
///
/// All formatting (flattening content blocks, tool summaries, badges,
/// timestamps) happens here, inside the background runtime.
final class AgentViewProjector {
  AgentViewProjector({required this.sessionId});

  String sessionId;
  final _items = <AgentTranscriptItem>[];

  /// Assistant row id per streamed partial object.
  final _assistantRows = Map<AssistantMessage, String>.identity();

  /// Row id of the assistant message currently streaming.
  String? _openAssistant;
  final _toolRows = <String, int>{};
  final _mdParsers = <String, IncrementalMarkdownParser>{};
  int _seq = 0;
  int _revision = 0;
  bool running = false;
  bool streaming = false;
  String? errorText;
  AgentActiveToolView? _activeTool;
  final _activeTools = <String, AgentActiveToolView>{};
  List<AgentPendingInteractionView> pendingInteractions = const [];
  AgentDriveStatusView? driveStatus;
  List<String> sessionIds = const [];

  List<AgentTranscriptItem> get items => List.unmodifiable(_items);

  /// Replaces the transcript with rows projected from stored [messages]
  /// (session switch / restore).
  void loadMessages(List<Message> messages) {
    _items.clear();
    _assistantRows.clear();
    _openAssistant = null;
    _toolRows.clear();
    _mdParsers.clear();
    _activeTools.clear();
    _activeTool = null;
    for (final message in messages) {
      _applyMessage(message, finished: true);
    }
  }

  void applyEvent(AgentEvent event) {
    switch (event) {
      case AgentStartEvent():
        _onAgentStart(event);
      case MessageStartEvent():
        _onMessageStart(event);
      case MessageUpdateEvent():
        _onMessageUpdate(event);
      case MessageEndEvent():
        _onMessageEnd(event);
      case ToolExecutionStartEvent():
        _onToolStart(event);
      case ToolExecutionUpdateEvent():
        _onToolUpdate(event);
      case ToolExecutionEndEvent():
        _onToolEnd(event);
      case AgentEndEvent():
        _onAgentEnd(event);
      case AgentSettledEvent():
        _onAgentSettled(event);
      default:
        break;
    }
  }

  void _onAgentStart(AgentStartEvent event) {
    running = true;
    errorText = null;
  }

  void _onMessageStart(MessageStartEvent event) {
    // User prompts and tool results are emitted as start + end pairs;
    // project them once, on end.
    if (event.message is! AssistantMessage) return;
    _openAssistant = null;
    streaming = true;
    _applyMessage(event.message, finished: false);
  }

  void _onMessageUpdate(MessageUpdateEvent event) {
    _applyMessage(event.message, finished: false);
    streaming = true;
  }

  void _onMessageEnd(MessageEndEvent event) {
    _applyMessage(event.message, finished: true);
    final message = event.message;
    if (message is AssistantMessage) {
      streaming = false;
      _openAssistant = null;
      if (message.stopReason == StopReason.error) {
        errorText = message.errorMessage ?? 'The model request failed';
      }
    }
  }

  void _onToolStart(ToolExecutionStartEvent event) {
    final args = event.args.cast<String, Object?>();
    final view = AgentActiveToolView(
      toolCallId: event.toolCallId,
      toolName: event.toolName,
      summary: formatAgentToolSummary(event.toolName, args),
      statusBadge: agentViewStatusBadge(AgentViewStatus.running),
      startedAtMs: event.timestamp.millisecondsSinceEpoch,
    );
    _activeTools[event.toolCallId] = view;
    _activeTool = view;
    _upsertToolRow(
      event.toolCallId,
      event.toolName,
      args,
      AgentViewStatus.running,
      event.timestamp,
    );
  }

  void _onToolUpdate(ToolExecutionUpdateEvent event) {
    final index = _toolRows[event.toolCallId];
    if (index != null) {
      _items[index] = _items[index].copyWith(
        detail: _preview(_blocksText(event.partialResult.content)),
      );
    }
  }

  void _onToolEnd(ToolExecutionEndEvent event) {
    _activeTools.remove(event.toolCallId);
    _activeTool = _activeTools.values.isEmpty ? null : _activeTools.values.last;
    final index = _toolRows[event.toolCallId];
    if (index != null) {
      _items[index] = _items[index].copyWith(
        status: event.isError ? AgentViewStatus.error : AgentViewStatus.done,
        detail: _preview(_blocksText(event.result.content)),
      );
    }
  }

  void _onAgentEnd(AgentEndEvent event) {
    streaming = false;
  }

  void _onAgentSettled(AgentSettledEvent event) {
    running = false;
    streaming = false;
    _activeTools.clear();
    _activeTool = null;
    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      if (item.role == AgentViewRole.tool &&
          (item.status == AgentViewStatus.running ||
              item.status == AgentViewStatus.pending)) {
        _items[i] = item.copyWith(status: AgentViewStatus.cancelled);
      }
    }
  }

  void _applyMessage(Message message, {required bool finished}) {
    if (message is UserMessage) {
      _applyUserMessage(message);
    } else if (message is AssistantMessage) {
      _applyAssistantMessage(message, finished: finished);
    } else if (message is ToolResultMessage) {
      _applyToolResultMessage(message);
    }
  }

  void _applyUserMessage(UserMessage message) {
    _items.add(
      _row(
        id: 'user-${++_seq}',
        role: AgentViewRole.user,
        text: _userText(message.content),
        status: AgentViewStatus.done,
        time: message.timestamp,
      ),
    );
    return;
  }

  void _applyAssistantMessage(
    AssistantMessage message, {
    required bool finished,
  }) {
    var id = _assistantRows[message] ?? _openAssistant;
    id ??= 'assistant-${++_seq}';
    _assistantRows[message] = id;
    if (!finished) _openAssistant = id;
    final parts = _splitAssistantContent(message);
    final thinking = parts.thinking;
    final text = parts.text;
    final calls = parts.calls;
    final status = _assistantStatus(message, finished: finished);
    if (thinking.isNotEmpty) {
      _replaceOrAdd(
        '$id-thinking',
        _row(
          id: '$id-thinking',
          role: AgentViewRole.thinking,
          text: thinking.toString(),
          status: status,
          time: message.timestamp,
        ),
      );
    }
    _projectAssistantText(
      id,
      message,
      text: text,
      thinking: thinking,
      calls: calls,
      status: status,
      finished: finished,
    );
    _settleThinkingRow(id, status, finished: finished);
    _projectAssistantToolCalls(calls, message.timestamp);
    return;
  }

  void _applyToolResultMessage(ToolResultMessage message) {
    final index = _toolRows[message.toolCallId];
    final detail = _preview(_blocksText(message.content));
    if (index != null) {
      _items[index] = _items[index].copyWith(
        status: message.isError ? AgentViewStatus.error : AgentViewStatus.done,
        detail: detail,
      );
    } else {
      _upsertToolRow(
        message.toolCallId,
        message.toolName,
        const {},
        message.isError ? AgentViewStatus.error : AgentViewStatus.done,
        message.timestamp,
        detail: detail,
      );
    }
  }

  static _AssistantContentSections _splitAssistantContent(
    AssistantMessage message,
  ) {
    final thinking = StringBuffer();
    final text = StringBuffer();
    final calls = <ToolCall>[];
    for (final block in message.content) {
      if (block is TextContent) {
        text.write(block.text);
      } else if (block is ThinkingContent) {
        if (!block.redacted) thinking.write(block.thinking);
      } else if (block is ToolCall) {
        calls.add(block);
      }
    }
    return (thinking: thinking, text: text, calls: calls);
  }

  static AgentViewStatus _assistantStatus(
    AssistantMessage message, {
    required bool finished,
  }) {
    if (!finished) return AgentViewStatus.streaming;
    if (message.stopReason == StopReason.error) return AgentViewStatus.error;
    if (message.stopReason == StopReason.aborted) {
      return AgentViewStatus.cancelled;
    }
    return AgentViewStatus.done;
  }

  void _projectAssistantText(
    String id,
    AssistantMessage message, {
    required StringBuffer text,
    required StringBuffer thinking,
    required List<ToolCall> calls,
    required AgentViewStatus status,
    required bool finished,
  }) {
    final textIndex = _items.indexWhere((item) => item.id == id);
    if (text.isNotEmpty ||
        textIndex >= 0 ||
        (finished && calls.isEmpty && thinking.isEmpty)) {
      if (text.isNotEmpty || textIndex >= 0 || calls.isEmpty) {
        _replaceOrAdd(
          id,
          _row(
            id: id,
            role: AgentViewRole.assistant,
            text: text.isNotEmpty
                ? text.toString()
                : textIndex >= 0
                ? _items[textIndex].text
                : (message.errorMessage ?? ''),
            status: status,
            time: message.timestamp,
          ),
        );
      }
    }
  }

  void _settleThinkingRow(
    String id,
    AgentViewStatus status, {
    required bool finished,
  }) {
    if (!finished) return;
    final thinkingIndex = _items.indexWhere(
      (item) => item.id == '$id-thinking',
    );
    if (thinkingIndex >= 0 &&
        _items[thinkingIndex].status == AgentViewStatus.streaming) {
      _items[thinkingIndex] = _items[thinkingIndex].copyWith(status: status);
    }
  }

  void _projectAssistantToolCalls(List<ToolCall> calls, DateTime timestamp) {
    for (final call in calls) {
      if (call.id.isEmpty) continue;
      if (!_toolRows.containsKey(call.id)) {
        _upsertToolRow(
          call.id,
          call.name,
          call.arguments.cast<String, Object?>(),
          AgentViewStatus.pending,
          timestamp,
        );
      }
    }
  }

  void _replaceOrAdd(String id, AgentTranscriptItem row) {
    final index = _items.indexWhere((item) => item.id == id);
    if (index >= 0) {
      _items[index] = row;
    } else {
      _items.add(row);
    }
  }

  void _upsertToolRow(
    String toolCallId,
    String toolName,
    Map<String, Object?> args,
    AgentViewStatus status,
    DateTime time, {
    String? detail,
  }) {
    final index = _toolRows[toolCallId];
    if (index != null) {
      final current = _items[index];
      final summary = args.isEmpty && current.toolSummary != null
          ? current.toolSummary!
          : formatAgentToolSummary(toolName, args);
      _items[index] = AgentTranscriptItem(
        id: current.id,
        role: AgentViewRole.tool,
        text: summary,
        status: status,
        statusBadge: agentViewStatusBadge(status),
        timestampMs: current.timestampMs,
        timestampLabel: current.timestampLabel,
        toolName: toolName,
        toolSummary: summary,
        detail: detail ?? current.detail,
      );
      return;
    }
    final summary = formatAgentToolSummary(toolName, args);
    _toolRows[toolCallId] = _items.length;
    _items.add(
      AgentTranscriptItem(
        id: 'tool-$toolCallId',
        role: AgentViewRole.tool,
        text: summary,
        status: status,
        statusBadge: agentViewStatusBadge(status),
        timestampMs: time.millisecondsSinceEpoch,
        timestampLabel: formatAgentViewTime(time),
        toolName: toolName,
        toolSummary: summary,
        detail: detail,
      ),
    );
  }

  AgentTranscriptItem _row({
    required String id,
    required AgentViewRole role,
    required String text,
    required AgentViewStatus status,
    required DateTime time,
  }) {
    PreparedMarkdownDocument? markdown;
    if ((role == AgentViewRole.assistant || role == AgentViewRole.user) &&
        text.isNotEmpty) {
      final parser = _mdParsers.putIfAbsent(id, IncrementalMarkdownParser.new);
      markdown = parser.parse(text);
    }
    return AgentTranscriptItem(
      id: id,
      role: role,
      text: text,
      status: status,
      statusBadge: agentViewStatusBadge(status),
      timestampMs: time.millisecondsSinceEpoch,
      timestampLabel: formatAgentViewTime(time),
      markdown: markdown,
    );
  }

  String _statusLabel() {
    if (pendingInteractions.isNotEmpty) {
      return pendingInteractions.first.kind == 'ask'
          ? 'Waiting for your answer'
          : 'Waiting for approval';
    }
    final tool = _activeTool;
    if (tool != null) return 'Running ${tool.toolName}';
    if (streaming) return 'Streaming...';
    if (running) return 'Thinking...';
    if (errorText != null) return 'Error';
    return 'Idle';
  }

  /// Produces the next snapshot (revision increments on every build).
  AgentViewModel build() => AgentViewModel(
    revision: ++_revision,
    sessionId: sessionId,
    items: List.unmodifiable(_items),
    running: running,
    streaming: streaming,
    statusLabel: _statusLabel(),
    activeTool: _activeTool,
    pendingInteractions: List.unmodifiable(pendingInteractions),
    driveStatus: driveStatus,
    errorText: errorText,
    sessionIds: List.unmodifiable(sessionIds),
  );
}

String _userText(Object content) {
  if (content is String) return content;
  if (content is List) {
    return _blocksText(content.whereType<ContentBlock>().toList());
  }
  return '$content';
}

String _blocksText(List<ContentBlock> blocks) {
  final buffer = StringBuffer();
  for (final block in blocks) {
    if (block is TextContent) {
      buffer.write(block.text);
    } else if (block is ImageContent) {
      buffer.write('[image]');
    }
  }
  return buffer.toString();
}

String _preview(String text) {
  const limit = 400;
  final trimmed = text.trim();
  if (trimmed.length <= limit) return trimmed;
  return '${trimmed.substring(0, limit)}...';
}

/// Coalesces view-model emissions: at most one emission per [window]
/// (16-50 ms), always delivering the latest state. The first change after
/// an idle window is emitted on the next timer tick, never per token.
final class AgentViewCoalescer {
  AgentViewCoalescer({
    required this.build,
    required this.emit,
    this.window = const Duration(milliseconds: 32),
  });

  final AgentViewModel Function() build;

  /// Receives `(next, previousEmitted)`; [previousEmitted] is null before
  /// the first emission.
  final void Function(AgentViewModel next, AgentViewModel? previous) emit;
  final Duration window;

  Timer? _timer;
  bool _dirty = false;
  bool _closed = false;
  AgentViewModel? _last;

  /// Number of emissions so far (diagnostics and tests).
  int emissions = 0;

  AgentViewModel? get lastEmitted => _last;

  /// Marks the view dirty; schedules a coalesced emission.
  void schedule() {
    if (_closed) return;
    _dirty = true;
    _timer ??= Timer(window, flush);
  }

  /// Emits immediately if dirty (run end, explicit snapshot request).
  void flush() {
    _timer?.cancel();
    _timer = null;
    if (_closed || !_dirty) return;
    _dirty = false;
    final next = build();
    final previous = _last;
    _last = next;
    emissions++;
    emit(next, previous);
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
  }
}
