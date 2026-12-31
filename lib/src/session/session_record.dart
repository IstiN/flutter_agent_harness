/// The JSONL session record model: the append-only tree of entries that
/// makes up a session, plus the file header.
///
/// Ported from pi-mono `packages/agent/src/harness/types.ts`
/// (`SessionTreeEntry` union) and `harness/session/jsonl-storage.ts`
/// (`SessionHeader`). A session file is a header line
/// (`{"type":"session","version":3,...}`) followed by one JSON record per
/// line; records form a tree through [SessionRecord.parentId], and `leaf`
/// records mark navigation of the active branch.
library;

import '../context.dart';
import '../types.dart';
import 'record_quarantine.dart';

/// The session header — always the first line of a JSONL session file.
///
/// Ported from pi's `SessionHeader` (version 3).
final class SessionHeader {
  /// Creates a [SessionHeader].
  const SessionHeader({
    required this.id,
    required this.timestamp,
    required this.cwd,
    this.parentSessionPath,
    this.metadata,
    this.timestampDegraded = false,
  });

  /// On-disk format version. Only version 3 is supported.
  static const version = 3;

  /// Format marker written into every segment header once a session has
  /// been rotated (gh-1077): a rotated session is a new on-disk format
  /// for pre-rotation builds — they read only the primary and either
  /// crash on the severed parent chain or silently miss the archived
  /// records. The marker (identical record format, higher version) makes
  /// an older build fail at header parse with a clear "unsupported
  /// session version" instead. This build accepts both [version] and
  /// [rotatedVersion].
  static const rotatedVersion = 4;

  /// Unique session id.
  final String id;

  /// When the session was created.
  ///
  /// A header whose persisted timestamp failed the strict decode
  /// degrades to the epoch placeholder and carries
  /// [timestampDegraded] — the session still opens (gh-2178 E1: the
  /// file's line 1 can be poison too).
  final DateTime timestamp;

  /// Whether [timestamp] is the decode placeholder for a persisted value
  /// that failed the strict parse (gh-2178).
  final bool timestampDegraded;

  /// Working directory the session belongs to.
  final String cwd;

  /// Path of the session this one was forked from, if any.
  final String? parentSessionPath;

  /// Free-form application metadata.
  final Map<String, dynamic>? metadata;

  /// Serializes to the header JSON line (without the trailing newline).
  Map<String, dynamic> toJson() => {
    'type': 'session',
    'version': version,
    'id': id,
    'timestamp': timestamp.toIso8601String(),
    'cwd': cwd,
    if (parentSessionPath != null) 'parentSession': parentSessionPath,
    if (metadata != null) 'metadata': metadata,
  };

  /// Deserializes and validates a header JSON map.
  ///
  /// Throws [FormatException] on any invalid field, mirroring pi's
  /// `parseHeaderLine` validation.
  factory SessionHeader.fromJson(Map<String, dynamic> json) {
    FormatException invalid(String message) =>
        FormatException('Invalid session header: $message');
    if (json['type'] != 'session') {
      throw invalid('first line is not a valid session header');
    }
    final headerVersion = json['version'];
    if (headerVersion != version && headerVersion != rotatedVersion) {
      throw invalid('unsupported session version');
    }
    if (json['id'] is! String || (json['id'] as String).isEmpty) {
      throw invalid('session header is missing id');
    }
    if (json['timestamp'] is! String || (json['timestamp'] as String).isEmpty) {
      throw invalid('session header is missing timestamp');
    }
    if (json['cwd'] is! String || (json['cwd'] as String).isEmpty) {
      throw invalid('session header is missing cwd');
    }
    final parentSession = json['parentSession'];
    if (parentSession != null && parentSession is! String) {
      throw invalid('session header parentSession must be a string');
    }
    final metadata = json['metadata'];
    if (metadata != null && metadata is! Map<String, dynamic>) {
      throw invalid('session header metadata must be an object');
    }
    final decodedTimestamp = parseRecordTimestamp(json['timestamp'] as String);
    return SessionHeader(
      id: json['id'] as String,
      timestamp: decodedTimestamp.value,
      cwd: json['cwd'] as String,
      parentSessionPath: parentSession as String?,
      metadata: metadata as Map<String, dynamic>?,
      timestampDegraded: decodedTimestamp.degraded,
    );
  }
}

/// One entry in the append-only session tree.
///
/// Sealed counterpart of pi's `SessionTreeEntry` discriminated union. Every
/// record has a unique [id], an optional [parentId] forming the tree, and a
/// [timestamp]. Dispatch on the concrete type (or [type]) to read the
/// payload.
sealed class SessionRecord {
  /// Creates a [SessionRecord].
  const SessionRecord({
    required this.id,
    required this.parentId,
    required this.timestamp,
    this.timestampDegraded = false,
  });

  /// The type discriminator written to JSON (pi's `type` field).
  String get type;

  /// Unique record id (short random id generated by the storage).
  final String id;

  /// Id of the parent record, or `null` for a tree root.
  final String? parentId;

  /// When the record was created.
  ///
  /// A record whose persisted timestamp failed the strict decode (the
  /// gh-2178 incident: `"2026-11-13T14:35:18.fZ"` from a hand-appended
  /// foreign record) degrades to the epoch placeholder instead of
  /// throwing the FormatException that bricked every turn.
  final DateTime timestamp;

  /// Whether [timestamp] is the decode placeholder for a persisted value
  /// that failed the strict parse (gh-2178). A degraded record is
  /// QUARANTINED: excluded from context building and branch walks
  /// (treated as absent — its children stay usable), while the file
  /// keeps its bytes byte-verbatim. The flag is decode-time metadata
  /// only: [toJson] never emits it, so the file format is unchanged.
  final bool timestampDegraded;

  /// Serializes to a JSON map with the `type` discriminator (pi shape).
  Map<String, dynamic> toJson() => {
    'type': type,
    'id': id,
    'parentId': parentId,
    'timestamp': timestamp.toIso8601String(),
    ...payloadJson(),
  };

  /// Type-specific fields merged into [toJson] by subclasses.
  Map<String, dynamic> payloadJson();

  /// Deserializes a record JSON map, dispatching on `type`.
  ///
  /// Throws [FormatException] for unknown types or invalid base fields,
  /// mirroring pi's `parseEntryLine` validation.
  factory SessionRecord.fromJson(Map<String, dynamic> json) {
    FormatException invalid(String message) =>
        FormatException('Invalid session record: $message');
    final type = json['type'];
    if (type is! String) throw invalid('missing entry type');
    final id = json['id'];
    if (id is! String || id.isEmpty) throw invalid('missing entry id');
    final parentId = json['parentId'];
    if (parentId != null && parentId is! String) {
      throw invalid('invalid parentId');
    }
    final timestampRaw = json['timestamp'];
    if (timestampRaw is! String || timestampRaw.isEmpty) {
      throw invalid('missing timestamp');
    }
    // gh-2178: the ONLY timestamp decode of persisted record bytes —
    // strict-first, epoch placeholder + degraded on failure, never
    // throws. Degraded records quarantine (see [timestampDegraded]).
    final decodedTimestamp = parseRecordTimestamp(timestampRaw);
    final timestamp = decodedTimestamp.value;
    final degraded = decodedTimestamp.degraded;
    return switch (type) {
      'message' => MessageRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        message: messageFromJson(
          (json['message'] as Map?)?.cast<String, dynamic>() ??
              const <String, dynamic>{},
        ),
      ),
      'thinking_level_change' => ThinkingLevelChangeRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        thinkingLevel: json['thinkingLevel'] as String? ?? 'off',
      ),
      'model_change' => ModelChangeRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        provider: json['provider'] as String? ?? '',
        modelId: json['modelId'] as String? ?? '',
        baseUrl: json['baseUrl'] as String?,
        customProvider: json['customProvider'] as String?,
      ),
      'active_tools_change' => ActiveToolsChangeRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        activeToolNames: [
          for (final name in (json['activeToolNames'] as List?) ?? const [])
            name as String,
        ],
      ),
      'compaction' => CompactionRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        summary: json['summary'] as String? ?? '',
        firstKeptEntryId: json['firstKeptEntryId'] as String? ?? '',
        tokensBefore: json['tokensBefore'] as int? ?? 0,
        details: json['details'],
        fromHook: json['fromHook'] as bool?,
      ),
      'branch_summary' => BranchSummaryRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        fromId: json['fromId'] as String? ?? '',
        summary: json['summary'] as String? ?? '',
        details: json['details'],
        fromHook: json['fromHook'] as bool?,
      ),
      'custom' => CustomRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        customType: json['customType'] as String? ?? '',
        data: json['data'],
      ),
      'checkpoint' => CheckpointRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        messageCount: json['messageCount'] as int? ?? 0,
        goal: json['goal'] as String?,
      ),
      'custom_message' => CustomMessageRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        customType: json['customType'] as String? ?? '',
        content: _parseCustomMessageContent(json['content']),
        display: json['display'] as bool? ?? false,
        details: json['details'],
      ),
      'label' => LabelRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        targetId: json['targetId'] as String? ?? '',
        label: json['label'] as String?,
      ),
      'session_info' => SessionInfoRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        name: json['name'] as String?,
      ),
      'session_archived' => SessionArchivedRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        archived: json['archived'] as bool? ?? false,
      ),
      'hidden_range' => HiddenRangeRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        recordIds: [
          for (final recordId in (json['recordIds'] as List?) ?? const [])
            recordId as String,
        ],
        // GOAL #2394: additive named keys only — an older reader ignores
        // both (and never wrote them).
        labels: {
          for (final entry
              in (json['labels'] as Map?)?.entries ??
                  const Iterable<MapEntry<dynamic, dynamic>>.empty())
            if (entry.key is String && entry.value is String)
              entry.key as String: entry.value as String,
        },
        consolidated: json['consolidated'] == true,
      ),
      'compact_checkpoint' => CompactCheckpointRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        firstRecordId: json['firstRecordId'] as String? ?? '',
        lastRecordId: json['lastRecordId'] as String? ?? '',
        text: json['text'] as String? ?? '',
        coversRecordIds: [
          for (final recordId in (json['coversRecordIds'] as List?) ?? const [])
            recordId as String,
        ],
        flattenedRecordIds: [
          for (final recordId
              in (json['flattenedRecordIds'] as List?) ?? const [])
            recordId as String,
        ],
        // GOAL #2394: the layout discriminator (absent → in place).
        layout: json['layout'] as String?,
      ),
      'segment_pin' => SegmentPinRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        recordIds: [
          for (final recordId in (json['recordIds'] as List?) ?? const [])
            recordId as String,
        ],
        pinned: json['pinned'] as bool? ?? false,
      ),
      'leaf' => LeafRecord(
        id: id,
        parentId: parentId as String?,
        timestamp: timestamp,
        timestampDegraded: degraded,
        targetId: json['targetId'] as String?,
      ),
      _ => throw invalid('unknown entry type: $type'),
    };
  }
}

Object _parseCustomMessageContent(Object? content) {
  if (content is String) return content;
  return [
    for (final block in (content as List?) ?? const [])
      ContentBlock.fromJson((block as Map).cast<String, dynamic>()),
  ];
}

/// A conversation message appended to the tree.
///
/// Ported from pi's `MessageEntry`.
final class MessageRecord extends SessionRecord {
  /// Creates a [MessageRecord].
  const MessageRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.message,
  });

  /// The conversation message (user, assistant, or tool result).
  final Message message;

  @override
  String get type => 'message';

  @override
  Map<String, dynamic> payloadJson() => {'message': message.toJson()};
}

/// Records a change of the model's thinking level.
///
/// Ported from pi's `ThinkingLevelChangeEntry`.
final class ThinkingLevelChangeRecord extends SessionRecord {
  /// Creates a [ThinkingLevelChangeRecord].
  const ThinkingLevelChangeRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.thinkingLevel,
  });

  /// The new thinking level (e.g. `off`, `low`, `high`).
  final String thinkingLevel;

  @override
  String get type => 'thinking_level_change';

  @override
  Map<String, dynamic> payloadJson() => {'thinkingLevel': thinkingLevel};
}

/// Records a change of the active model.
///
/// Ported from pi's `ModelChangeEntry`. [baseUrl]/[customProvider] pin
/// the serving endpoint and saved custom-provider entry (gh-1000): a
/// session restore re-resolves onto THAT entry instead of re-matching by
/// model id. Both are optional — records written before gh-1000 restore
/// with today's endpoint-keyed behavior.
final class ModelChangeRecord extends SessionRecord {
  /// Creates a [ModelChangeRecord].
  const ModelChangeRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.provider,
    required this.modelId,
    this.baseUrl,
    this.customProvider,
  });

  /// The provider id (e.g. `anthropic`).
  final String provider;

  /// The model id.
  final String modelId;

  /// The endpoint base URL the model was served from (null = catalog
  /// default).
  final String? baseUrl;

  /// The saved custom-provider entry name that supplied the key (null =
  /// none or a pre-gh-1000 record).
  final String? customProvider;

  @override
  String get type => 'model_change';

  @override
  Map<String, dynamic> payloadJson() => {
    'provider': provider,
    'modelId': modelId,
    'baseUrl': ?baseUrl,
    'customProvider': ?customProvider,
  };
}

/// Records a change of the active tool set.
///
/// Ported from pi's `ActiveToolsChangeEntry`.
final class ActiveToolsChangeRecord extends SessionRecord {
  /// Creates an [ActiveToolsChangeRecord].
  const ActiveToolsChangeRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.activeToolNames,
  });

  /// Names of the tools active from this point on.
  final List<String> activeToolNames;

  @override
  String get type => 'active_tools_change';

  @override
  Map<String, dynamic> payloadJson() => {'activeToolNames': activeToolNames};
}

/// Marks a compaction point: [summary] replaces everything before
/// [firstKeptEntryId] when the context is rebuilt.
///
/// Ported from pi's `CompactionEntry`. Written by the compaction pipeline
/// (a later phase); the record type is defined here so the tree and context
/// projection already understand it.
final class CompactionRecord extends SessionRecord {
  /// Creates a [CompactionRecord].
  const CompactionRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.summary,
    required this.firstKeptEntryId,
    required this.tokensBefore,
    this.details,
    this.fromHook,
  });

  /// LLM-generated summary of the compacted history.
  final String summary;

  /// Id of the first record kept verbatim after the summary.
  final String firstKeptEntryId;

  /// Token count of the context before compaction.
  final int tokensBefore;

  /// Optional structured details (e.g. file operations performed).
  final Object? details;

  /// Whether the compaction was triggered by a hook rather than the loop.
  final bool? fromHook;

  @override
  String get type => 'compaction';

  @override
  Map<String, dynamic> payloadJson() => {
    'summary': summary,
    'firstKeptEntryId': firstKeptEntryId,
    'tokensBefore': tokensBefore,
    if (details != null) 'details': details,
    if (fromHook != null) 'fromHook': fromHook,
  };
}

/// Marks records hidden in place by the structured compaction engine
/// (issue #148, pass 1). Hiding is lossless: the referenced records stay in
/// the session file and project into context as one-line placeholder
/// markers at their original position, expandable on demand via
/// `compact_expand`.
///
/// State is expressed over stable record ids — NEVER over positions or
/// derived indexes (AC3 of #148: the stored state model is position-free;
/// the short numeric ids the model sees are computed at render time from
/// the append-only file order).
final class HiddenRangeRecord extends SessionRecord {
  /// Creates a [HiddenRangeRecord].
  const HiddenRangeRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.recordIds,
    this.labels = const {},
    this.consolidated = false,
  });

  /// The ids of the records hidden by this event (stable session ids).
  final List<String> recordIds;

  /// GOAL #2394 (D3/AC18): the model's hide label — SANITIZED, one line,
  /// ≤ 48 chars — per CARRIER record id. Additive: written only when
  /// non-empty, never backfilled, ignored by older readers; never a
  /// message of its own.
  final Map<String, String> labels;

  /// GOAL #2394 (D5/AC9): the range renders as ONE marker at its carrier
  /// (`m142 <label> [expand 142-143]`) instead of a marker per record.
  /// Additive: `false` on every pre-#2394 record (per-record markers).
  final bool consolidated;

  @override
  String get type => 'hidden_range';

  @override
  Map<String, dynamic> payloadJson() => {
    'recordIds': recordIds,
    if (labels.isNotEmpty) 'labels': labels,
    if (consolidated) 'consolidated': true,
  };
}

/// A text checkpoint the structured compaction engine compacts a range
/// into (issue #148, pass 2). The checkpoint's text replaces the range in
/// the context projection, but every segment it covers stays listed with
/// its expand id — nothing becomes unreachable (the anti-#81 pin).
final class CompactCheckpointRecord extends SessionRecord {
  /// Creates a [CompactCheckpointRecord].
  const CompactCheckpointRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.firstRecordId,
    required this.lastRecordId,
    required this.text,
    required this.coversRecordIds,
    required this.flattenedRecordIds,
    this.layout,
  });

  /// Id of the first record in the compacted range (inclusive).
  final String firstRecordId;

  /// Id of the last record in the compacted range (inclusive).
  final String lastRecordId;

  /// The LLM-generated checkpoint text.
  final String text;

  /// Every record id the checkpoint replaces — hidden segments, inner
  /// checkpoints, and newly swallowed records alike. Written as ranges at
  /// render time; stored as stable record ids.
  final List<String> coversRecordIds;

  /// Inner checkpoints whose text was folded into this one by the depth
  /// cap (issue #148 D5: nesting depth ≤ 4, flattening merges the deepest
  /// level's text and covers transitively). Those records stop counting
  /// for nesting depth — they are dead nodes in the checkpoint DAG.
  final List<String> flattenedRecordIds;

  /// GOAL #2394 (D5/AC9): where the checkpoint renders. `null` (every
  /// pre-#2394 record) = IN PLACE, at the range's first visible record,
  /// as today; [compactCheckpointLayoutTail] = the range's start carries
  /// only the `[expand a-b]` pointer and the text rides THIS record's own
  /// position (the tail at run time). Additive discriminator — no new
  /// record kind (an older binary still renders the text in place).
  final String? layout;

  @override
  String get type => 'compact_checkpoint';

  @override
  Map<String, dynamic> payloadJson() => {
    'firstRecordId': firstRecordId,
    'lastRecordId': lastRecordId,
    'text': text,
    'coversRecordIds': coversRecordIds,
    'flattenedRecordIds': flattenedRecordIds,
    if (layout != null) 'layout': layout,
  };
}

/// The `CompactCheckpointRecord.layout` of a GOAL #2394 hand-over
/// checkpoint: text at the record's own (tail) position.
const String compactCheckpointLayoutTail = 'tail';

/// Per-segment pin state for the second compaction tier (issue #1379): a
/// pinned segment is immune to every hide path — the judge's picks, the
/// deterministic fallback, LRU re-hide after expansion, and agent-initiated
/// hides alike — and is never swallowed by a checkpoint range. `pinned:
/// false` is the unpin event; replay applies pin records in file order, so
/// the last one per record wins.
///
/// Recorded like every structured-state record: stable record ids, never
/// positions or derived indexes.
final class SegmentPinRecord extends SessionRecord {
  /// Creates a [SegmentPinRecord].
  const SegmentPinRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.recordIds,
    required this.pinned,
  });

  /// The ids of the records whose pin state this event sets.
  final List<String> recordIds;

  /// Whether the records become pinned (`true`) or released (`false`).
  final bool pinned;

  @override
  String get type => 'segment_pin';

  @override
  Map<String, dynamic> payloadJson() => {
    'recordIds': recordIds,
    'pinned': pinned,
  };
}

/// Marks a branch the conversation navigated away from, with an optional
/// [summary] projected into the context of the new branch.
///
/// Ported from pi's `BranchSummaryEntry`.
final class BranchSummaryRecord extends SessionRecord {
  /// Creates a [BranchSummaryRecord].
  const BranchSummaryRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.fromId,
    required this.summary,
    this.details,
    this.fromHook,
  });

  /// Id of the record the conversation returned to.
  final String fromId;

  /// Summary of the abandoned branch (empty when none was generated).
  final String summary;

  /// Optional structured details.
  final Object? details;

  /// Whether the navigation was triggered by a hook.
  final bool? fromHook;

  @override
  String get type => 'branch_summary';

  @override
  Map<String, dynamic> payloadJson() => {
    'fromId': fromId,
    'summary': summary,
    if (details != null) 'details': details,
    if (fromHook != null) 'fromHook': fromHook,
  };
}

/// Marks a self-service context checkpoint created by the `checkpoint` tool
/// so a later `rewind` can collapse the exploratory detour into a report.
///
/// Ported from oh-my-pi's checkpoint feature (`packages/coding-agent/src/
/// tools/checkpoint.ts`), where the mark is in-memory only; here the mark is
/// a tree record so it survives in the session log. The record anchors the
/// branch point: [messageCount] is the in-memory transcript length at the
/// mark (AFTER the checkpoint tool result was appended, omp semantics), and
/// the record's own [id] is the session-tree anchor the rewind navigates
/// back to. The record itself projects to nothing in model context.
final class CheckpointRecord extends SessionRecord {
  /// Creates a [CheckpointRecord].
  const CheckpointRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.messageCount,
    this.goal,
  });

  /// In-memory message count at the checkpoint (the rewind prune anchor).
  final int messageCount;

  /// Optional investigation goal text given by the model.
  final String? goal;

  @override
  String get type => 'checkpoint';

  @override
  Map<String, dynamic> payloadJson() => {
    'messageCount': messageCount,
    if (goal != null) 'goal': goal,
  };
}

/// An application-defined record that is omitted from model context by
/// default.
///
/// Ported from pi's `CustomEntry`.
final class CustomRecord extends SessionRecord {
  /// Creates a [CustomRecord].
  const CustomRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.customType,
    this.data,
  });

  /// Application-defined discriminator.
  final String customType;

  /// Application-defined payload.
  final Object? data;

  @override
  String get type => 'custom';

  @override
  Map<String, dynamic> payloadJson() => {
    'customType': customType,
    if (data != null) 'data': data,
  };
}

/// An application-defined record that projects into model context as a user
/// message.
///
/// Ported from pi's `CustomMessageEntry`.
final class CustomMessageRecord extends SessionRecord {
  /// Creates a [CustomMessageRecord].
  const CustomMessageRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.customType,
    required this.content,
    required this.display,
    this.details,
  });

  /// Application-defined discriminator.
  final String customType;

  /// Message content: a [String] or a `List<ContentBlock>` of
  /// [TextContent]/[ImageContent].
  final Object content;

  /// Whether the message is shown in the UI (does not affect context).
  final bool display;

  /// Optional structured details.
  final Object? details;

  @override
  String get type => 'custom_message';

  @override
  Map<String, dynamic> payloadJson() => {
    'customType': customType,
    'content': content is String
        ? content
        : [for (final block in content as List<ContentBlock>) block.toJson()],
    'display': display,
    if (details != null) 'details': details,
  };
}

/// Attaches (or removes, when [label] is null) a human-readable label to
/// another record, e.g. a bookmark in the tree UI.
///
/// Ported from pi's `LabelEntry`.
final class LabelRecord extends SessionRecord {
  /// Creates a [LabelRecord].
  const LabelRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.targetId,
    this.label,
  });

  /// Id of the record being labeled.
  final String targetId;

  /// The label text; `null` (or empty/whitespace) removes the label.
  final String? label;

  @override
  String get type => 'label';

  @override
  Map<String, dynamic> payloadJson() => {
    'targetId': targetId,
    if (label != null) 'label': label,
  };
}

/// Records session-level information such as a display name.
///
/// Ported from pi's `SessionInfoEntry` (legacy `session_info` type name
/// kept for compatibility).
final class SessionInfoRecord extends SessionRecord {
  /// Creates a [SessionInfoRecord].
  const SessionInfoRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    this.name,
  });

  /// Display name of the session.
  final String? name;

  @override
  String get type => 'session_info';

  @override
  Map<String, dynamic> payloadJson() => {if (name != null) 'name': name};
}

/// Marks the session archived (or restored) — the gh-2864 reversible,
/// cross-host list-visibility flag.
///
/// Appended to the session JSONL like `session_info`: the NEWEST
/// `session_archived` record decides (append-only, newest-wins, absent =
/// active), so archive/restore toggles from any host converge on the
/// later record without moving or rewriting transcript bytes. A separate
/// record type on purpose — a `session_info` rename must never clear the
/// flag, and older readers ignore unknown types (forward/backward
/// compatible).
final class SessionArchivedRecord extends SessionRecord {
  /// Creates a [SessionArchivedRecord].
  const SessionArchivedRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    required this.archived,
  });

  /// True when the session was archived, false when restored.
  final bool archived;

  @override
  String get type => 'session_archived';

  @override
  Map<String, dynamic> payloadJson() => {'archived': archived};
}

/// Marks the active leaf of the tree after a branch navigation.
///
/// Ported from pi's `LeafEntry`. Appended by the storage when the session
/// moves to a different branch; [targetId] is the new leaf (or `null` for
/// the tree root).
final class LeafRecord extends SessionRecord {
  /// Creates a [LeafRecord].
  const LeafRecord({
    required super.id,
    required super.parentId,
    required super.timestamp,
    super.timestampDegraded,
    this.targetId,
  });

  /// The new active leaf, or `null` for the tree root.
  final String? targetId;

  @override
  String get type => 'leaf';

  @override
  Map<String, dynamic> payloadJson() => {'targetId': targetId};
}
