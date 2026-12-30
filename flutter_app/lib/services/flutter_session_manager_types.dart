// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// The session-manager value types (gh-2864 rework): the managed-session
// handle, the typed failures, the production lease-store policy and the
// subagent-parent relink helpers. Split out of flutter_session_manager.dart
// (partless, per the crap4dart aggregate-loc lens) and re-exported by the
// manager so its import surface is unchanged.
import 'package:flutter/foundation.dart';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_lease_registry.dart';
import 'package:fa/services/cloud/drive_session_lease_store.dart';
import 'package:fa/services/session_listing.dart' show mergeSessionsAcrossRoots;

final class FlutterManagedSession {
  /// Creates a managed session. [createdAt] defaults to now (fresh session);
  /// disk-opened sessions pass their file-header creation time.
  FlutterManagedSession({
    required this.id,
    required this.service,
    DateTime? createdAt,
    DateTime? lastUpdatedAt,
  }) : createdAt = createdAt ?? DateTime.now(),
       lastUpdatedAt = lastUpdatedAt ?? createdAt ?? DateTime.now();

  /// Session id (uuidv7).
  final String id;

  /// The agent service driving this session.
  final AgentService service;

  /// When the session was created (drives the date-derived display title).
  final DateTime createdAt;

  /// When the session was last modified on disk. For live sessions this is
  /// captured from [SessionMetadata] on open, or [createdAt] for fresh ones.
  final DateTime lastUpdatedAt;
}

/// Manages several concurrent [AgentService] sessions for the Flutter chat
/// UI. Shared resources (env, repo) are injected once; per-session resources
/// (the [AgentService]) are created lazily.
///
/// The load budget ([maxSessionLoadBytes], issue #381) is the instant-open
/// ceiling: sessions over it open through the windowed loader (tail window
/// + paged history), including last-active restore at boot — the typed
/// [SessionTooLargeException] survives only as the guard on the one path
/// that would still whole-file read them: a failed windowed open degrading
/// to a FULL open (the 2026-09-10 macOS freeze mode).
final class SessionTooLargeException implements Exception {
  /// Creates the exception.
  SessionTooLargeException(this.metadata, this.limitBytes);

  /// The refused session.
  final SessionMetadata metadata;

  /// The configured load budget in bytes.
  final int limitBytes;

  @override
  String toString() =>
      'Session ${metadata.id} is too large to load '
      '(${metadata.sizeBytes} bytes > $limitBytes limit)';
}

/// A session delete failed (issue #863): the id resolved to nothing (a
/// stale drawer row, deleted elsewhere, or an env/repo mismatch) or the
/// delete did not stick. The UI surfaces this instead of keeping the row
/// silently — a delete is never a silent no-op.
final class SessionDeleteException implements Exception {
  /// Creates the exception.
  SessionDeleteException(
    this.sessionId, {
    this.reason =
        'is not in the '
        'session store (stale row — nothing was deleted)',
  });

  /// The id that could not be deleted.
  final String sessionId;

  /// What went wrong, in user-visible words.
  final String reason;

  @override
  String toString() {
    // Ids are not guaranteed to be ≥ 8 chars; never throw while
    // formatting a failure the sidebar is about to render.
    final short = sessionId.length < 8 ? sessionId : sessionId.substring(0, 8);
    return 'Session $short… $reason';
  }
}

/// A session archive/restore failed (gh-2864): the id resolved to
/// nothing (a stale row, archived elsewhere, or an env/repo mismatch)
/// or the record append did not stick. The UI surfaces this instead of
/// keeping the row silently — like a delete, never a silent no-op.
final class SessionArchiveException implements Exception {
  /// Creates the exception.
  SessionArchiveException(
    this.sessionId, {
    this.reason =
        'is not in the session store (stale row — nothing was '
        'archived)',
  });

  /// The id that could not be archived/restored.
  final String sessionId;

  /// What went wrong, in user-visible words.
  final String reason;

  @override
  String toString() {
    final short = sessionId.length < 8 ? sessionId : sessionId.substring(0, 8);
    return 'Session $short… $reason';
  }
}

/// Another host holds the live ownership lease (#428). The manager catches
/// this internally and opens the SAME ordinary chat in input-forwarding
/// mode; no takeover and no separate viewer model exist.
final class SessionDrivenElsewhereException implements Exception {
  /// Creates the exception.
  SessionDrivenElsewhereException(this.lease);

  /// The owner's live lease (banner material).
  final SessionLease lease;

  /// Who drives, human-labeled: `fa CLI (pid 85634)`.
  String get ownerLabel => leaseOwnerLabel(lease.host);

  @override
  String toString() =>
      'Session ${lease.sessionId} is driven by $ownerLabel '
      '(pid ${lease.pid})';
}

/// Opening this session for DRIVE was REFUSED (#2138): on an enforceable
/// backend the lease store could not PROVE the session is free (publish
/// or verify failure) — no owner is known, so there is nobody to attach
/// to; the app refuses loudly instead of becoming a possible second
/// writer. A failed open is recoverable; a two-writer session is not.
final class LeaseRefusedException implements Exception {
  /// Creates the exception.
  LeaseRefusedException(this.reason);

  /// Which enforcement leg failed.
  final LeaseRefuseReason reason;

  @override
  String toString() =>
      'Session lease could not be verified (${reason.name}) — refusing to '
      'drive';
}

/// The production lease-store policy for an app bootstrap (#2138
/// HOLE-1): desktop/native builds ALWAYS wire the store — a manager
/// without one drives with zero lease interaction, which is exactly how
/// the app became a second writer on a live-leased session. Web has no
/// atomic publish (E5) and stays unenforced by design. Every production
/// construction site must pass `leaseStore: defaultLeaseStore(env)`.
SessionLeaseStore? defaultLeaseStore(ExecutionEnv env) =>
    kIsWeb ? DriveLeaseRegistry.store : FileSessionLeaseStore(env: env);

/// Heartbeat cadence sized to the backing store's staleness budget.
/// File leases expire after 15s; drive leases use a 15s cadence with a 45s
/// stale window so a frozen/throttled hidden tab stops renewing reliably.
Duration sessionLeaseHeartbeatInterval(SessionLeaseStore store) =>
    store is DriveSessionLeaseStore
    ? const Duration(seconds: 15)
    : const Duration(seconds: 5);

/// [listed] with every id in [relinked] re-pointed at its resolved parent
/// path (issue #426) — the mapping the sidebar's tree grouping consumes.
List<SessionMetadata> relinkSubagentParents(
  List<SessionMetadata> listed,
  Map<String, String> relinked,
) {
  return [
    for (final metadata in listed)
      relinked.containsKey(metadata.id)
          ? _withParentLink(metadata, relinked[metadata.id]!)
          : metadata,
  ];
}

/// A copy of [metadata] whose header `metadata.parent` is [parent] — the
/// relink the sidebar's tree grouping consumes (issue #426). Every other
/// header field is carried over unchanged.
SessionMetadata _withParentLink(SessionMetadata metadata, String parent) {
  return SessionMetadata(
    id: metadata.id,
    createdAt: metadata.createdAt,
    cwd: metadata.cwd,
    path: metadata.path,
    lastUpdatedAt: metadata.lastUpdatedAt,
    parentSessionPath: metadata.parentSessionPath,
    sizeBytes: metadata.sizeBytes,
    metadata: {...?metadata.metadata, 'parent': parent},
  );
}

/// The archived-only rows across the session roots, merged across roots
/// like the normal listing (the archive/restore resolver's and the
/// Settings section's source). [sessionsRoot] is the manager's own root
/// (read through its [repo]); other roots open fresh repos on [env].
Future<List<SessionMetadata>> listArchivedAcrossRoots({
  required List<String> roots,
  required String sessionsRoot,
  required JsonlSessionRepo repo,
  required ExecutionEnv env,
}) async {
  if (roots.length <= 1) {
    return repo.listArchived();
  }
  return mergeSessionsAcrossRoots(
    roots: roots,
    listRoot: (root) async => root == sessionsRoot
        ? repo.listArchived()
        : JsonlSessionRepo(fs: env, sessionsRoot: root).listArchived(),
  );
}

/// The fresh archive-target row (gh-2864): a live slot's own file when
/// it matches, otherwise the fresh listing of BOTH partitions (an
/// archived session is invisible to the default listing, so restore
/// searches both; a live session's fresh row wins over the caller's
/// cached metadata). [listActive]/[listArchived] are the fresh sources.
Future<SessionMetadata?> resolveArchiveTargetRow(
  String id,
  SessionMetadata? metadata, {
  required String? livePath,
  required ExecutionEnv env,
  required Future<List<SessionMetadata>> Function() listActive,
  required Future<List<SessionMetadata>> Function() listArchived,
}) async {
  if (livePath != null && livePath.isNotEmpty) {
    final rows = [...await listActive(), ...await listArchived()];
    final fresh = rows.where((m) => m.id == id).firstOrNull;
    if (fresh != null) return fresh;
    // The live file exists even when the listing has not caught up
    // (a brand-new unsaved chat): fall back to the caller-supplied
    // row when it points at the same live file.
    if (metadata?.path == livePath) return metadata;
    final info = await env.exists(livePath);
    if (info.valueOrNull == true) {
      return SessionMetadata(
        id: id,
        createdAt: DateTime.now(),
        cwd: env.cwd,
        path: livePath,
      );
    }
    return null;
  }
  final rows = [...await listActive(), ...await listArchived()];
  final fresh = rows.where((m) => m.id == id).firstOrNull;
  return fresh ?? (metadata?.path.isNotEmpty == true ? metadata : null);
}

/// Opens [resolved] windowed and appends the `session_archived` record
/// ([archived]) — the idempotence check and the append, the manager's
/// `_setSessionArchivedFlag` write leg. Storage failures propagate.
Future<void> appendSessionArchivedFlag(
  JsonlSessionRepo repo,
  SessionMetadata resolved,
  bool archived,
) async {
  final session = await repo.open(resolved, windowed: true);
  if (await session.resolveArchived() == archived) {
    return; // idempotent: already in the target state (UC-5)
  }
  await session.appendArchived(archived);
}
