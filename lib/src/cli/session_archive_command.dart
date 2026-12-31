import 'package:flutter_agent_harness/src/env/execution_env.dart';
import 'package:flutter_agent_harness/src/session/session_repo.dart';
import 'package:flutter_agent_harness/src/session/session_storage.dart';
import 'package:flutter_agent_harness/src/cli/session_tree.dart';

/// The headless `fa session archive|unarchive <name|id>` verb (gh-2864
/// AC5): resolves the target the same way `fa --session <name>` does —
/// exact id first, then display name inside the listing the verb's
/// direction owns (archive: active sessions, unarchive: archived ones)
/// — and appends one `session_archived` record. Nothing else about the
/// session changes: the transcript, name and file all stay put (metadata
/// only, newest record wins). Ambiguous names refuse with the
/// candidates (headless cannot prompt); a missing target fails with
/// exit 1 and points at the listing that would show it. [write]/
/// [writeln] are the host's output channel (a [CliIO] tear-off pair) so
/// this file stays a standalone library, like session_clean_command.dart.
Future<int> runSessionArchiveCliCommand({
  required void Function(String text) write,
  required void Function(String text) writeln,
  required FileSystem env,
  required String sessionRoot,
  required String target,
  required bool archived,
}) async {
  final repo = JsonlSessionRepo(fs: env, sessionsRoot: sessionRoot);
  var candidates = const <SessionMetadata>[];
  try {
    candidates = await _resolveArchiveTarget(repo, target, archived);
  } on Object catch (error) {
    writeln('failed to resolve session: $error');
    return 1;
  }
  if (candidates.length > 1) {
    _writeAmbiguous(writeln, target, candidates);
    return 1;
  }
  final metadata = candidates.firstOrNull;
  if (metadata == null) {
    writeln(
      "no ${_poolNoun(archived)}session named '$target' — "
      "run 'fa session list${archived ? '' : ' --archived'}' to see "
      'what exists',
    );
    return 1;
  }
  final label = await sessionLabel(repo, metadata);
  try {
    final session = await repo.open(metadata, windowed: true);
    final current = await session.resolveArchived();
    if (current == archived) {
      writeln("${archived ? 'already archived' : 'not archived'} '$label'");
      return 0;
    }
    await session.appendArchived(archived);
  } on Object catch (error) {
    writeln('failed to ${archived ? 'archive' : 'unarchive'}: $error');
    return 1;
  }
  writeln("${archived ? 'archived' : 'restored'} session '$label'");
  return 0;
}

/// The archive/unarchive target resolution (gh-2864 AC5): the full match
/// list (>1 = ambiguous, headless refuses with the list).
/// Resolves [target] to its match: the verb's own pool is
/// searched first — archive resolves active sessions (falling back to
/// archived so re-archiving stays the idempotent no-op UC-5 pins),
/// unarchive resolves archived ones (falling back to active so restoring
/// an active session is the pinned no-op). A session sits in exactly one
/// pool, so candidates never duplicate. An exact id wins over names.
/// Throws on listing/IO failure (the caller surfaces it as exit 1).
Future<List<SessionMetadata>> _resolveArchiveTarget(
  JsonlSessionRepo repo,
  String target,
  bool archived,
) async {
  final active = await repo.list();
  final archivedList = await repo.listArchived();
  final pool = archived
      ? [...archivedList, ...active]
      : [...active, ...archivedList];
  final resolved = pool.where((m) => m.id == target).firstOrNull;
  if (resolved != null) return [resolved];
  final names = await sessionDisplayNames(repo, pool);
  return [
    for (final metadata in pool)
      if (names[metadata.id]?.trim() == target) metadata,
  ];
}

/// The listing that owns the verb's pool: 'archived ' for unarchive (the
/// session lives in the active listing), '' for archive.
String _poolNoun(bool archived) => archived ? '' : 'archived ';

/// The ambiguous-name refusal: headless cannot prompt, so the candidates
/// (id + cwd) are listed with the id escape hatch.
void _writeAmbiguous(
  void Function(String text) writeln,
  String target,
  List<SessionMetadata> candidates,
) {
  writeln("ambiguous name '$target' — ${candidates.length} sessions:");
  for (final metadata in candidates) {
    writeln('  ${metadata.id}  ${metadata.cwd}');
  }
  writeln('use the session id instead');
}

/// The session's display label: its `session_info` name when known, the
/// id otherwise (the same convention the listings render).
Future<String> sessionLabel(SessionRepo repo, SessionMetadata metadata) async {
  final names = await sessionDisplayNames(repo, [metadata]);
  return names[metadata.id] ?? metadata.id;
}

/// The archived-session hit for [target] — exact id, then unique id
/// prefix, then display-name match (the lookup ladder the active
/// listings use). Null when nothing archived matches; the caller owns
/// the message: the restore-first hint mirrors the `/session` refusal
/// UX (gh-2864 review — `fa session repair|info <archived-id>` must not
/// read as a misleading "not found").
Future<SessionMetadata?> archivedSessionTarget(
  JsonlSessionRepo repo,
  String target,
) async {
  final archived = await repo.listArchived();
  for (final metadata in archived) {
    if (metadata.id == target) return metadata;
  }
  final prefix = archived.where((m) => m.id.startsWith(target)).toList();
  if (prefix.length == 1) return prefix.single;
  for (final metadata in archived) {
    final name = await repo.sessionNameQuick(metadata);
    if (name?.trim() == target) return metadata;
  }
  return null;
}
