import 'dart:async';
import 'dart:convert';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa_ui/fa_ui.dart' show isFaSystemNoticeContent;
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:path/path.dart' as p;

import 'chat_list_entry.dart';

abstract interface class LocalChatListSource {
  Future<List<ChatListEntry>> load();
}

/// A local source whose backing session state can change between explicit
/// loads. The controller subscribes to [changes] and reloads the projection.
abstract interface class LocalChatListChangeSource
    implements LocalChatListSource {
  Listenable get changes;
}

/// Deterministic local source for controller and widget tests.
typedef _FolderLabel = ({String? name, String? path});

final class StaticChatListAdapter implements LocalChatListSource {
  StaticChatListAdapter(this.entries);

  final List<ChatListEntry> entries;

  @override
  Future<List<ChatListEntry>> load() async => List.of(entries);
}

typedef LocalChatTitleBuilder =
    String Function(String id, DateTime createdAt, bool isSubagent);

/// Per-manager preview state: the stamp-keyed preview cache plus the warm
/// generation guard. Lives on an [Expando] so the cache follows the
/// manager instance — the adapter is recreated on every projection
/// refresh, the manager is not (mirrors the manager's own name cache).
final class _PreviewWarmState {
  final Map<String, String> byStamp = {};
  final Map<String, DateTime?> activityByStamp = {};
  final Map<String, DateTime?> lastActivityById = {};
  final Map<String, String?> lastPreviewById = {};
  int generation = 0;
}

/// Raw message indexes of chat bubbles a user actually sees (same filter as
/// the row preview): user/assistant rows with real text, never tool/system
/// records or `<system-notice>` heartbeats. The unread badge counts these
/// rows only, so an agent's internal tool loop cannot claim «42 unread».
List<int> localVisibleConversationIndexes(List<FahChatMessage> messages) {
  final indexes = <int>[];
  for (var i = 0; i < messages.length; i++) {
    final message = messages[i];
    if (message.role != 'user' && message.role != 'assistant') continue;
    final text = message.content.trim();
    if (text.isEmpty || isFaSystemNoticeContent(text)) continue;
    indexes.add(i);
  }
  return indexes;
}

final _previewWarmStates = Expando<_PreviewWarmState>();

final class _LivePreviewState {
  int count = -1;
  Object? lastMessage;
  String? preview;
}

final _livePreviewStates = Expando<_LivePreviewState>();

/// Issues #2053 — the persisted transcript previews are OFF the first
/// emission: the boot path previously awaited one 128 KiB tail read per
/// persisted session (hundreds of IPC round-trips on the mount env ≈ the
/// reported ~6 s before the Local folders painted). The projection now
/// emits immediately with whatever the stamp cache holds. Only rows that
/// reach the viewport request a bounded fill, which notifies once at
/// completion; offscreen transcripts are never opened. Stamps (size +
/// mtime) key the cache, so a grown visible transcript re-reads once.
/// Projects live + persisted Flutter sessions into messenger rows without
/// opening every session or inventing persisted previews.
final class LocalChatListAdapter implements LocalChatListChangeSource {
  LocalChatListAdapter({
    required this.manager,
    required this.titleBuilder,
    this.sessionInfoNames = const {},
    this.readPersistedNames = true,
    this.namesStore,
    LocalChatPreviewSource? previewReader,
  }) : previewReader = previewReader ?? LocalChatPreviewReader(manager.env);

  final FlutterSessionManager manager;
  final Map<String, String> sessionInfoNames;

  /// False when the host supplies the JSONL-name snapshot used during
  /// projection in [sessionInfoNames]. Visible rows still warm unknown
  /// names through the manager so that host snapshot can refresh.
  final bool readPersistedNames;
  final SessionNamesStore? namesStore;
  final LocalChatTitleBuilder titleBuilder;
  final LocalChatPreviewSource previewReader;

  /// Last index-priced listing used by [warmVisible]. Metadata is cheap;
  /// no transcript content is read until a row reaches the viewport.
  List<SessionMetadata> _lastPersisted = const [];
  Map<String, SessionMetadata> _lastPersistedById = const {};
  Map<String, String> _lastPreviewStampById = const {};
  Set<String> _lastLiveIds = const {};
  Set<String> _lastStreamingLiveIds = const {};

  @override
  Listenable get changes =>
      namesStore == null ? manager : Listenable.merge([manager, namesStore!]);

  @override
  Future<List<ChatListEntry>> load() async {
    // A constructor snapshot can predate a successful delete (and an older
    // async host refresh can finish after a newer one). Always project the
    // fresh manager/store listing so no cached row can resurrect a session.
    // AC5 (#2053): concurrent loads share the manager's ONE listing pass.
    final persisted = await manager.listPersistedSessions();
    final live = manager.sessions;
    final liveIds = live.map((session) => session.id).toSet();
    final persistedById = {
      for (final metadata in persisted) metadata.id: metadata,
    };
    _recordListing(persisted, persistedById, live, liveIds);
    // Names and previews leave BOTH the boot path and the all-corpus
    // background path. Rows render cached/derived values; only the
    // viewport calls [warmVisible] for real transcript/name probes.
    final infoNames = _sessionNames();
    final warm = _previewWarmStates[manager] ??= _PreviewWarmState();
    final entries = <ChatListEntry>[];
    for (final session in live) {
      final entry = _liveEntry(
        session,
        persistedById[session.id],
        infoNames,
        warm,
      );
      if (entry != null) entries.add(entry);
    }
    for (final metadata in persisted) {
      if (liveIds.contains(metadata.id)) continue;
      entries.add(_persistedEntry(metadata, infoNames, warm));
    }
    return entries;
  }

  void _recordListing(
    List<SessionMetadata> persisted,
    Map<String, SessionMetadata> persistedById,
    List<FlutterManagedSession> live,
    Set<String> liveIds,
  ) {
    _lastPersisted = persisted;
    _lastPersistedById = persistedById;
    _lastPreviewStampById = {
      for (final metadata in persisted) metadata.id: _previewStamp(metadata),
    };
    _lastLiveIds = liveIds;
    _lastStreamingLiveIds = {
      for (final session in live)
        if (session.service.isStreaming) session.id,
    };
  }

  ChatListEntry? _liveEntry(
    FlutterManagedSession session,
    SessionMetadata? metadata,
    Map<String, String> infoNames,
    _PreviewWarmState warm,
  ) {
    final preview = _livePreview(session.service);
    // A newly-created own session has no transcript or listing metadata
    // yet. Its in-memory activity stamp would otherwise keep an untitled
    // placeholder at the top of All until the first real message lands.
    if (metadata == null && preview == null) return null;
    final createdAt = metadata?.createdAt ?? session.createdAt;
    final isSubagent = metadata != null && isSubagentSession(metadata);
    final cwd =
        metadata?.cwd ??
        session.service.currentSessionCwd ??
        session.service.env.cwd;
    final folder = _folder(cwd);
    return ChatListEntry(
      id: ChatEntryId.local(session.id),
      kind: ChatListEntryKind.localAgent,
      title: _title(
        session.id,
        createdAt,
        isSubagent,
        infoNames,
        metadata: metadata,
      ),
      createdAt: createdAt,
      lastActivity: metadata == null
          ? session.lastUpdatedAt
          : _activityFor(metadata, warm),
      preview: preview,
      folderName: folder.name,
      folderPath: folder.path,
      unreadCount: 0,
      isStreaming: session.service.isStreaming,
      presence: session.service.isStreaming ? ChatPresence.busy : null,
      parentId: metadata == null ? null : subagentParentId(metadata),
      isSubagent: isSubagent,
      localMessageCount: session.service.messages.length,
      localVisibleMessageIndexes: localVisibleConversationIndexes(
        session.service.messages,
      ),
    );
  }

  ChatListEntry _persistedEntry(
    SessionMetadata metadata,
    Map<String, String> infoNames,
    _PreviewWarmState warm,
  ) {
    final isSubagent = isSubagentSession(metadata);
    final cached = warm.byStamp[_lastPreviewStampById[metadata.id]];
    if (cached != null) warm.lastPreviewById[metadata.id] = cached;
    final folder = _folder(metadata.cwd);
    return ChatListEntry(
      id: ChatEntryId.local(metadata.id),
      kind: ChatListEntryKind.localAgent,
      title: _title(
        metadata.id,
        metadata.createdAt,
        isSubagent,
        infoNames,
        metadata: metadata,
      ),
      createdAt: metadata.createdAt,
      lastActivity: _activityFor(metadata, warm),
      // '' caches "no preview" — both surface as null to the row.
      preview: (cached == null || cached.isEmpty) ? null : cached,
      folderName: folder.name,
      folderPath: folder.path,
      unreadCount: 0,
      parentId: subagentParentId(metadata),
      isSubagent: isSubagent,
    );
  }

  Map<String, String> _sessionNames() {
    final jsonlNames = readPersistedNames
        ? manager.knownSessionNames
        : const <String, String>{};
    if (jsonlNames.isEmpty) return sessionInfoNames;
    if (sessionInfoNames.isEmpty) return jsonlNames;
    return {...jsonlNames, ...sessionInfoNames};
  }

  /// Warms decorations for rows that actually reached the viewport.
  /// Repeated builds are served by the managers' positive/negative caches;
  /// live sessions already have an in-memory preview and are not re-read.
  Future<void> warmVisible(Iterable<String> sessionIds) async {
    final selected = <SessionMetadata>[];
    final previewMisses = <SessionMetadata>[];
    final activityMisses = <SessionMetadata>[];
    final warm = _previewWarmStates[manager] ??= _PreviewWarmState();
    for (final id in sessionIds) {
      final metadata = _lastPersistedById[id];
      if (metadata == null) continue;
      selected.add(metadata);
      final stamp = _lastPreviewStampById[id] ?? _previewStamp(metadata);
      // A live session that is streaming owns its file and grows it on every
      // step: re-reading its tail and repainting the whole list for each
      // stamp change was the «UI hangs while another session works» loop.
      final streamingLive = _lastStreamingLiveIds.contains(id);
      if (!_lastLiveIds.contains(id) && warm.byStamp[stamp] == null) {
        previewMisses.add(metadata);
      }
      if (!streamingLive && !warm.activityByStamp.containsKey(stamp)) {
        activityMisses.add(metadata);
      }
    }
    if (selected.isEmpty) return;
    final previewBefore = {
      for (final metadata in previewMisses)
        metadata.id: warm.lastPreviewById[metadata.id],
    };
    final activityBefore = {
      for (final metadata in activityMisses)
        metadata.id: warm.lastActivityById[metadata.id],
    };
    await Future.wait([
      manager.warmSessionNames(selected),
      if (previewMisses.isNotEmpty) _warmPreviews(warm, previewMisses),
      if (activityMisses.isNotEmpty) _warmActivities(warm, activityMisses),
      manager.warmSubagentParents(selected, allSessions: _lastPersisted),
    ]);
    // Notify only when a warmed value actually changed: an identical
    // background fill must not re-enter the shell's manager listener loop.
    final changed =
        previewMisses.any(
          (metadata) =>
              (warm.lastPreviewById[metadata.id] ?? '') !=
              (previewBefore[metadata.id] ?? ''),
        ) ||
        activityMisses.any(
          (metadata) =>
              warm.lastActivityById[metadata.id] != activityBefore[metadata.id],
        );
    if (changed) manager.notifySessionListeners();
  }

  /// The cache key for one persisted session: id + file stamp, so a grown
  /// or rewritten transcript re-reads exactly once.
  static String _previewStamp(SessionMetadata metadata) =>
      '${metadata.id}:${metadata.sizeBytes ?? -1}:'
      '${metadata.lastUpdatedAt?.millisecondsSinceEpoch ?? 0}';

  /// Canonical chat activity is the newest REAL user/assistant message.
  /// File mtime is deliberately excluded: two devices hydrate the same
  /// remote transcript at different local times. The id cache survives a
  /// file-stamp change while its bounded tail refresh is still in flight.
  DateTime _activityFor(SessionMetadata metadata, _PreviewWarmState warm) =>
      warm.activityByStamp[_lastPreviewStampById[metadata.id] ??
          _previewStamp(metadata)] ??
      warm.lastActivityById[metadata.id] ??
      metadata.lastMessageAt ??
      metadata.createdAt;

  Future<void> _warmActivities(
    _PreviewWarmState warm,
    List<SessionMetadata> pending,
  ) async {
    final enriched = await manager.withLastMessages(pending);
    for (final metadata in enriched) {
      final stamp =
          _lastPreviewStampById[metadata.id] ?? _previewStamp(metadata);
      final at = metadata.lastMessageAt;
      warm.activityByStamp[stamp] = at;
      // Never erase a known transcript time with a failed tail probe.
      if (at != null) warm.lastActivityById[metadata.id] = at;
    }
  }

  /// The bounded background preview fill (4 at a time, mirroring the
  /// manager's name fill): caches every landed read under its file stamp
  /// and notifies ONCE at completion so the rows repaint through
  /// [changes]. A newer fill supersedes an older one's remaining probes.
  Future<void> _warmPreviews(
    _PreviewWarmState warm,
    List<SessionMetadata> pending,
  ) async {
    final generation = ++warm.generation;
    final stopwatch = Stopwatch()..start();
    var filled = 0;
    var next = 0;
    Future<void> worker() async {
      while (next < pending.length && generation == warm.generation) {
        final metadata = pending[next++];
        try {
          final preview = await previewReader.read(metadata);
          if (generation != warm.generation) return;
          warm.byStamp[_lastPreviewStampById[metadata.id] ??
                  _previewStamp(metadata)] =
              preview ?? '';
          warm.lastPreviewById[metadata.id] = preview ?? '';
          if (preview != null && preview.isNotEmpty) filled++;
        } on Object {
          // Broken or unreadable transcript: cache the miss, never break
          // the fill.
          warm.byStamp[_lastPreviewStampById[metadata.id] ??
                  _previewStamp(metadata)] =
              '';
          warm.lastPreviewById[metadata.id] = '';
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 4 && i < pending.length; i++) worker(),
    ]);
    if (generation != warm.generation) return;
    AppLog.i(
      'chats',
      'local previews: $filled/${pending.length} filled in '
          '${stopwatch.elapsedMilliseconds}ms',
    );
  }

  String _title(
    String id,
    DateTime createdAt,
    bool isSubagent,
    Map<String, String> infoNames, {
    SessionMetadata? metadata,
  }) {
    final persistedName = namesStore?.titleFor(id) ?? infoNames[id];
    if (persistedName != null && persistedName.trim().isNotEmpty) {
      return persistedName;
    }
    if (isSubagent && metadata != null) {
      // The terminal/task identity is the human name for a delegated agent.
      // Never replace it with the transcript UUID when no session_info name
      // exists yet (the JSONL name fill is intentionally asynchronous).
      for (final key in const ['id', 'name', 'displayName']) {
        final value = metadata.metadata?[key];
        final candidate = value is String ? value.trim() : null;
        if (candidate != null &&
            candidate.isNotEmpty &&
            candidate != id &&
            !_uuidPattern.hasMatch(candidate)) {
          return candidate;
        }
      }
    }
    return _derivedTitle(id, createdAt, isSubagent);
  }

  String _derivedTitle(String id, DateTime createdAt, bool isSubagent) {
    final derived = titleBuilder(id, createdAt, isSubagent).trim();
    return derived.isNotEmpty ? derived : _idTitle(id, isSubagent);
  }

  static String _idTitle(String id, bool isSubagent) =>
      isSubagent && id.length > 8 ? id.substring(0, 8) : id;

  static final RegExp _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static _FolderLabel _folder(String? cwd) {
    if (cwd == null || cwd.isEmpty) return (name: null, path: null);
    final name = p.basename(cwd);
    if (name.isEmpty || name == '/' || name == '.') {
      return (name: null, path: null);
    }
    return (name: name, path: cwd);
  }

  String? _livePreview(AgentService service) {
    final messages = service.messages;
    final state = _livePreviewStates[service] ??= _LivePreviewState();
    final last = messages.isEmpty ? null : messages.last;
    if (state.count == messages.length && identical(state.lastMessage, last)) {
      return state.preview;
    }
    state
      ..count = messages.length
      ..lastMessage = last
      ..preview = null;
    for (final message in messages.reversed) {
      if (message.role != 'user' && message.role != 'assistant') continue;
      final text = message.content.trim();
      if (text.isEmpty || isFaSystemNoticeContent(text)) continue;
      state.preview = text;
      break;
    }
    return state.preview;
  }
}

/// Reads one persisted session's transcript tail preview. The seam behind
/// [LocalChatPreviewReader] so tests can gate/count reads.
abstract interface class LocalChatPreviewSource {
  Future<String?> read(SessionMetadata metadata);
}

/// Reads only the persisted transcript tail when the filesystem supports
/// ranges. A truncated/encrypted/unknown record produces no preview, never a
/// synthetic "last message".
final class LocalChatPreviewReader implements LocalChatPreviewSource {
  LocalChatPreviewReader(this.env, {this.tailBytes = 128 * 1024});

  final ExecutionEnv env;
  final int tailBytes;

  @override
  Future<String?> read(SessionMetadata metadata) async {
    try {
      final tail = await _readTail(metadata);
      return tail == null ? null : _previewFromTail(tail);
    } on Object {
      return null;
    }
  }

  Future<_TranscriptTail?> _readTail(SessionMetadata metadata) async {
    final env = this.env;
    final ranged = env is RangedReadFileSystem
        ? env as RangedReadFileSystem
        : null;
    final tail = ranged == null
        ? null
        : await _readRangedTail(ranged, metadata);
    return tail ?? await _readFullTail(metadata);
  }

  Future<_TranscriptTail?> _readRangedTail(
    RangedReadFileSystem ranged,
    SessionMetadata metadata,
  ) async {
    final info = (await env.fileInfo(metadata.path)).valueOrNull;
    if (info == null) return null;
    final start = (info.size - tailBytes).clamp(0, info.size);
    final bytes = (await ranged.readRange(
      metadata.path,
      start,
      info.size,
    )).valueOrNull;
    if (bytes == null) return null;
    return _TranscriptTail(
      utf8.decode(bytes, allowMalformed: true),
      skipPartialFirstLine: start > 0,
    );
  }

  Future<_TranscriptTail?> _readFullTail(SessionMetadata metadata) async {
    final text = (await env.readTextFile(metadata.path)).valueOrNull;
    return text == null ? null : _TranscriptTail(text);
  }

  static String? _previewFromTail(_TranscriptTail tail) {
    if (tail.text.isEmpty) return null;
    return _previewFromLines(_tailLines(tail).reversed);
  }

  static List<String> _tailLines(_TranscriptTail tail) {
    final lines = const LineSplitter().convert(tail.text);
    return tail.skipPartialFirstLine && lines.isNotEmpty
        ? lines.sublist(1)
        : lines;
  }

  static String? _previewFromLines(Iterable<String> lines) {
    for (final line in lines) {
      final preview = _linePreview(line);
      if (preview != null) return preview;
    }
    return null;
  }

  static String? _linePreview(String line) {
    try {
      if (line.trim().isEmpty) return null;
      return _decodedLinePreview(line);
    } on Object {
      // Ignore non-message/torn tail lines and keep looking backwards.
      return null;
    }
  }

  static String? _decodedLinePreview(String line) {
    final message = _decodeMessage(line);
    return message == null ? null : _messagePreview(message);
  }

  static Message? _decodeMessage(String line) {
    final decoded = jsonDecode(line);
    if (decoded is! Map<String, dynamic>) return null;
    final record = SessionRecord.fromJson(decoded);
    if (record is! MessageRecord) return null;
    return _conversationMessage(record.message);
  }

  static Message? _conversationMessage(Message message) =>
      message is UserMessage || message is AssistantMessage ? message : null;

  static String? _messagePreview(Message message) {
    final (_, firstText) = AgentService.tailMessagePairs([message], 1).first;
    final preview = firstText.trim();
    // System notices are agent bookkeeping, not the conversation's last
    // human-readable reply. Keep walking the persisted tail.
    return preview.isNotEmpty && !isFaSystemNoticeContent(preview)
        ? preview
        : null;
  }
}

final class _TranscriptTail {
  const _TranscriptTail(this.text, {this.skipPartialFirstLine = false});

  final String text;
  final bool skipPartialFirstLine;
}
