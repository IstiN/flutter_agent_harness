/// The session tree: navigation, labels, and context rebuild on top of
/// [SessionStorage].
///
/// Ported from pi-mono `packages/agent/src/harness/session/session.ts`
/// (`Session`, `buildSessionContext`, `defaultContextEntryTransform`) and
/// `harness/messages.ts` (the summary prefixes). A session is an append-only
/// tree of records: messages chain through `parentId`, `leaf` records move
/// the active branch, and the model context is rebuilt by walking the active
/// branch from leaf to root.
library;

import '../compaction/record_tag.dart'
    show TranscriptProjection, TranscriptSeqMap;
import '../compaction/structured/projection.dart';
import '../compaction/summary_sanitizer.dart';
import '../compaction/token_estimation.dart';
import '../compaction/working_set.dart';
import '../compaction/working_set_snapshot.dart';
import '../context.dart';
import '../exceptions.dart';
import '../session_seal.dart';
import '../types.dart';
import 'chat_transcript.dart';
import 'obligations_ledger.dart';
import 'session_record.dart';
import 'session_storage.dart';
import 'windowed_session_storage.dart';

typedef DroppedByBudgetHasOlder = ({int droppedByBudget, bool hasOlder});
typedef MessagesSeqMap = ({List<Message> messages, TranscriptSeqMap seqMap});
typedef MessagesSeqsIndex = ({
  List<Message> messages,
  List<int?> seqs,
  RecordSeqIndex index,
});
typedef ListListRecordSeqIndexTriple = (
  List<ChatTranscriptRow>,
  List<int?>,
  RecordSeqIndex,
);

/// gh-2759 BranchBasisView: the branch-complete basis pair — the raw
/// branch path (which walks the below-window `_appendedBelow` records)
/// plus the seq index built over it and the resident entries. One basis
/// feeds the engine's ledger, range picking, marker aliases and receipt
/// counts (see [Session.branchCompleteBasis]).
typedef BranchCompleteBasis = ({
  List<SessionRecord> branch,
  RecordSeqIndex seqs,
});
typedef ThinkingLevelModelActiveToolNames = ({
  String thinkingLevel,
  SessionModelPin? model,
  List<String>? activeToolNames,
});
typedef CompactionTransformLists = (List<SessionRecord>, List<SessionRecord>);

/// Prefix wrapping a compaction summary when it is projected into the model
/// context. Ported from pi's `COMPACTION_SUMMARY_PREFIX`.
const compactionSummaryPrefix =
    'The conversation history before this point was compacted into the '
    'following summary:\n\n<summary>\n';

/// Suffix closing [compactionSummaryPrefix]. Ported from pi's
/// `COMPACTION_SUMMARY_SUFFIX`.
const compactionSummarySuffix = '\n</summary>';

/// Prefix wrapping a branch summary when it is projected into the model
/// context. Ported from pi's `BRANCH_SUMMARY_PREFIX`.
const branchSummaryPrefix =
    'The following is a summary of a branch that this conversation came '
    'back from:\n\n<summary>\n';

/// Suffix closing [branchSummaryPrefix]. Ported from pi's
/// `BRANCH_SUMMARY_SUFFIX`.
const branchSummarySuffix = '\n</summary>';

/// The model binding a session's active branch was recorded with: the
/// provider kind and model id, plus — when the leaf record was a
/// gh-1000 `model_change` — the serving endpoint and the saved
/// custom-provider ENTRY NAME that pinned the key. Public so consumers
/// of [SessionContext.model] (the CLI restore, the Flutter app) share
/// one shape instead of re-spelling the record type.
typedef SessionModelPin = ({
  String provider,
  String modelId,
  String? baseUrl,
  String? customProvider,
});

/// The model-derived state of a session along the active branch.
///
/// Ported from pi's `SessionContext`.
final class SessionContext {
  /// Creates a [SessionContext].
  const SessionContext({
    required this.messages,
    required this.thinkingLevel,
    required this.model,
    required this.activeToolNames,
    this.recordSeqs,
  });

  /// The rebuilt conversation context, oldest first.
  final List<Message> messages;

  /// GOAL #2394: the record-tag epoch aligned with [messages] — the file
  /// alias each message projects from (`null` entries are non-records) and
  /// the index they resolve against. Null when a caller built the context
  /// without it; hosts copy it onto `AgentState.recordSeqs`.
  final TranscriptSeqMap? recordSeqs;

  /// The thinking level in effect at the leaf (`off` by default).
  final String thinkingLevel;

  /// The model in effect at the leaf, from the last `model_change` record
  /// or assistant message. [baseUrl]/[customProvider] carry the serving
  /// endpoint and saved custom-provider entry when the last record was a
  /// gh-1000 model_change (a restore re-resolves onto that entry);
  /// assistant-message-derived models carry neither.
  final SessionModelPin? model;

  /// The active tool names in effect at the leaf, if ever set.
  final List<String>? activeToolNames;
}

/// A session: an append-only tree of records with an active leaf.
///
/// Ported from pi's `Session` class. All reads go through the storage's
/// in-memory index; all writes append to the underlying JSONL file.
final class Session {
  /// Creates a [Session] over [storage]. [customRecordScan], when given
  /// (the JSONL repo injects itself), lets the session read `custom`
  /// records RESIDENCY can hide — the windowed tail drops side-leaf and
  /// below-tail records from `getEntries()` (issue #488 class), while the
  /// raw scan streams the whole file chain. The obligations ledger's
  /// projection fallback is the consumer.
  ///
  /// [persistTransform], when given (the JSONL repo injects the host's
  /// redaction pipeline), shapes every message about to become a
  /// [MessageRecord] — the record-write mask over tool-call arguments
  /// (gh-1952 review: the persisted record must not carry raw secret
  /// bytes in `toolCalls[].arguments`). Runs ONLY on the record; the
  /// caller's in-memory message stays untouched.
  Session(this._storage, {this.customRecordScan, this._persistTransform});

  /// Decorates the storage at open/create time while preserving the repo's
  /// custom-record scan and persist transform. Callers must apply this before
  /// returning the new Session to its consumer; append/seal generation state
  /// intentionally starts with the wrapped instance.
  Session decorateStorage(
    SessionStorage Function(SessionStorage storage) decorate,
  ) => Session(
    decorate(_storage),
    customRecordScan: customRecordScan,
    persistTransform: _persistTransform,
  );

  final SessionStorage _storage;

  final Message Function(Message message)? _persistTransform;

  /// Entry ids appended through THIS instance since it was opened
  /// (gh-2237 review). Anchors on these records are generation-vouched:
  /// their request was built from this instance's own projection output.
  /// Every other record arrived from the file — a load-time anchor whose
  /// generation context a truncated resident tail cannot vouch for.
  final Set<String> _appendedSinceOpen = {};

  /// gh-1589: the run-lifecycle seal (null while the session is open for
  /// writing). Set by the run teardown paths (`runHeadless`' finally, the
  /// REPL teardown) AFTER every deliberate close flush has landed; from
  /// then on every append through this instance is dropped with one
  /// warning per writer class — the session JSONL is immutable for this
  /// process. Per-INSTANCE state: a resume/wake opens the same file as a
  /// fresh, unsealed Session (I5).
  SessionSeal? _seal;

  /// Seals this session instance: every later append is dropped with one
  /// warning per writer class through [onLateWrite]. Idempotent — the
  /// first seal and its sink win. Sealing touches no file bytes; a NEW
  /// Session over the same storage appends normally (the seal is per-run,
  /// not per-file-forever).
  void seal({void Function(String message)? onLateWrite}) {
    (_seal ??= SessionSeal(onLateWrite: onLateWrite)).seal();
  }

  /// Whether this session instance is sealed (gh-1589): the settle fence
  /// reads it to classify a post-completion settle as bookkeeping-only.
  bool get isSealed => _seal?.isSealed ?? false;

  /// Raw `custom`-record scan over the full session file chain, keyed by
  /// record type. Null when the session was built without a repo behind
  /// it (direct constructions in tools/tests) — consumers then degrade to
  /// the resident view only.
  final Future<List<CustomRecord>> Function(Set<String> types)?
  customRecordScan;

  /// Cached result of the one-time obligations scan fallback (null =
  /// not scanned yet; a scanned-empty result is cached too). Resident
  /// appends always win over it, so no invalidation is needed.
  ObligationsLedger? _obligationsFromScan;

  /// The obligations ledger from the raw scan fallback, or null when no
  /// scan hook exists / was already consulted and found nothing new.
  /// Runs at most once per session instance.
  Future<ObligationsLedger?> _scanObligationsLedger() async {
    if (_obligationsFromScan != null) return _obligationsFromScan;
    final scan = customRecordScan;
    if (scan == null) return null;
    final records = await scan({obligationsLedgerRecordType});
    return _obligationsFromScan = records.isEmpty
        ? const ObligationsLedger([])
        : ObligationsLedger.fromPayload(records.last.data);
  }

  /// The latest working-set snapshot (issue #2423 C1 — generalises the
  /// gh-210 goal-recitation reader): the resident view first; when
  /// residency shows NO snapshot and the storage is windowed, the raw-scan
  /// fallback runs once (cached — a scanned-empty result too). The request
  /// build reads it on EVERY request, so the one-time scan keeps a
  /// snapshot-less session from re-reading its file per request.
  /// Resident appends always win over it, so no invalidation is needed.
  Future<WorkingSetSnapshot?> workingSetSnapshot() async {
    final resident = latestWorkingSetIn(await getEntries());
    if (resident != null) return resident;
    if (_workingSetScanDone) return _workingSetFromScan;
    _workingSetScanDone = true;
    final scan = customRecordScan;
    if (scan == null || _storage is! WindowedSessionStorage) return null;
    final records = await scan(workingSetRecordTypes);
    return _workingSetFromScan = latestWorkingSetIn(records);
  }

  WorkingSetSnapshot? _workingSetFromScan;
  bool _workingSetScanDone = false;

  /// The session metadata (from the file header).
  Future<SessionMetadata> getMetadata() => _storage.getMetadata();

  /// The session id when the storage caches the header synchronously
  /// ([SessionHeaderCache] — the full [JsonlSessionStorage] and the
  /// windowed [WindowedSessionStorage] always do); `null` otherwise. Used
  /// as the prompt-cache affinity key, where a synchronous read lets
  /// provider stream functions resolve it per call without an async hop.
  String? get cachedId {
    final storage = _storage;
    if (storage case final SessionHeaderCache cached) {
      return cached.cachedMetadata.id;
    }
    return null;
  }

  /// The session metadata when the storage caches the header synchronously
  /// ([SessionHeaderCache]) — used for the session-scoped
  /// `.tools/<sessionId>.yaml` path, which is derived from the session
  /// file's location; `null` otherwise.
  SessionMetadata? get cachedMetadata {
    final storage = _storage;
    if (storage case final SessionHeaderCache cached) {
      return cached.cachedMetadata;
    }
    return null;
  }

  /// The underlying storage.
  SessionStorage getStorage() => _storage;

  /// The id of the active leaf record, or `null` at the tree root.
  Future<String?> getLeafId() => _storage.getLeafId();

  /// Looks up a record by id.
  Future<SessionRecord?> getEntry(String id) => _storage.getEntry(id);

  /// All records in file order.
  Future<List<SessionRecord>> getEntries() => _storage.getEntries();

  /// The records of the active branch (or of the branch ending at
  /// [fromId]), root-first.
  Future<List<SessionRecord>> getBranch({String? fromId}) async {
    final leafId = fromId ?? await _storage.getLeafId();
    return _storage.getPathToRoot(leafId);
  }

  /// The direct children of [parentId] (roots when `null`), in file order.
  Future<List<SessionRecord>> getChildren(String? parentId) async {
    return [
      for (final entry in await _storage.getEntries())
        if (entry.parentId == parentId) entry,
    ];
  }

  /// The current label attached to record [id], if any.
  Future<String?> getLabel(String id) => _storage.getLabel(id);

  /// The session's display name (last `session_info` record wins).
  Future<String?> getSessionName() async {
    final entries = await _storage.findEntries('session_info');
    if (entries.isEmpty) return null;
    final name = (entries.last as SessionInfoRecord).name?.trim();
    return name != null && name.isNotEmpty ? name : null;
  }

  /// The session's display name, paging older chunks when the last
  /// `session_info` record sits outside a windowed storage's resident
  /// tail (a name written long before the newest records). [maxPages]
  /// bounds the scan for pathological files.
  Future<String?> resolveSessionName({int maxPages = 64}) async {
    var name = await getSessionName();
    final storage = _storage;
    var pages = 0;
    while (name == null && pages < maxPages) {
      if (storage is! WindowedSessionStorage) break;
      if (!storage.hasOlder) break;
      pages++;
      await storage.loadOlder();
      name = await getSessionName();
    }
    return name;
  }

  /// Pages older chunks into a windowed storage until the newest
  /// compaction record is resident — the "open from the end, up to the
  /// compaction" resume (owner directive): a marathon session opens in
  /// O(tail-after-compaction) instead of parsing gigabytes. Stops when
  /// the active branch carries a [CompactionRecord], when [tokenBudget]
  /// is already covered by the resident tail, or when the file start is
  /// reached (sessions without compaction page everything, as before).
  /// A no-op for full storages. [maxPages] bounds pathological files.
  ///
  /// The walk keeps the TAIL ANCHORED (WindowedSessionStorage.
  /// growOlderUntil suspends the residency eviction): the previous
  /// loadOlder-based loop slid the newest side out on the first chunk —
  /// the branch read empty and every deep-boundary resume fell back to
  /// a full open (10s+ on a 1.4 GB live session). Returns false only on
  /// [maxPages] exhaustion — the caller's documented full-open fallback;
  /// a genuinely empty session reports `true`.
  ///
  /// [tokenBudget] (issue #503) stops the walk as soon as the resident
  /// tail's estimated context tokens cover the model's window — a resume
  /// needs only what fits the context, and older history pages in lazily
  /// through the scrollback's loadOlder path. `null` walks to the
  /// boundary/file head as before.
  ///
  /// [checkpointsAreBoundaries] (gh-241 follow-up #5d, D2): a structured
  /// `CompactCheckpointRecord` ends the walk too. The predicate knew
  /// classic compactions only, so every session of the structured engine
  /// paged to the file head on an unbudgeted walk — the whole branch,
  /// raw history earlier cuts had removed included.
  Future<bool> ensureCompactionBoundaryResident({
    int maxPages = 512,
    int? tokenBudget,
    bool checkpointsAreBoundaries = false,
  }) async {
    final storage = _storage;
    if (storage is! WindowedSessionStorage) return true;
    return storage.growOlderUntil(
      (r) =>
          r is CompactionRecord ||
          (checkpointsAreBoundaries && r is CompactCheckpointRecord),
      maxPages: maxPages,
      tokenBudget: tokenBudget,
      trimToBoundary: checkpointsAreBoundaries,
    );
  }

  /// gh-241 follow-up #5 (F3/R3): what the resume walk left out of
  /// residency, so the host can say so. `droppedByBudget` counts the
  /// records the token-budget stop of [ensureCompactionBoundaryResident]
  /// un-indexed (0 when the walk ran to a compaction boundary or the file
  /// head); `hasOlder` reports records above the window — the loaded
  /// projection is a TAIL of the file either way. A full storage reports
  /// nothing dropped and nothing older.
  DroppedByBudgetHasOlder resumeWalkReport() {
    final storage = _storage;
    if (storage is! WindowedSessionStorage) {
      return (droppedByBudget: 0, hasOlder: false);
    }
    return (
      droppedByBudget: storage.budgetTrimDroppedRecords,
      hasOlder: storage.hasOlder,
    );
  }

  /// Pages older blocks until a record that projects into conversation
  /// context is resident. Registry-only live tails (subagent/shell custom
  /// records) otherwise make a windowed open look like an empty chat even
  /// though messages exist immediately above the tail. The walk keeps the
  /// newest side anchored and is bounded by [maxPages]; full storages are a
  /// no-op. Returns false only when that page bound is exhausted.
  Future<bool> ensureConversationResident({int maxPages = 16}) async {
    final storage = _storage;
    if (storage is! WindowedSessionStorage) return true;
    return storage.growOlderUntil(
      (record) =>
          record is MessageRecord ||
          record is CustomMessageRecord ||
          record is CompactionRecord ||
          (record is BranchSummaryRecord && record.summary.isNotEmpty),
      maxPages: maxPages,
    );
  }

  /// Brings the whole file into residency for the read-everything
  /// surfaces (the headless trajectory cost/inspect views, gh-1555 W1)
  /// on a windowed open: a sequential forward scan in bounded chunks, so
  /// a ledger past the gh-1073 full-open backstop still resolves — the
  /// read is chunked, never one materialized whole-file string. A no-op
  /// for full storages. Past [maxWholeLedgerBytes] the same `tooLarge`
  /// refusal the full open throws fires BEFORE the scan (the honest-
  /// degradation pre-check in `WindowedSessionStorage.loadAllOlder`).
  Future<void> ensureWholeLedgerResident({
    int maxWholeLedgerBytes = defaultMaxFullOpenBytes,
  }) async {
    final storage = _storage;
    if (storage is! WindowedSessionStorage) return;
    await storage.loadAllOlder(maxWholeLedgerBytes: maxWholeLedgerBytes);
  }

  Future<String> _append(
    SessionRecord Function(String id, String? parentId) build, {
    String? sealClass,
  }) async {
    // gh-1589: the seal is observed BEFORE anything is built — a sealed
    // session appends nothing, consumes no entry id, and resolves with the
    // untouched leaf id (the caller's "last record" handle). One warning
    // per writer class, never a throw into an unhandled zone.
    final seal = _seal;
    if (seal != null && seal.isSealed) {
      seal.rejectWrite(sealClass ?? 'record');
      return await _storage.getLeafId() ?? '';
    }
    final record = build(
      await _storage.createEntryId(),
      await _storage.getLeafId(),
    );
    await _storage.appendEntry(record);
    _appendedSinceOpen.add(record.id);
    return record.id;
  }

  /// Appends a conversation message at the active leaf. Returns the new
  /// record id. The [persistTransform] (when the session was built with
  /// one) runs on the RECORD copy only — the caller's message object is
  /// not re-shaped.
  Future<String> appendMessage(Message message) {
    final transform = _persistTransform;
    final persisted = transform == null ? message : transform(message);
    return _append(
      (id, parentId) => MessageRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        message: persisted,
      ),
      sealClass: 'message',
    );
  }

  /// Appends a structured-compaction hide event (issue #148 pass 1): the
  /// records in [recordIds] keep living in the file but project as
  /// one-line markers. Ids must be stable record ids of records already on
  /// the append path — never positions.
  ///
  /// GOAL #2394: [labels] (sanitized, per carrier id) and [consolidated]
  /// ride the additive fields of the same record — one marker per range.
  Future<String> appendHiddenRange({
    required List<String> recordIds,
    Map<String, String> labels = const {},
    bool consolidated = false,
  }) {
    return _append(
      (id, parentId) => HiddenRangeRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        recordIds: recordIds,
        labels: labels,
        consolidated: consolidated,
      ),
      sealClass: 'compaction',
    );
  }

  /// Appends a structured-compaction checkpoint (issue #148 pass 2): the
  /// range [firstRecordId, lastRecordId] stops rendering individually and
  /// is replaced by [text]; [coversRecordIds] names every hidden segment
  /// the checkpoint subsumes, [flattenedRecordIds] the inner checkpoints
  /// folded in by the depth cap.
  Future<String> appendCompactCheckpoint({
    required String firstRecordId,
    required String lastRecordId,
    required String text,
    required List<String> coversRecordIds,
    required List<String> flattenedRecordIds,
    String? layout,
  }) {
    return _append(
      (id, parentId) => CompactCheckpointRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        firstRecordId: firstRecordId,
        lastRecordId: lastRecordId,
        text: text,
        coversRecordIds: coversRecordIds,
        flattenedRecordIds: flattenedRecordIds,
        layout: layout,
      ),
      sealClass: 'compaction',
    );
  }

  /// Appends a segment pin event (issue #1379 tier 2): the records in
  /// [recordIds] become immune to every hide/compact path until an unpin
  /// event names them again. Recorded over stable record ids — replay
  /// applies pin records in file order, last one wins.
  Future<String> appendSegmentPin({
    required List<String> recordIds,
    required bool pinned,
  }) {
    return _append(
      (id, parentId) => SegmentPinRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        recordIds: recordIds,
        pinned: pinned,
      ),
      sealClass: 'segment_pin',
    );
  }

  /// Appends a thinking-level change. Returns the new record id.
  Future<String> appendThinkingLevelChange(String thinkingLevel) {
    return _append(
      (id, parentId) => ThinkingLevelChangeRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        thinkingLevel: thinkingLevel,
      ),
    );
  }

  /// Appends a model change. Returns the new record id. [baseUrl] and
  /// [customProvider] pin the serving endpoint and the saved custom
  /// provider entry (gh-1000) so a restore re-resolves onto the same
  /// provider+key binding; leave both null for catalog-default switches.
  Future<String> appendModelChange({
    required String provider,
    required String modelId,
    String? baseUrl,
    String? customProvider,
  }) {
    return _append(
      (id, parentId) => ModelChangeRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        provider: provider,
        modelId: modelId,
        baseUrl: baseUrl,
        customProvider: customProvider,
      ),
      sealClass: 'model_change',
    );
  }

  /// Appends an active-tools change. Returns the new record id.
  Future<String> appendActiveToolsChange(List<String> activeToolNames) {
    return _append(
      (id, parentId) => ActiveToolsChangeRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        activeToolNames: [...activeToolNames],
      ),
      sealClass: 'active_tools',
    );
  }

  /// Appends a compaction record. Returns the new record id.
  ///
  /// Written by the compaction pipeline; see [CompactionRecord].
  Future<String> appendCompaction({
    required String summary,
    required String firstKeptEntryId,
    required int tokensBefore,
    Object? details,
    bool? fromHook,
  }) {
    return _append(
      (id, parentId) => CompactionRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        summary: summary,
        firstKeptEntryId: firstKeptEntryId,
        tokensBefore: tokensBefore,
        details: details,
        fromHook: fromHook,
      ),
      sealClass: 'compaction',
    );
  }

  /// Appends an application-defined record that stays out of model context.
  /// Returns the new record id. The seal's writer class is the custom type
  /// itself (`custom:<type>`) — the shell-job registry, the obligations
  /// ledger, and steering each warn separately (gh-1589 UT-1).
  Future<String> appendCustomEntry({required String customType, Object? data}) {
    return _append(
      (id, parentId) => CustomRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        customType: customType,
        data: data,
      ),
      sealClass: 'custom:$customType',
    );
  }

  /// Appends a checkpoint mark for the `checkpoint`/`rewind` tools. Returns
  /// the new record id — the rewind uses it as the session-tree branch anchor.
  /// See [CheckpointRecord].
  Future<String> appendCheckpoint({required int messageCount, String? goal}) {
    return _append(
      (id, parentId) => CheckpointRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        messageCount: messageCount,
        goal: goal,
      ),
      sealClass: 'checkpoint',
    );
  }

  /// Appends an application-defined record that projects into model context
  /// as a user message. [content] is a [String] or a `List<ContentBlock>`.
  /// Returns the new record id.
  Future<String> appendCustomMessageEntry({
    required String customType,
    required Object content,
    required bool display,
    Object? details,
  }) {
    return _append(
      (id, parentId) => CustomMessageRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        customType: customType,
        content: content,
        display: display,
        details: details,
      ),
      sealClass: 'custom_message:$customType',
    );
  }

  /// Attaches (or removes, when [label] is null) a label to [targetId].
  /// Returns the new record id.
  Future<String> appendLabel(String targetId, String? label) async {
    if (await _storage.getEntry(targetId) == null) {
      throw SessionException(
        'Entry $targetId not found',
        code: SessionErrorCode.notFound,
      );
    }
    return _append(
      (id, parentId) => LabelRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        targetId: targetId,
        label: label,
      ),
      sealClass: 'label',
    );
  }

  /// Sets the session display name (newlines are sanitized away).
  Future<String> appendSessionName(String name) {
    final sanitized = name.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    return _append(
      (id, parentId) => SessionInfoRecord(
        id: id,
        parentId: parentId,
        timestamp: DateTime.now(),
        name: sanitized,
      ),
      sealClass: 'session_name',
    );
  }

  /// Appends the session archive flag (gh-2864): `true` archives the
  /// session (it leaves every normal session list), `false` restores it.
  /// Append-only like [appendSessionName] — the newest
  /// `session_archived` record decides, so concurrent toggles from two
  /// hosts converge on the later record and nothing but metadata rides
  /// the file.
  Future<String> appendArchived(bool archived) => _append(
    (id, parentId) => SessionArchivedRecord(
      id: id,
      parentId: parentId,
      timestamp: DateTime.now(),
      archived: archived,
    ),
    sealClass: 'session_archived',
  );

  /// The session's archive state (gh-2864): the newest
  /// `session_archived` record's flag, `false` (active) when the session
  /// carries none. Pages older chunks when the newest record sits
  /// outside a windowed storage's resident tail, bounded by [maxPages]
  /// exactly like [resolveSessionName].
  Future<bool> resolveArchived({int maxPages = 64}) async {
    bool? flag = await _newestArchivedFlag();
    final storage = _storage;
    var pages = 0;
    while (flag == null && pages < maxPages) {
      if (storage is! WindowedSessionStorage) break;
      if (!storage.hasOlder) break;
      pages++;
      await storage.loadOlder();
      flag = await _newestArchivedFlag();
    }
    return flag ?? false;
  }

  /// The newest `session_archived` record among the resident entries,
  /// or null when none is resident.
  Future<bool?> _newestArchivedFlag() async {
    final entries = await _storage.findEntries('session_archived');
    if (entries.isEmpty) return null;
    return (entries.last as SessionArchivedRecord).archived;
  }

  /// Moves the active leaf to [entryId] (or the tree root when `null`),
  /// appending a `leaf` record. When [summary] is provided, also appends a
  /// `branch_summary` record and returns its id; otherwise returns `null`.
  ///
  /// Ported from pi's `Session.moveTo`.
  Future<String?> moveTo(
    String? entryId, {
    String? summary,
    Object? details,
    bool? fromHook,
  }) async {
    // gh-1589: the seal fences the leaf move too — a sealed session must
    // not write leaf/branch_summary records any more than message appends
    // (the straggler that calls this post-teardown loses nothing that was
    // owed: branch navigation is a live-session affordance).
    final seal = _seal;
    if (seal != null && seal.isSealed) {
      seal.rejectWrite('leaf_move');
      return null;
    }
    if (entryId != null && await _storage.getEntry(entryId) == null) {
      throw SessionException(
        'Entry $entryId not found',
        code: SessionErrorCode.notFound,
      );
    }
    await _storage.setLeafId(entryId);
    if (summary == null) return null;
    final record = BranchSummaryRecord(
      id: await _storage.createEntryId(),
      parentId: entryId,
      timestamp: DateTime.now(),
      fromId: entryId ?? 'root',
      summary: summary,
      details: details,
      fromHook: fromHook,
    );
    await _storage.appendEntry(record);
    return record.id;
  }

  /// gh-2759 BranchBasisView: the ONE branch-complete basis for the
  /// structured compaction engine — see [BranchCompleteBasis]. (The union
  /// rules live on [RecordSeqIndex.branchComplete]; the transcript
  /// renderer's twin unions the classic-hidden records too.)
  Future<BranchCompleteBasis> branchCompleteBasis() async {
    final branch = await getBranch();
    return (
      branch: branch,
      seqs: RecordSeqIndex.branchComplete(
        branch: branch,
        entries: await getEntries(),
      ),
    );
  }

  /// Rebuilds the model context from the active branch: messages in branch
  /// order, with compaction, branch-summary, and custom-message records
  /// projected per pi's `buildSessionContext` + `convertToLlm`.
  Future<List<Message>> buildContextMessages() async =>
      (await buildTranscriptProjection()).messages;

  /// Builds the transcript together with its record-tag alignment (GOAL
  /// #2394 `record_tag` protocol): the SAME projection [buildContextMessages]
  /// renders, plus — aligned by message index — the file alias (`seq`) of
  /// the record each message projects from, `null` for non-records (the
  /// obligations / working-set tail blocks). One transcript build feeds
  /// both the host's `state.messages` and the agent's tag epoch, so a
  /// tag can never drift from the transcript it addresses.
  Future<TranscriptProjection> buildTranscriptProjection() async {
    final path = await getBranch();
    final (kept, dropped) = _applyCompactionTransform(path);
    final projection = await _projectTranscript(kept, classicHidden: dropped);
    return TranscriptProjection(
      messages: _resetStaleUsageAnchors(
        projection.messages,
        sourcePath: path,
        staleEntryIds: _staleUsageAnchorEntryIds(path),
      ),
      recordSeqs: projection.seqs,
      index: projection.index,
    );
  }

  /// Projects an explicit record path (root-first) into messages — the
  /// same fold [buildContext] applies to the storage-walked branch. The
  /// windowed host keeps its own accumulated view path (storage residency
  /// is tail-anchored and drops old records), so the transcript renders
  /// through this instead of a second storage walk.
  List<Message> projectPath(List<SessionRecord> path) {
    final (kept, _) = _applyCompactionTransform(path);
    return [for (final entry in kept) ..._entryToMessages(entry)];
  }

  /// Rebuilds the full [SessionContext] (messages plus derived model state)
  /// for the active branch.
  Future<SessionContext> buildContext() async {
    final path = await getBranch();
    final state = _deriveState(path);
    final (kept, dropped) = _applyCompactionTransform(path);
    final projection = await _projectTranscript(kept, classicHidden: dropped);
    return SessionContext(
      messages: _resetStaleUsageAnchors(
        projection.messages,
        sourcePath: path,
        staleEntryIds: _staleUsageAnchorEntryIds(path),
      ),
      thinkingLevel: state.thinkingLevel,
      model: state.model,
      activeToolNames: state.activeToolNames,
      recordSeqs: TranscriptSeqMap(
        headSeqs: projection.seqs,
        index: projection.index,
      ),
    );
  }

  /// [projectPath] plus its record-tag alignment: the per-entry projection
  /// of an explicit path with the file alias of every emitted message —
  /// the incremental twin of [buildTranscriptProjection] for hosts that
  /// grow an accumulated view (the windowed external-append watcher).
  Future<MessagesSeqMap> projectPathWithSeqs(List<SessionRecord> path) async {
    final seqs = RecordSeqIndex(await getEntries());
    final messages = <Message>[];
    final aligned = <int?>[];
    for (final entry in path) {
      final seq = seqs.seqOf(entry.id);
      for (final message in _entryToMessages(entry)) {
        messages.add(message);
        aligned.add(seq);
      }
    }
    return (
      messages: messages,
      seqMap: TranscriptSeqMap(headSeqs: aligned, index: seqs),
    );
  }

  /// The transcript the request would carry for [path] (root-first): the
  /// same fold [buildTranscriptProjection] renders — the classic
  /// transform, hidden-range markers, checkpoint text — WITHOUT the
  /// level-0 tail blocks (their obligations scan is a boot-path cost the
  /// pricing caller must not pay).
  ///
  /// gh-2710: the prefix-pricing twin of [buildTranscriptProjection]. A
  /// caller that must price an EARLIER request (the resume calibration
  /// probe) needs the projection as of that record, never the raw
  /// records: a structured fold (a hidden range, a checkpoint) leaves
  /// every record it does not cover visible in the request, so a raw
  /// slice after the fold under-counts it by the whole still-visible
  /// history.
  ///
  /// [resetUsageEntryIds] clears the usage anchor of the messages that
  /// project from those records, so the first remaining report is the
  /// anchor the caller means to price.
  Future<List<Message>> projectPathMessages(
    List<SessionRecord> path, {
    Set<String> resetUsageEntryIds = const {},
  }) async {
    final (kept, dropped) = _applyCompactionTransform(path);
    final (rows, _, _) = await _projectTranscriptRows(
      kept,
      classicHidden: dropped,
      level0Blocks: false,
    );
    return _resetStaleUsageAnchors(
      [for (final row in rows) row.message],
      sourcePath: path,
      staleEntryIds: resetUsageEntryIds,
    );
  }

  /// Projects a classic-transformed path into messages. Branches carrying
  /// structured-compaction records render through the structured
  /// projection (hidden markers + checkpoints); everything else keeps the
  /// classic shape byte-for-byte.
  ///
  /// A structured record dropped by a later classic fallback compaction
  /// (records before `firstKeptEntryId`) loses its effect on the kept
  /// region — benign: the covered records simply render fully again, and
  /// the next structured pass re-derives hides from scratch.
  ///
  /// [classicHidden] are the records a classic summary folded away; they
  /// ride the summary as a hidden-segments index (issue #266 F1a) so the
  /// agent can consult and reopen what it can no longer see.
  Future<MessagesSeqsIndex> _projectTranscript(
    List<SessionRecord> path, {
    List<SessionRecord> classicHidden = const [],
  }) async {
    final (rows, seqs, index) = await _projectTranscriptRows(
      path,
      classicHidden: classicHidden,
    );
    return (
      messages: [for (final row in rows) row.message],
      seqs: seqs,
      index: index,
    );
  }

  /// [_projectTranscript] with the gh-2554 chat-presentation channel:
  /// every row carries the compaction-engine record kind that produced it
  /// (cards, expand controls, hidden markers), `null` for ordinary rows.
  Future<ListListRecordSeqIndexTriple> _projectTranscriptRows(
    List<SessionRecord> path, {
    List<SessionRecord> classicHidden = const [],
    bool level0Blocks = true,
  }) async {
    final entries = await getEntries();
    // gh-2759: the same branch-complete basis the compaction engine
    // uses — below-window records (classic-dropped first, then the kept
    // path) join the resident entries, so structured markers, hidden
    // indexes and tag alignment resolve records the resident window
    // does not hold. Aliases stay cosmetic; durable identity is ids.
    final seqs = RecordSeqIndex.branchComplete(
      branch: [...classicHidden, ...path],
      entries: entries,
    );
    final rows = <ChatTranscriptRow>[];
    final aligned = <int?>[];
    // Every projected message reports the record it projects from (its
    // file alias) — or null for a non-record — so the transcript and the
    // tag epoch stay one build (GOAL #2394).
    void emit(
      SessionRecord record,
      Iterable<Message> projected,
      ChatRowPresentation? presentation,
    ) {
      final seq = seqs.seqOf(record.id);
      for (final message in projected) {
        rows.add(
          ChatTranscriptRow(
            message,
            presentation: presentation,
            timestamp: record.timestamp,
          ),
        );
        aligned.add(seq);
      }
    }

    final hasStructured = path.any(
      (entry) => entry is HiddenRangeRecord || entry is CompactCheckpointRecord,
    );
    List<Message> projectEntry(SessionRecord record) =>
        _entryToMessages(record, classicHidden: classicHidden, seqs: seqs);
    if (hasStructured) {
      renderStructuredMessages(
        path: path,
        seqs: seqs,
        projectEntry: projectEntry,
        onMessage: (record, _) =>
            aligned.add(record == null ? null : seqs.seqOf(record.id)),
        onChatRow: (record, message, presentation) => rows.add(
          ChatTranscriptRow(
            message,
            presentation: presentation,
            timestamp: record?.timestamp,
          ),
        ),
      );
    } else {
      for (final entry in path) {
        emit(entry, projectEntry(entry), _classicPresentation(entry));
      }
    }
    final leveled = level0Blocks
        ? await _withLevel0Blocks(
            [for (final row in rows) row.message],
            path: path,
            entries: entries,
            dropped: classicHidden,
          )
        : [for (final row in rows) row.message];
    // The level-0 blocks are additive tail messages — non-records.
    final tail = List<int?>.filled(leveled.length - rows.length, null);
    for (var i = rows.length; i < leveled.length; i++) {
      rows.add(ChatTranscriptRow(leveled[i]));
      aligned.add(null);
    }
    return (rows, [...aligned, ...tail], seqs);
  }

  /// The classic arm's compaction presentations (gh-2554): the record
  /// kinds the pre-structured sessions carry — a classic summary and a
  /// branch summary render as cards, everything else is an ordinary row.
  ChatRowPresentation? _classicPresentation(SessionRecord record) =>
      switch (record) {
        CompactionRecord() => ChatRowPresentation(
          kind: ChatRowKind.legacySummary,
          summary: record.summary,
          coveredTokens: record.tokensBefore,
        ),
        BranchSummaryRecord() => ChatRowPresentation(
          kind: ChatRowKind.branchSummary,
          summary: record.summary,
        ),
        _ => null,
      };

  /// The chat transcript of the active branch ([buildContextMessages]
  /// walks the same projection) with the gh-2554 presentation channel:
  /// compaction-engine rows classify by record kind, ordinary rows carry
  /// a null presentation.
  Future<List<ChatTranscriptRow>> buildChatTranscriptRows() async {
    final path = await getBranch();
    final (kept, dropped) = _applyCompactionTransform(path);
    final (rows, _, _) = await _projectTranscriptRows(
      kept,
      classicHidden: dropped,
    );
    return rows;
  }

  /// [projectPath] with the gh-2554 chat-presentation channel — and the
  /// SAME structured awareness the context projection applies: a windowed
  /// view renders compaction cards/controls instead of either dropping
  /// structured records (today's view arm) or showing them raw. Stock
  /// sessions (no compaction records) project byte-identical rows.
  Future<List<ChatTranscriptRow>> projectPathForChat(
    List<SessionRecord> path,
  ) async {
    final (kept, _) = _applyCompactionTransform(path);
    final entries = await getEntries();
    final seqs = RecordSeqIndex(entries);
    final hasStructured = kept.any(
      (entry) => entry is HiddenRangeRecord || entry is CompactCheckpointRecord,
    );
    if (!hasStructured) {
      return [
        for (final entry in kept)
          for (final message in _entryToMessages(entry, seqs: seqs))
            ChatTranscriptRow(
              message,
              presentation: _classicPresentation(entry),
              timestamp: entry.timestamp,
            ),
      ];
    }
    final rows = <ChatTranscriptRow>[];
    renderStructuredMessages(
      path: kept,
      seqs: seqs,
      projectEntry: (record) => _entryToMessages(record, seqs: seqs),
      onChatRow: (record, message, presentation) => rows.add(
        ChatTranscriptRow(
          message,
          presentation: presentation,
          timestamp: record?.timestamp,
        ),
      ),
    );
    return rows;
  }

  /// Appends the gh-210 level-0 blocks at the context tail: the
  /// obligations ledger first (issue #1380), then the bounded working-set
  /// block (the goal recitation + the touched-file references) as the
  /// tail-most message. Both are additive projection output — neither is
  /// ever written as a session record, so every hide path (judge,
  /// deterministic fallback, LRU re-hide, agent hide, checkpoint fold)
  /// walks records it cannot see and the slot cannot be sunk.
  Future<List<Message>> _withLevel0Blocks(
    List<Message> messages, {
    required List<SessionRecord> path,
    List<SessionRecord> dropped = const [],
    List<SessionRecord>? entries,
  }) async {
    final withObligations = await _withObligationsBlock(
      messages,
      entries: entries,
    );
    return _withWorkingSetBlock(
      withObligations,
      path: path,
      dropped: dropped,
      entries: entries,
    );
  }

  /// Appends the bounded working-set tail block (gh-210) as the tail-most
  /// message — since issue #2423 (C1) ONLY the recently-touched-files
  /// section: the agent's working-set TEXT moved to the system channel of
  /// every request (`working_set_snapshot.dart`), where no hide path can
  /// reach it. Presence-gated on a compaction boundary on the path — a
  /// session without one (a fresh session, pre-gh-210 shape) projects
  /// exactly as before.
  Future<List<Message>> _withWorkingSetBlock(
    List<Message> messages, {
    required List<SessionRecord> path,
    List<SessionRecord> dropped = const [],
    List<SessionRecord>? entries,
  }) async {
    final block = renderWorkingSetBlock(path, dropped: dropped);
    if (block.isEmpty) return messages;
    return [...messages, UserMessage.text(block)];
  }

  /// Appends the obligations ledger block (issue #1380 A1) at level 0 —
  /// after every projected message, outside any hidden range or checkpoint
  /// span, so compaction at any depth can never sink it. Presence-gated on
  /// the session's latest `obligations_ledger` snapshot: a session without
  /// one (classic engine, E3) projects exactly as before.
  ///
  /// The resident lookup first; when residency shows NO snapshot and the
  /// storage is windowed, the raw-scan fallback runs once (cached) — the
  /// latest snapshot routinely lies below a windowed tail, and dropping
  /// the block there would sink every obligation under it (#488 class).
  /// A full-open storage's resident view is the whole file — no scan.
  Future<List<Message>> _withObligationsBlock(
    List<Message> messages, {
    List<SessionRecord>? entries,
  }) async {
    var ledger = latestObligationsLedgerIn(entries ?? await getEntries());
    if (ledger == null && _storage is WindowedSessionStorage) {
      ledger = await _scanObligationsLedger();
    }
    if (ledger == null || ledger.isEmpty) return messages;
    final block = renderObligationsBlock(ledger);
    if (block.isEmpty) return messages;
    return [...messages, UserMessage.text(block)];
  }

  ThinkingLevelModelActiveToolNames _deriveState(List<SessionRecord> path) {
    var thinkingLevel = 'off';
    SessionModelPin? model;
    List<String>? activeToolNames;
    for (final entry in path) {
      switch (entry) {
        case ThinkingLevelChangeRecord record:
          thinkingLevel = record.thinkingLevel;
        case ModelChangeRecord record:
          model = (
            provider: record.provider,
            modelId: record.modelId,
            baseUrl: record.baseUrl,
            customProvider: record.customProvider,
          );
        case MessageRecord(message: AssistantMessage record):
          // gh-1226: a turn answers with the serving endpoint/entry the
          // last model_change recorded — wiping the pin here made a
          // session restored after several turns fall back to the
          // launch-default provider on the mail-wake turn. The message
          // carries provider/modelId only; baseUrl/customProvider carry
          // forward from the pin in effect — but ONLY when this turn was
          // actually served by the pinned provider: the provider queue's
          // sticky-cursor failover and roles-mode per-turn rotation swap
          // the serving model with NO model_change record in between,
          // and carrying the pin then would fuse the old provider's
          // endpoint/entry onto the new one (the same cross-provider
          // fusion class gh-1226 AC2 fixes — review thread).
          final carriesForward = record.provider == model?.provider;
          model = (
            provider: record.provider,
            modelId: record.model,
            baseUrl: carriesForward ? model?.baseUrl : null,
            customProvider: carriesForward ? model?.customProvider : null,
          );
        case ActiveToolsChangeRecord record:
          activeToolNames = [...record.activeToolNames];
        default:
      }
    }
    return (
      thinkingLevel: thinkingLevel,
      model: model,
      activeToolNames: activeToolNames,
    );
  }

  /// Entries whose assistant usage the resident path cannot vouch for.
  ///
  /// Provider usage describes the request in which an assistant message was
  /// generated, not the smaller context reconstructed after a compaction.
  /// Resetting only the prefix before the boundary gives hosts the safe CLI
  /// behavior by default while preserving fresh usage reported afterwards.
  ///
  /// gh-2237: a boundary-less path whose walk stopped mid-chain — the
  /// oldest resident record's parent is missing from the projection (a
  /// windowed resume's window edge, the maxPages/token-budget exhaustion
  /// of [ensureCompactionBoundaryResident], a hard-cap hole) — cannot
  /// vouch ANY of its anchors: every one of them prices a request whose
  /// context included the non-resident head (the 183k-on-a-27k-branch
  /// phantom). This is the `resetLoadedUsageAnchors` rationale applied at
  /// projection level, so the engine's `refreshAgentState` rebuild cannot
  /// re-arm what the resume deliberately zeroed: engine basis = gate
  /// basis, one measurement. A complete walk (parent chain reaches a
  /// tree root) keeps its anchors — they are vouchable. Records appended
  /// through THIS instance since open stay exempt — their generation
  /// context is this projection's own output (vouchable), and zeroing
  /// them would collapse the engine basis under the gate basis after
  /// the first live turn (the zero-pass silent loop, in reverse).
  ///
  /// gh-2710 (the same fold-is-not-a-boundary rule, at the anchor layer):
  /// a CLASSIC [CompactionRecord] replaces the prefix above its first kept
  /// entry with its summary, so from there down the projection IS the
  /// request — the window edge above it cut nothing the request carried.
  /// A STRUCTURED fold ([HiddenRangeRecord] / [CompactCheckpointRecord])
  /// replaces only the records it names: everything else above it stays
  /// visible, so on a mid-chain path (the residency window cut the head)
  /// the projection is missing part of what the request carried and NO
  /// anchor is vouchable — the 183k-on-a-27k-branch phantom class. Same
  /// rule the resume calibration prices by
  /// (`AgentCliSessionCommands._pricesContextInFull`).
  ///
  /// gh-2759 (the AnchorBoundary correction): the per-open exemption
  /// above cannot shield an anchor from a fold appended THIS OPEN. A
  /// fresh pre-fold anchor prices the whole pre-fold request; after the
  /// checkpoint lands the projection no longer renders that request, so
  /// on a mid-chain path every anchor at or before the newest fold
  /// boundary resets (fresh or loaded) while genuine post-boundary
  /// anchors keep the gh-2237 exemption. Without this, the post-fold
  /// basis stays flat at the pre-fold estimate and the pass gate summons
  /// a second summarizer over an already-folded context.
  Set<String> _staleUsageAnchorEntryIds(List<SessionRecord> path) {
    if (path.isEmpty) return const {};
    var boundary = -1;
    for (var i = 0; i < path.length; i++) {
      final entry = path[i];
      if (entry is CompactionRecord ||
          entry is HiddenRangeRecord ||
          entry is CompactCheckpointRecord) {
        boundary = i;
      }
    }
    if (!_prefixIsComplete(path)) {
      // gh-2759: a fold appended THIS OPEN advances the anchor boundary
      // even on a mid-chain path. Every anchor at or before the new
      // boundary priced the PRE-fold projection — the per-open freshness
      // exemption vouches for anchors whose request this projection
      // produced, and after the fold it no longer renders that request.
      // Fresh anchors genuinely after the boundary stay vouchable (the
      // gh-2237 live-turn rule); loaded anchors after it stay under the
      // truncation curation — reset below, as without a fresh boundary.
      if (boundary >= 0 && _appendedSinceOpen.contains(path[boundary].id)) {
        return {
          for (var i = 0; i <= boundary; i++) path[i].id,
          for (var i = boundary + 1; i < path.length; i++)
            if (!_appendedSinceOpen.contains(path[i].id)) path[i].id,
        };
      }
      return {
        for (final entry in path)
          if (!_appendedSinceOpen.contains(entry.id)) entry.id,
      };
    }
    if (boundary < 0) return const {};
    return {for (var i = 0; i < boundary; i++) path[i].id};
  }

  /// Whether [path] renders the whole prefix a report on it answered: the
  /// path reaches a tree root, or its newest [CompactionRecord] replaced
  /// the records above it with its summary AND the kept path it names is
  /// resident (a window edge cutting inside the kept range leaves the same
  /// hole — the `_keptPathResident` rule of the residency walk).
  bool _prefixIsComplete(List<SessionRecord> path) {
    if (path.first.parentId == null) return true;
    for (var i = path.length - 1; i >= 0; i--) {
      final entry = path[i];
      if (entry is! CompactionRecord) continue;
      final kept = entry.firstKeptEntryId;
      return kept.isEmpty || path.any((record) => record.id == kept);
    }
    return false;
  }

  /// Clears generation-time usage on the projected instances that came from
  /// stale entries. Structured projection emits visible message records
  /// directly, so identity (rather than text/timestamp) is the reliable link
  /// back to their source records. Custom projections remain available via
  /// [projectPath], which intentionally performs no usage normalization.
  List<Message> _resetStaleUsageAnchors(
    List<Message> messages, {
    required List<SessionRecord> sourcePath,
    required Set<String> staleEntryIds,
  }) {
    if (staleEntryIds.isEmpty) return messages;
    final staleMessages = Set<Message>.identity();
    for (final entry in sourcePath) {
      if (entry is MessageRecord && staleEntryIds.contains(entry.id)) {
        staleMessages.add(entry.message);
      }
    }
    if (staleMessages.isEmpty) return messages;
    return [
      for (final message in messages)
        if (staleMessages.contains(message))
          resetLoadedUsageAnchors([message]).single
        else
          message,
    ];
  }

  /// The classic compaction cut: everything before the LAST
  /// [CompactionRecord]'s first-kept entry drops away; returns
  /// `(kept, dropped)` — dropped is what the summary folded away
  /// (issue #266 F1a). A path with no classic compaction passes through
  /// unchanged.
  CompactionTransformLists _applyCompactionTransform(List<SessionRecord> path) {
    CompactionRecord? compaction;
    var compactionIndex = -1;
    for (var i = 0; i < path.length; i++) {
      if (path[i] is CompactionRecord) {
        compaction = path[i] as CompactionRecord;
        compactionIndex = i;
      }
    }
    if (compaction == null) return (path, const []);
    final kept = <SessionRecord>[compaction];
    final dropped = <SessionRecord>[];
    var foundFirstKept = false;
    for (var i = 0; i < compactionIndex; i++) {
      if (path[i].id == compaction.firstKeptEntryId) foundFirstKept = true;
      if (foundFirstKept) {
        kept.add(path[i]);
      } else {
        dropped.add(path[i]);
      }
    }
    for (var i = compactionIndex + 1; i < path.length; i++) {
      kept.add(path[i]);
    }
    return (kept, dropped);
  }

  List<Message> _entryToMessages(
    SessionRecord entry, {
    List<SessionRecord> classicHidden = const [],
    RecordSeqIndex? seqs,
  }) {
    return switch (entry) {
      MessageRecord(:final message) => [message],
      CustomMessageRecord(:final content, :final timestamp) => [
        UserMessage(content: content, timestamp: timestamp),
      ],
      CompactionRecord(:final summary, :final timestamp) => [
        UserMessage.text(
          '$compactionSummaryPrefix'
          '${sanitizeSummary(summary).text}'
          '$compactionSummarySuffix'
          '${_classicHiddenIndex(classicHidden, seqs)}',
          timestamp: timestamp,
        ),
      ],
      BranchSummaryRecord(:final summary, :final timestamp) =>
        summary.isEmpty
            ? const []
            : [
                UserMessage.text(
                  '$branchSummaryPrefix'
                  '${sanitizeSummary(summary).text}'
                  '$branchSummarySuffix',
                  timestamp: timestamp,
                ),
              ],
      _ => const [],
    };
  }

  /// The hidden-segments index a classic summary carries (issue #266
  /// F1a) — empty unless the cut actually folded records away.
  String _classicHiddenIndex(
    List<SessionRecord> hidden,
    RecordSeqIndex? seqs,
  ) => seqs == null || hidden.isEmpty ? '' : hiddenIndexSection(hidden, seqs);
}
