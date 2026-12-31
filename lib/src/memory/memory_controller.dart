/// Session-scoped facade over the `flutter_agent_memory` package.
///
/// Owns two [KbStorage]+[KBMemoryStore] pairs (project + user scope),
/// created lazily from an [ExecutionEnv]. Exposes `add`/`search`/`list` for
/// the memory tools and `formatPromptSection` for the system prompt.
library;

import 'dart:async';

import 'fam_api.dart'
        // 0.2.4 began exporting its own MemoryClock / MemoryRevisitReport —
        // both names belong to the harness here (memory_sync_stamp.dart /
        // memory_revisit.dart via memory_sync_event.dart).
        hide
        MemoryClock,
        MemoryRevisitReport;

import '../env/execution_env.dart';
import '../memory_config.dart';
import '../redact/redaction_pipeline.dart';
import 'execution_env_kb_storage.dart';
import 'git_mirror.dart';
import 'memory_repo_git_support.dart';
import 'memory_revisit.dart';
import 'sync/memory_offline_queue.dart';
import 'sync/memory_replica.dart';
import 'sync/memory_sync_controller.dart';
import 'sync/memory_sync_endpoint.dart';
import 'sync/memory_sync_event.dart';

/// Formats the `/memory` stats block (pure, testable): counts per type,
/// last maintenance, and the due hint.
List<String> formatMemoryStatsLines(
  List<MemoryEntry> entries,
  DateTime? lastMaintenance,
  bool maintenanceDue,
) {
  final byType = <String, int>{};
  for (final entry in entries) {
    byType[entry.type] = (byType[entry.type] ?? 0) + 1;
  }
  final lines = <String>['[Memory]', '  entries: ${entries.length}'];
  for (final type in byType.keys.toList()..sort()) {
    lines.add('  $type: ${byType[type]}');
  }
  lines.add(
    lastMaintenance == null
        ? '  last maintenance: never (/memory maintain to run)'
        : '  last maintenance: $lastMaintenance',
  );
  if (maintenanceDue) {
    lines.add('  maintenance due — /memory maintain');
  }
  return lines;
}

/// A single memory entry returned by [MemoryController.search] / [list].
final class MemoryEntry {
  const MemoryEntry({
    required this.id,
    required this.type,
    required this.text,
    this.tags = const [],
    this.importance = 0.5,
    this.scope = 'project',
    this.sensitive = false,
    this.matchKind,
    this.score,
  });

  final String id;
  final String type;
  final String text;
  final List<String> tags;
  final double importance;
  final String scope;

  /// First-class `sensitive: true` flag, or the interim `sensitive` tag
  /// (the package folds both into the same boolean, 0.3.0).
  final bool sensitive;

  /// Retrieval hint on search results (`exact`/`token`/`lemma`/`alias`/
  /// `bm25`); null for list entries.
  final String? matchKind;

  /// BM25 score on search results; null for list entries.
  final double? score;

  String get displayLine {
    final tagStr = tags.isNotEmpty ? ' [${tags.join(',')}]' : '';
    final sensitiveStr = sensitive ? ' (sensitive)' : '';
    return '($type) $text$tagStr$sensitiveStr';
  }

  /// Tool-facing line: the stable id is what update/delete take, so it must
  /// never be omitted from a search/list result (owner feedback 2026-12-17).
  String get toolLine => 'id=$id $displayLine';

  /// Search tool line: id + content + how the query matched.
  String get searchLine {
    final kind = matchKind == null ? '' : ' [match=$matchKind]';
    return '$toolLine$kind';
  }
}

/// A memory write's honest outcome (0.2.6 `remember*` contract): whether a
/// record was created or an existing one matched, and by what.
final class MemoryWriteOutcome {
  const MemoryWriteOutcome({
    required this.entry,
    required this.created,
    this.matchedBy,
  });

  final MemoryEntry entry;
  final bool created;
  final String? matchedBy;
}

/// A merge result: the kept entry and the ids actually tombstoned (unknown
/// or self-referential drop ids are not claimed as removed).
final class MemoryMergeOutcome {
  const MemoryMergeOutcome({required this.entry, required this.removedIds});

  final MemoryEntry entry;
  final List<String> removedIds;
}

/// Result of deleting memory entries by their exact normalized text.
final class MemoryTextDeletion {
  const MemoryTextDeletion({required this.ids, required this.scopes});

  final List<String> ids;
  final List<String> scopes;

  bool get isEmpty => ids.isEmpty;
}

/// Controls the agent's durable memory across sessions and projects.
final class MemoryController {
  MemoryController({
    required ExecutionEnv env,
    String? projectRoot,
    this._userRoot,
    this._llmProvider,
    this._projectStoragePath,
    this._userStoragePath,
    this.configSource,
    this.onConfigChanged,
    this.onDegrade,
    this.printSink,
    this.syncReplica,
    this.syncRunnerId,
    this.redactionConfig,
    this.gitMirror,
  }) : _env = env,
       _projectRoot = projectRoot ?? env.cwd;

  /// Runtime config freshness: invoked before every memory operation; a
  /// non-null result REPLACES the active `memory:` section — stores whose
  /// resolved path changed are dropped and re-created lazily at the new
  /// location (editing .fah/config.yaml takes effect without a restart).
  /// A thrown error keeps the current config (a mid-session yaml typo
  /// must not kill memory ops; the next successful read recovers).
  final Future<MemoryConfig?> Function()? configSource;

  /// Invoked after a config swap actually changed the resolved store
  /// paths (the host re-composes its `<memory>` prompt section here).
  final void Function()? onConfigChanged;

  /// Observability breadcrumb for the gh-1393 degrade paths (LLM-backed
  /// search falling back to keyword, an unusable scope skipped, an add
  /// retrying through the provider-less plain store). The swallows are
  /// the ticket's intent — memory tools NEVER throw — but they must not
  /// be silent: the host (app `AppLog`, CLI diagnostics) wires its log
  /// here; null keeps the historical quiet behavior.
  final void Function(String message)? onDegrade;

  /// Print interceptor for the `flutter_agent_memory` package's bare
  /// `print()` debug logs (gh-1510). The package logs with
  /// `// ignore: avoid_print` on the calling isolate; in TUI mode stdout
  /// IS the terminal, so those raw bytes interleave with the frame
  /// protocol, physically clobber cells, and the cell-diff renderer then
  /// skips repainting "unchanged" cells against the desynced grid — the
  /// screen buffer loses characters (`memory round-tripcomplete`).
  /// Every package-facing op runs inside a zone whose `print` delegates
  /// here; the CLI wires its diagnostic log. Null keeps the package's
  /// default print behavior (headless/embedders).
  final void Function(String line)? printSink;

  /// Runs [body] with `print()` redirected to [printSink]. No-op when no
  /// sink is wired. The redirect matters in TUI mode only, but the zone
  /// is cheap enough to keep unconditional there; with a null sink the
  /// body runs unwrapped so embedders observe no zone side effects.
  Future<T> _redirectPackagePrints<T>(Future<T> Function() body) {
    final sink = printSink;
    if (sink == null) return body();
    return runZoned<Future<T>>(
      body,
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) => sink(line),
      ),
    );
  }

  /// The config the current cached stores were built from (null =
  /// defaults). Only a RESOLVED-path difference triggers a swap.
  MemoryConfig? _activeConfig;

  final ExecutionEnv _env;
  final String _projectRoot;
  final String? _userRoot;
  final LlmProvider? _llmProvider;

  /// Optional storage path overrides (the `memory:` config section —
  /// git-backed memory points projectPath inside the repo). Null = the
  /// historical `<root>/.fah/memory`. Relative project paths resolve
  /// against the project root; a user path's leading `~/` expands
  /// against the user root.
  String? _projectStoragePath;
  String? _userStoragePath;

  /// The hosted-store replica (gh-2607): when non-null, project-scope
  /// adds/deletes replicate through the sync controller (write-through +
  /// durable offline queue) and [connectSync] pulls remote deltas into the
  /// local cache. The host wires it (io layer resolves the sync config's
  /// token env var — no secrets live in lib/). Null = plain local memory.
  final MemoryReplica? syncReplica;

  /// The runner identity the sync stamps carry (tie-break + audit). The
  /// host passes the id the leg already carries; a null derives a stable
  /// per-project fallback.
  final String? syncRunnerId;

  MemorySyncController? _syncController;

  /// The write-path redaction guard (gh-2607 AC6): credential-shaped
  /// values are masked BEFORE anything is stored — locally and in the
  /// sync payload. Pattern layers only (registered secrets are the
  /// prompt/tool pipeline's business); default-on, switchable off with
  /// `RedactionConfig(enabled: false)`.
  final RedactionConfig? redactionConfig;

  /// The git file layer (gh-2607 revision v1.1, AC8/AC10-12): when wired,
  /// the committed `.fah/memory/` tree carries the notes as content-
  /// addressed Markdown — boot import feeds a fresh checkout into the
  /// store (tombstones win), and a mirror pass after every project-scope
  /// mutation + sync round keeps the tree converged to the store's
  /// winners. The io host binds it (the package's `MemoryFileMirror` is
  /// `Directory`-based); null = no git layer (plain local cache + hosted
  /// sync). Boot-fixed like [syncReplica]: a mid-session `memory:`
  /// config swap does not re-bind it.
  final MemoryGitMirror? gitMirror;

  /// The boot import runs once per config generation (the first project
  /// store build); reset by [_applyConfig] when the resolved store path
  /// changes.
  bool _gitBootImportDone = false;

  RedactionPipeline? _redactor;

  RedactionPipeline get _redaction {
    if (_redactor != null) return _redactor!;
    return _redactor = RedactionPipeline(
      registeredSecrets: const [],
      config: redactionConfig ?? const RedactionConfig(),
    );
  }

  /// The lazily-built sync controller over the project store: remote adds
  /// materialize as the same note markdown the replica writes; remote
  /// deletes go through the package's deletion service (tombstone + ledger
  /// — the exact local-delete path, AC2).
  MemorySyncController? get syncController {
    final replica = syncReplica;
    if (replica == null) return null;
    if (_syncController != null) return _syncController;
    // The identity must be globally unique (gh-2607 review): a bare
    // `fa-<projectRoot>` collides across ephemeral legs that checked out
    // the same absolute path, and the colliding op ids silently dropped
    // the second offline-queued note. The default therefore carries a
    // per-process nonce; falling back is a visible degrade, not a silent
    // choice.
    final explicitRunnerId = syncRunnerId;
    final runnerId = explicitRunnerId ?? _defaultSyncRunnerId();
    return _syncController = MemorySyncController(
      replica: replica,
      queue: MemoryOfflineQueue(
        env: _env,
        root: '$_projectRoot/.fah/memory/sync',
      ),
      clock: MemoryClock(runnerId: runnerId),
      onDegrade: onDegrade,
      onRemoteAdd: (event) async {
        final storage = _projectStorage;
        if (storage == null) return;
        await storage.writeEntity(
          'note',
          event.noteId,
          KbMemoryReplica.renderSyncNote(event),
        );
      },
      onRemoteDelete: (noteId, _) async {
        final storage = _projectStorage;
        if (storage == null) return;
        await _kbStoreFor('project', storage).deleteRecord(noteId);
      },
    );
  }

  /// The machine-unique default sync identity: the shared project-root
  /// stem plus a per-process nonce (gh-2607 review — two legs that
  /// checked out the same absolute path minted colliding op ids). The
  /// fallback is a visible degrade: a runner that wants a stable identity
  /// pins it via `$fahRunnerIdEnv` or `memory.sync.runnerId`.
  String _defaultSyncRunnerId() {
    final runnerId = MemorySyncEndpoint.defaultRunnerId('fa-$_projectRoot');
    onDegrade?.call(
      'memory sync: no explicit runner id — using the machine-unique '
      'default "$runnerId" (set $fahRunnerIdEnv or memory.sync.runnerId '
      'to pin one)',
    );
    return runnerId;
  }

  /// One connect round against the hosted store: drains the offline queue,
  /// pulls remote deltas into the local cache. Null when no replica is
  /// wired (plain local memory); never throws on a degraded backend — the
  /// outcome reports `offline: true` and the tools keep working locally.
  Future<MemorySyncOutcome?> connectSync() async {
    await _refreshConfig();
    final controller = syncController;
    if (controller == null) return null;
    await projectStore; // the local cache must exist to receive pulls
    final outcome = await controller.sync();
    // The pulled deltas materialized in the cache — project them into the
    // git tree too (AC8: the checkout always mirrors the store's winners).
    await _runGitMirrorPass();
    return outcome;
  }

  /// The full revisit pass (gh-2607 AC5): one sweep over ALL project
  /// notes — duplicates (same content fingerprint) and explicitly
  /// self-timed facts are NAMED in a removal report appended under
  /// `.fah/memory/revisit/`. The tombstoning itself is gated: by default
  /// the pass only reports (gh-2607 review — a regex cannot tell "still
  /// true" from "stale", and the deletion is irreversible across all
  /// replicas, so an ordinary scheduled maintain must never reap); pass
  /// `reap: true` (`/memory maintain --reap`) to delete exactly the
  /// reported list through the tombstone path (which also propagates the
  /// deletions via sync). Returns the report; never throws on a broken
  /// note (the raw first line stands in for an unparseable body).
  Future<MemoryRevisitReport> revisit({bool reap = false}) async {
    await _refreshConfig();
    await projectStore;
    final storage = _projectStorage!;
    final parser = KBFileParser();
    final notes = <MemoryRevisitNote>[];
    for (final id in await storage.listEntityIds('note')) {
      final raw = await storage.readEntity('note', id);
      if (raw == null) continue;
      try {
        notes.add(MemoryRevisitNote(id: id, text: parser.parseNote(raw).text));
      } on Object {
        notes.add(MemoryRevisitNote(id: id, text: _firstLine(raw)));
      }
    }
    final report = MemoryRevisit.revisit(notes);
    if (reap) {
      for (final removal in report.removals) {
        await delete(removal.id, scope: 'project');
      }
      // The reaped tombstones must land in the git tree too (deletion is
      // real across checkouts, not only across replicas).
      await _runGitMirrorPass();
    }
    await _appendRevisitReport(report);
    return report;
  }

  String get _revisitDir => '$_projectRoot/.fah/memory/revisit';

  Future<void> _appendRevisitReport(MemoryRevisitReport report) async {
    final existing = (await _env.listDir(_revisitDir)).valueOrNull;
    final seq = (existing?.length ?? 0) + 1;
    final buffer = StringBuffer()..writeln('# Memory revisit report');
    buffer.writeln(
      'removed: ${report.removals.length}, '
      'kept: ${report.keptIds.length}',
    );
    for (final removal in report.removals) {
      buffer.writeln('- ${removal.id}: ${removal.reason}');
    }
    if (report.removals.isEmpty) buffer.writeln('- nothing to remove');
    final result = await _env.writeFile(
      '$_revisitDir/report-${seq.toString().padLeft(6, '0')}.md',
      buffer.toString(),
    );
    if (result.isErr) {
      onDegrade?.call(
        'memory revisit: report write failed: ${result.errorOrNull}',
      );
    }
  }

  /// The latest revisit report content (null when the pass never ran).
  Future<String?> lastRevisitReport() async {
    final existing = (await _env.listDir(_revisitDir)).valueOrNull;
    if (existing == null || existing.isEmpty) return null;
    final names = existing.map((e) => e.name).toList()..sort();
    final latest = names.last;
    return (await _env.readTextFile('$_revisitDir/$latest')).valueOrNull;
  }

  ExecutionEnvKbStorage? _projectStorage;
  ExecutionEnvKbStorage? _userStorage;
  KBMemoryStore? _projectStore;
  KBMemoryStore? _userStore;
  KBMemoryStore? _projectPlainStore;
  KBMemoryStore? _userPlainStore;

  /// Lazily initializes the project-scope store + search engine.
  Future<KBMemoryStore> get projectStore async {
    if (_projectStore != null) return _projectStore!;
    _projectStorage = ExecutionEnvKbStorage(_env, _resolvedProjectPath());
    await _projectStorage!.initialize();
    // Git-backed memory: the store dir carries .gitignore (derived
    // artifacts never committed) + .gitattributes (union merge drivers).
    // Idempotent — appends only missing lines, never touches user content.
    // Project scope only: the user store is machine-local by design.
    // ensureGitSupport() covers the library's own file layout; the harness
    // adapter's singular entity dirs need their own union driver lines
    // (memory_repo_git_support.dart).
    await MemoryRepoInit(_projectStorage!).ensureGitSupport();
    await ensureHarnessMergeDrivers(_projectStorage!);
    _projectStore = KBMemoryStore(_projectStorage!, provider: _llmProvider);
    // Git file layer (AC8): the checkout feeds the store BEFORE its first
    // use — a fresh runner leg sees prior legs' memory with no backend —
    // then one pass projects the merged state back (idempotent no-op when
    // the tree already matches the store).
    await _runGitBootImport();
    return _projectStore!;
  }

  /// Boot import + one mirror pass, once per config generation. Degrades
  /// visibly, never throws — the git layer is an optimization over the
  /// checkout, and the memory tools must keep working without it.
  Future<void> _runGitBootImport() async {
    if (_gitBootImportDone) return;
    final mirror = gitMirror;
    if (mirror == null) return;
    _gitBootImportDone = true;
    try {
      await mirror.importFromGit();
      await mirror.projectToGit();
    } on Object catch (error) {
      onDegrade?.call('memory git mirror: boot import failed: $error');
    }
  }

  /// Mirror pass (store → git tree) after a project-scope mutation or a
  /// sync round. Degrades visibly, never throws.
  Future<void> _runGitMirrorPass() async {
    final mirror = gitMirror;
    if (mirror == null) return;
    try {
      await mirror.projectToGit();
    } on Object catch (error) {
      onDegrade?.call('memory git mirror: pass failed: $error');
    }
  }

  /// Lazily initializes the user-scope store + search engine.
  Future<KBMemoryStore?> get userStore async {
    if (_userRoot == null) return null;
    if (_userStore != null) return _userStore;
    _userStorage = ExecutionEnvKbStorage(_env, _resolvedUserPath());
    await _userStorage!.initialize();
    _userStore = KBMemoryStore(_userStorage!, provider: _llmProvider);
    return _userStore!;
  }

  /// Re-reads the injected config source and swaps the stores when the
  /// resolved paths changed. Called at the entry of every public
  /// operation; a null source is the plain boot-fixed behavior.
  Future<void> _refreshConfig() async {
    final source = configSource;
    if (source == null) return;
    final MemoryConfig? next;
    try {
      next = await source();
    } on Object {
      return; // keep the current config; the next read may recover
    }
    if (next == null) return;
    if (_sameResolution(next)) {
      _activeConfig ??= next;
      return;
    }
    await _applyConfig(next);
  }

  /// Whether [next] resolves to the SAME store paths as the active
  /// config (the active null = the constructor-injected paths).
  bool _sameResolution(MemoryConfig next) {
    final active =
        _activeConfig ??
        MemoryConfig(
          projectPath: _projectStoragePath,
          userPath: _userStoragePath,
        );
    if (active.resolveProjectPath(_projectRoot) !=
        next.resolveProjectPath(_projectRoot)) {
      return false;
    }
    final userRoot = _userRoot;
    if (userRoot == null) return true;
    return active.resolveUserPath(userRoot) == next.resolveUserPath(userRoot);
  }

  /// Swaps to [next]: updates the raw paths, drops every cached store —
  /// the next access re-initializes at the new location — and notifies
  /// the host. The plain (provider-less fallback) stores ride the same
  /// reset: a stale `KBMemoryStore` over the previous storage root would
  /// land the next fallback write in the abandoned location (gh-1393
  /// rework).
  Future<void> _applyConfig(MemoryConfig next) async {
    _activeConfig = next;
    _projectStoragePath = next.projectPath;
    _userStoragePath = next.userPath;
    _projectStorage = null;
    _projectStore = null;
    _projectPlainStore = null;
    _userStorage = null;
    _userStore = null;
    _userPlainStore = null;
    // The store generation changed — the next project store build re-runs
    // the git boot import against the NEW location.
    _gitBootImportDone = false;
    onConfigChanged?.call();
  }

  // The resolution rules live in MemoryConfig (the `memory:` yaml
  // section) — one source of truth, shared with the config consumers.
  String _resolvedProjectPath() => MemoryConfig(
    projectPath: _projectStoragePath,
  ).resolveProjectPath(_projectRoot);

  String _resolvedUserPath() =>
      MemoryConfig(userPath: _userStoragePath).resolveUserPath(_userRoot!);

  /// Adds a memory entry (project scope by default).
  Future<MemoryEntry> add({
    required String text,
    String type = 'note',
    List<String> tags = const [],
    double importance = 0.5,
    String scope = 'project',
    bool sensitive = false,
  }) async => (await remember(
    text: text,
    type: type,
    tags: tags,
    importance: importance,
    scope: scope,
    sensitive: sensitive,
  )).entry;

  /// Upsert a durable note and report honestly whether it was created
  /// (0.2.6 `rememberNote`): an identical normalized fact returns the
  /// EXISTING record with `created=false` and its stable id, never a
  /// phantom save. `add` is the entry-only compatibility wrapper.
  Future<MemoryWriteOutcome> remember({
    required String text,
    String type = 'note',
    List<String> tags = const [],
    double importance = 0.5,
    String scope = 'project',
    bool sensitive = false,
  }) => _redirectPackagePrints(
    () => _rememberImpl(
      text: text,
      type: type,
      tags: tags,
      importance: importance,
      scope: scope,
      sensitive: sensitive,
    ),
  );

  Future<MemoryWriteOutcome> _rememberImpl({
    required String text,
    required String type,
    required List<String> tags,
    required double importance,
    required String scope,
    required bool sensitive,
  }) async {
    await _refreshConfig();
    // The redaction guard runs FIRST (AC6): the masked text is what the
    // local store, the sync payload, and the returned entry all carry.
    final masked = _redaction.redact(text);
    final maskedTags = [for (final tag in tags) _redaction.redact(tag)];
    final store = scope == 'user' ? await userStore : await projectStore;
    if (store == null) {
      return MemoryWriteOutcome(
        entry: MemoryEntry(
          id: 'no-store',
          type: type,
          text: masked,
          tags: maskedTags,
          importance: importance,
          scope: scope,
          sensitive: sensitive,
        ),
        created: false,
        matchedBy: 'no-store',
      );
    }
    final result = await _rememberNoteAnyhow(
      store,
      scope: scope,
      text: masked,
      tags: maskedTags,
      importance: importance,
      sensitive: sensitive,
    );
    if (scope == 'project' && result.created) {
      await _replicateOrDegrade(
        () async {
          await syncController?.replicateAdd(
            noteId: result.record.id,
            text: result.record.text,
            tags: result.record.tags,
            sensitive: result.record.sensitive,
          );
        },
        what: 'memory_add: sync rejected the note',
        noteId: result.record.id,
      );
      await _runGitMirrorPass();
    }
    return MemoryWriteOutcome(
      entry: _fromRecord(result.record, scope),
      created: result.created,
      matchedBy: result.matchedBy,
    );
  }

  /// Dry-run the exact note write (0.2.6 `previewNote`): enrichment runs,
  /// nothing is stored, replicated, or mirrored. `created=false` means the
  /// text already matches an existing record.
  Future<MemoryWriteOutcome> preview({
    required String text,
    List<String> tags = const [],
    double importance = 0.5,
    String scope = 'project',
    bool sensitive = false,
  }) => _redirectPackagePrints(
    () => _previewImpl(
      text: text,
      tags: tags,
      importance: importance,
      scope: scope,
      sensitive: sensitive,
    ),
  );

  Future<MemoryWriteOutcome> _previewImpl({
    required String text,
    required List<String> tags,
    required double importance,
    required String scope,
    required bool sensitive,
  }) async {
    await _refreshConfig();
    final masked = _redaction.redact(text);
    final maskedTags = [for (final tag in tags) _redaction.redact(tag)];
    final store = scope == 'user' ? await userStore : await projectStore;
    if (store == null) {
      return MemoryWriteOutcome(
        entry: MemoryEntry(
          id: 'no-store',
          type: 'note',
          text: masked,
          tags: maskedTags,
          importance: importance,
          scope: scope,
          sensitive: sensitive,
        ),
        created: false,
        matchedBy: 'no-store',
      );
    }
    final result = await _previewNoteAnyhow(
      store,
      scope: scope,
      text: masked,
      tags: maskedTags,
      importance: importance,
      sensitive: sensitive,
    );
    return MemoryWriteOutcome(
      entry: _fromRecord(result.record, scope),
      created: result.created,
      matchedBy: result.matchedBy,
    );
  }

  /// Replicates a project-scope write, downgrading (never throwing) on a
  /// rejection: the note stays in the local cache, the breadcrumb says so
  /// (E4's explicit error, E1's never-silent drop — memory tools never
  /// throw).
  Future<void> _replicateOrDegrade(
    Future<void> Function()? replicate, {
    required String what,
    required String noteId,
  }) async {
    if (replicate == null) return;
    try {
      await replicate();
    } on Object catch (error) {
      onDegrade?.call('$what ($noteId): $error');
    }
  }

  /// gh-1393: an LLM-backed enrichment failure (the iOS "Invalid core"
  /// crash family) must not lose a memory — the raw text is the payload,
  /// enrichment only adds area/topic/tag metadata. Retry through a
  /// provider-less view of the same storage (enrichment no-ops), so the
  /// save lands with keyword-only metadata. The storage fields are
  /// REBUILT from the resolved paths when a config swap nulled them
  /// mid-flight (never a force-unwrap crash on the never-throw path);
  /// the plain stores are cached per config generation and reset by
  /// [_applyConfig].
  Future<MemoryWriteResult> _rememberNoteAnyhow(
    KBMemoryStore store, {
    required String scope,
    required String text,
    required List<String> tags,
    required double importance,
    required bool sensitive,
  }) async {
    try {
      return await store.rememberNote(
        text,
        tags: tags,
        area: scope,
        importance: importance,
        author: 'agent',
        sensitive: sensitive,
      );
    } on Object catch (error) {
      onDegrade?.call(
        'memory_add: LLM enrichment failed, saving without it '
        '($scope): $error',
      );
      final plain = _plainStoreFor(scope);
      try {
        return await plain.rememberNote(
          text,
          tags: tags,
          area: scope,
          importance: importance,
          author: 'agent',
          sensitive: sensitive,
        );
      } on Object catch (fallbackError) {
        onDegrade?.call(
          'memory_add: plain-store fallback failed too ($scope): '
          '$fallbackError',
        );
        rethrow;
      }
    }
  }

  Future<MemoryWriteResult> _previewNoteAnyhow(
    KBMemoryStore store, {
    required String scope,
    required String text,
    required List<String> tags,
    required double importance,
    required bool sensitive,
  }) async {
    try {
      return await store.previewNote(
        text,
        tags: tags,
        area: scope,
        importance: importance,
        author: 'agent',
        sensitive: sensitive,
      );
    } on Object catch (error) {
      onDegrade?.call(
        'memory_add: preview enrichment failed, using the plain store '
        '($scope): $error',
      );
      return _plainStoreFor(scope).previewNote(
        text,
        tags: tags,
        area: scope,
        importance: importance,
        author: 'agent',
        sensitive: sensitive,
      );
    }
  }

  KBMemoryStore _plainStoreFor(String scope) => scope == 'user'
      ? (_userPlainStore ??= KBMemoryStore(
          _userStorage ??= ExecutionEnvKbStorage(_env, _resolvedUserPath()),
        ))
      : (_projectPlainStore ??= KBMemoryStore(
          _projectStorage ??= ExecutionEnvKbStorage(
            _env,
            _resolvedProjectPath(),
          ),
        ));

  /// Deletes a memory entry by id. With no explicit [scope], scans project
  /// then user storage. Returns the scope it was deleted from, or null when
  /// the id exists in neither.
  Future<String?> delete(String id, {String? scope}) =>
      _redirectPackagePrints(() => _deleteImpl(id, scope: scope));

  Future<String?> _deleteImpl(String id, {String? scope}) async {
    await _refreshConfig();
    final candidateScopes = <String>[
      if (scope != null)
        scope
      else ...[
        'project',
        if (_userRoot != null) 'user',
      ],
    ];
    for (final s in candidateScopes) {
      if (s == 'user') {
        await userStore; // no-op when there is no user root
        if (_userStorage == null) continue;
        if (await _kbStoreFor('user', _userStorage!).deleteRecord(id)) {
          return s;
        }
      } else {
        await projectStore;
        if (await _kbStoreFor('project', _projectStorage!).deleteRecord(id)) {
          await _replicateOrDegrade(
            () async {
              await syncController?.replicateDelete(id);
            },
            what: 'memory_delete: sync rejected the tombstone',
            noteId: id,
          );
          await _runGitMirrorPass();
          return s;
        }
      }
    }
    return null;
  }

  final Map<String, KBMemoryStore> _kbStores = {};

  /// The [KBMemoryStore] for [scope] — delete MUST go through it (not the
  /// raw storage): its MemoryDeletionService writes tombstones + bumps the
  /// revision so consolidation cannot resurrect deleted entries.
  KBMemoryStore _kbStoreFor(String scope, KbStorage storage) =>
      _kbStores[scope] ??= KBMemoryStore(storage, source: 'fa-$scope');

  /// Updates an existing entry by stable id, preserving that id.
  ///
  /// Returns null when no scope holds [id]. Project-scope updates replicate
  /// as an upsert for the same note id, then run the git mirror pass.
  Future<MemoryEntry?> update(
    String id, {
    String? text,
    List<String>? tags,
    String? scope,
    bool? sensitive,
  }) => _redirectPackagePrints(
    () => _updateImpl(
      id,
      text: text,
      tags: tags,
      scope: scope,
      sensitive: sensitive,
    ),
  );

  Future<MemoryEntry?> _updateImpl(
    String id, {
    String? text,
    List<String>? tags,
    String? scope,
    bool? sensitive,
  }) async {
    await _refreshConfig();
    final candidateScopes = <String>[
      if (scope != null)
        scope
      else ...[
        'project',
        if (_userRoot != null) 'user',
      ],
    ];
    final maskedText = text == null ? null : _redaction.redact(text);
    final maskedTags = tags == null
        ? null
        : [for (final tag in tags) _redaction.redact(tag)];
    for (final s in candidateScopes) {
      final KbStorage? storage;
      if (s == 'user') {
        if (await userStore == null) continue;
        storage = _userStorage;
      } else {
        await projectStore;
        storage = _projectStorage;
      }
      if (storage == null) continue;
      final store = _kbStoreFor(s, storage);
      if (await store.findById(id) == null) continue;
      final updated = await store.updateRecord(
        id,
        text: maskedText,
        tags: maskedTags,
        sensitive: sensitive,
      );
      if (s == 'project') {
        await _replicateOrDegrade(
          () async {
            await syncController?.replicateAdd(
              noteId: id,
              text: updated.text,
              tags: updated.tags,
              sensitive: updated.sensitive,
            );
          },
          what: 'memory_update: sync rejected the update',
          noteId: id,
        );
        await _runGitMirrorPass();
      }
      return _fromRecord(updated, s);
    }
    return null;
  }

  /// Merges duplicate entries into [keepId] (0.2.6 `mergeRecords`): tags
  /// and relations union, dropped ids are tombstoned recoverably, and the
  /// project-scope merge replicates the kept upsert + every removed id.
  /// Returns null when no scope holds [keepId].
  Future<MemoryMergeOutcome?> merge(
    String keepId,
    List<String> dropIds, {
    bool mergeTags = true,
    bool mergeRelations = true,
    bool appendText = false,
    String? scope,
  }) => _redirectPackagePrints(
    () => _mergeImpl(
      keepId,
      dropIds,
      mergeTags: mergeTags,
      mergeRelations: mergeRelations,
      appendText: appendText,
      scope: scope,
    ),
  );

  Future<MemoryMergeOutcome?> _mergeImpl(
    String keepId,
    List<String> dropIds, {
    required bool mergeTags,
    required bool mergeRelations,
    required bool appendText,
    String? scope,
  }) async {
    await _refreshConfig();
    final candidateScopes = <String>[
      if (scope != null)
        scope
      else ...[
        'project',
        if (_userRoot != null) 'user',
      ],
    ];
    for (final s in candidateScopes) {
      final KbStorage? storage;
      if (s == 'user') {
        if (await userStore == null) continue;
        storage = _userStorage;
      } else {
        await projectStore;
        storage = _projectStorage;
      }
      if (storage == null) continue;
      final store = _kbStoreFor(s, storage);
      if (await store.findById(keepId) == null) continue;
      final existingDrops = <String>[];
      for (final id in dropIds.toSet()) {
        if (id == keepId) continue;
        if (await store.findById(id) != null) existingDrops.add(id);
      }
      final merged = await store.mergeRecords(
        keepId,
        existingDrops,
        mergeTags: mergeTags,
        mergeRelations: mergeRelations,
        appendText: appendText,
      );
      if (s == 'project' && existingDrops.isNotEmpty) {
        await _replicateOrDegrade(
          () async {
            await syncController?.replicateAdd(
              noteId: keepId,
              text: merged.text,
              tags: merged.tags,
              sensitive: merged.sensitive,
            );
          },
          what: 'memory_merge: sync rejected the kept upsert',
          noteId: keepId,
        );
        for (final id in existingDrops) {
          await _replicateOrDegrade(
            () async {
              await syncController?.replicateDelete(id);
            },
            what: 'memory_merge: sync rejected the tombstone',
            noteId: id,
          );
        }
        await _runGitMirrorPass();
      }
      return MemoryMergeOutcome(
        entry: _fromRecord(merged, s),
        removedIds: existingDrops,
      );
    }
    return null;
  }

  /// Deletes every entry whose exact normalized text matches [text].
  ///
  /// Returns null when nothing matched. Project-scope deletions replicate
  /// tombstones for every removed id, then run the git mirror pass.
  Future<MemoryTextDeletion?> deleteByText(String text, {String? scope}) =>
      _redirectPackagePrints(() => _deleteByTextImpl(text, scope: scope));

  Future<MemoryTextDeletion?> _deleteByTextImpl(
    String text, {
    String? scope,
  }) async {
    await _refreshConfig();
    final candidateScopes = <String>[
      if (scope != null)
        scope
      else ...[
        'project',
        if (_userRoot != null) 'user',
      ],
    ];
    final ids = <String>[];
    final deletedScopes = <String>[];
    for (final s in candidateScopes) {
      if (s == 'user') {
        await userStore;
      } else {
        await projectStore;
      }
      final storage = s == 'user' ? _userStorage : _projectStorage;
      if (storage == null) continue;
      final result = await _kbStoreFor(s, storage).deleteRecordByText(text);
      if (result.deletedIds.isEmpty) continue;
      ids.addAll(result.deletedIds);
      deletedScopes.add(s);
      if (s == 'project') {
        for (final id in result.deletedIds) {
          await _replicateOrDegrade(
            () async {
              await syncController?.replicateDelete(id);
            },
            what: 'memory_delete: sync rejected the tombstone',
            noteId: id,
          );
        }
        await _runGitMirrorPass();
      }
    }
    if (ids.isEmpty) return null;
    return MemoryTextDeletion(ids: ids, scopes: deletedScopes);
  }

  /// Searches both scopes (project first, then user) via the package's
  /// 0.3.0 BM25 retrieval (RU/EN normalization + alias hook), not the old
  /// LLM-backed `KBSearchEngine`. Every hit carries its id and match kind.
  ///
  /// [sensitive] null = all, true = only sensitive, false = exclude.
  Future<List<MemoryEntry>> search(
    String query, {
    int limit = 10,
    String? scope,
    List<String>? tags,
    bool? sensitive,
  }) => _redirectPackagePrints(
    () => _searchImpl(
      query,
      limit: limit,
      scope: scope,
      tags: _normalizeTagFilter(tags),
      sensitive: sensitive,
    ),
  );

  Future<List<MemoryEntry>> _searchImpl(
    String query, {
    int limit = 10,
    String? scope,
    List<String>? tags,
    bool? sensitive,
  }) async {
    await _refreshConfig();
    final results = <MemoryEntry>[];
    await projectStore; // ensure initialized
    if (scope == null || scope == 'project') {
      await _searchScope(
        _projectStore,
        query,
        limit,
        'project',
        tags,
        sensitive,
        results,
      );
    }
    if ((scope == null || scope == 'user') && results.length < limit) {
      await userStore;
      await _searchScope(
        _userStore,
        query,
        limit - results.length,
        'user',
        tags,
        sensitive,
        results,
      );
    }
    return results;
  }

  /// Searches one scope and appends matching results to [results].
  Future<void> _searchScope(
    KBMemoryStore? store,
    String query,
    int limit,
    String scope,
    List<String>? tags,
    bool? sensitive,
    List<MemoryEntry> results,
  ) async {
    if (store == null) return;
    try {
      // `sensitive: true` is a post-filter in the package API: ask for a
      // wide page, then keep only flagged records up to the caller limit.
      final hits = await store.search(
        query,
        limit: sensitive == true ? 1000 : limit,
        tags: tags,
        includeSensitive: sensitive != false,
      );
      for (final hit in hits) {
        if (results.length >= limit) break;
        final entry = _fromRecord(
          hit.record,
          scope,
          matchKind: hit.kind.name,
          score: hit.score,
        );
        if (sensitive == true && !entry.sensitive) continue;
        results.add(entry);
      }
    } on Object catch (error) {
      // A memory tool NEVER throws: skip this scope, the other may answer.
      onDegrade?.call('memory_search: $scope scope skipped: $error');
    }
  }

  /// Lists entries from both scopes (project first, then user).
  ///
  /// [limit] null means ALL entries; [scope] restricts the scan; [tags]
  /// filters any-of, case-insensitively (`sensitive` is the reserved marker
  /// for addresses/contact facts).
  Future<List<MemoryEntry>> list({
    int? limit = 20,
    String? scope,
    List<String>? tags,
    bool? sensitive,
  }) => _redirectPackagePrints(
    () => _listImpl(
      limit: limit,
      scope: scope,
      tags: _normalizeTagFilter(tags),
      sensitive: sensitive,
    ),
  );

  /// Tag-only retrieval backing `memory_search(tags: [...])`: any-of
  /// [tags], project scope first then user, `[match=tag]` attribution.
  ///
  /// The [list] path stamps `matchKind` so tool output names how each
  /// entry matched; empty [tags] returns nothing instead of listing all
  /// notes (the store treats an empty requested set as "no filter").
  Future<List<MemoryEntry>> searchByTags(
    List<String> tags, {
    int limit = 20,
    String? scope,
    bool? sensitive,
  }) async {
    final filter = _normalizeTagFilter(tags);
    if (filter == null || filter.isEmpty) return const [];
    final entries = await list(
      limit: limit,
      scope: scope,
      tags: filter,
      sensitive: sensitive,
    );
    return [
      for (final entry in entries)
        MemoryEntry(
          id: entry.id,
          type: entry.type,
          text: entry.text,
          tags: entry.tags,
          importance: entry.importance,
          scope: entry.scope,
          sensitive: entry.sensitive,
          matchKind: 'tag',
        ),
    ];
  }

  /// Expands `#`-prefixed tag filters into both the given and the bare
  /// form and drops blanks, so `#review-watch` reaches notes tagged
  /// `review-watch` (system tags carry `#note`, user/role tags are stored
  /// bare; the store matches tag strings exactly after lowercasing).
  /// Null stays null (= no filter); an all-blank list degrades to null
  /// rather than an empty set (which the store reads as "no filter").
  static List<String>? _normalizeTagFilter(List<String>? tags) {
    if (tags == null) return null;
    final out = <String>{};
    for (final tag in tags) {
      final trimmed = tag.trim();
      if (trimmed.isEmpty) continue;
      out.add(trimmed);
      final bare = trimmed.replaceFirst(RegExp(r'^#+'), '');
      if (bare.isNotEmpty && bare != trimmed) out.add(bare);
    }
    return out.isEmpty ? null : out.toList();
  }

  Future<List<MemoryEntry>> _listImpl({
    int? limit = 20,
    String? scope,
    List<String>? tags,
    bool? sensitive,
  }) async {
    if (limit != null && limit <= 0) return const [];
    await _refreshConfig();
    final results = <MemoryEntry>[];
    await projectStore;
    if (scope == null || scope == 'project') {
      await _listScope(
        _projectStore,
        'project',
        limit,
        tags,
        sensitive,
        results,
      );
    }
    if (scope == null || scope == 'user') {
      await userStore;
      final remaining = limit == null ? null : limit - results.length;
      if (remaining == null || remaining > 0) {
        await _listScope(
          _userStore,
          'user',
          remaining,
          tags,
          sensitive,
          results,
        );
      }
    }
    return results;
  }

  /// Appends up to [limit] note records of one scope's store.
  Future<void> _listScope(
    KBMemoryStore? store,
    String scope,
    int? limit,
    List<String>? tags,
    bool? sensitive,
    List<MemoryEntry> results,
  ) async {
    if (store == null || limit == 0) return;
    final records = await store.list(
      type: 'note',
      tags: tags,
      sortBy: 'lastAccessed',
      limit: limit,
      sensitive: sensitive,
    );
    results.addAll(records.map((record) => _fromRecord(record, scope)));
  }

  MemoryEntry _fromRecord(
    MemoryRecord record,
    String scope, {
    String? matchKind,
    double? score,
  }) => MemoryEntry(
    id: record.id,
    type: record.entityType,
    text: record.text,
    tags: record.tags,
    importance: record.importance,
    scope: scope,
    sensitive: record.sensitive,
    matchKind: matchKind,
    score: score,
  );

  /// Formats a ≤2 KiB `<memory>` block for the system prompt.
  Future<String> formatPromptSection() async {
    await _refreshConfig();
    final entries = await list(limit: 15);
    if (entries.isEmpty) return '';
    final lines = <String>[
      '<memory>',
      'Durable facts from past sessions (memory_search finds more):',
    ];
    for (final entry in entries) {
      final line = '  ${entry.displayLine}';
      if (lines.join('\n').length + line.length + 10 > 2000) break;
      lines.add(line);
    }
    lines.add('</memory>');
    return lines.join('\n');
  }

  /// Phase 2: runs `maintainMemoryLevels()` + `consolidate()` on both
  /// scopes sequentially (smol-role cost class). Guarded: a second call
  /// while one runs is a no-op returning `false`. Consolidation needs an
  /// LLM provider — without one only level maintenance runs. The revisit
  /// pass runs REPORT-only here; pass `reap: true` to also tombstone the
  /// reported stale notes (the `/memory maintain --reap` opt-in).
  Future<bool> maintain({bool reap = false}) =>
      _redirectPackagePrints(() => _maintainImpl(reap: reap));

  Future<bool> _maintainImpl({bool reap = false}) async {
    await _refreshConfig();
    if (_maintaining) return false;
    _maintaining = true;
    try {
      // The gh-2607 revisit pass runs FIRST: the removal report names
      // duplicates and self-timed notes; actual tombstoning happens only
      // with the explicit reap opt-in (a scheduled maintain must never
      // silently delete across replicas). A revisit deletion must not
      // re-enter consolidation as a live note. Never fatal: a broken
      // revisit degrades, maintenance continues.
      try {
        await revisit(reap: reap);
      } on Object catch (error) {
        onDegrade?.call('memory maintain: revisit pass failed: $error');
      }
      for (final store in [await projectStore, await userStore]) {
        if (store == null) continue;
        await store.maintainMemoryLevels();
        if (_llmProvider != null) {
          try {
            await store.consolidate();
          } on Object {
            // Consolidation is best-effort: stale summary, LLM hiccup, or
            // a concurrent write all skip this cycle (phase 2 spec).
          }
        }
      }
      await _writeMaintenanceStamp();
      return true;
    } finally {
      _maintaining = false;
    }
  }

  bool _maintaining = false;

  /// True while a [maintain] run is in flight (the phase 2 running guard).
  bool get isMaintaining => _maintaining;

  /// Reads the last-maintenance timestamp (null when never maintained).
  Future<DateTime?> lastMaintenanceAt() async {
    final info = await _env.fileInfo(_maintenanceStampPath);
    final mtimeMs = info.valueOrNull?.mtimeMs;
    if (mtimeMs == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(mtimeMs);
  }

  /// True when maintenance is due: never run, or > [maxMaintenanceAge] old.
  Future<bool> maintenanceDue() async {
    final last = await lastMaintenanceAt();
    if (last == null) return true;
    return DateTime.now().difference(last) > maxMaintenanceAge;
  }

  String get _maintenanceStampPath =>
      '$_projectRoot/.fah/memory/.last_maintenance';

  /// Maintenance cadence: due when the last run is older than 24 h.
  static const maxMaintenanceAge = Duration(hours: 24);

  Future<void> _writeMaintenanceStamp() async {
    await _env.writeFile(_maintenanceStampPath, '');
  }

  /// Counters backing the add-trigger (phase 2): after
  /// [addsBeforeMaintenance] `memory_add` calls the next idle moment runs
  /// [maintain] (debounced by the host).
  int _addsSinceMaintenance = 0;
  static const addsBeforeMaintenance = 20;

  /// Records an `add` toward the maintenance counter. Returns true when the
  /// threshold was just crossed (host should schedule maintenance).
  bool noteAddForMaintenance() =>
      ++_addsSinceMaintenance >= addsBeforeMaintenance;

  String _firstLine(String text) {
    final idx = text.indexOf('\n');
    return idx < 0 ? text : text.substring(0, idx);
  }
}
