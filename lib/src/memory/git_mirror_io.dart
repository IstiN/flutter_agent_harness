/// `dart:io` binding of [MemoryGitMirror] — the git file layer of the
/// project memory store (gh-2607 owner revision v1.1, AC8 + AC10-12).
///
/// Wraps the package's `MemoryFileMirror` (a `Directory`-based API, so it
/// cannot be reached from the pure `lib/` core) over the harness store:
/// the store side is the harness's own `ExecutionEnvKbStorage` (the
/// singular `note/` layout the controller reads), the tree side is the
/// resolved `.fah/memory/` directory itself with the package's PLURAL
/// entity dirs (`notes/`, `answers/`, `questions/`) — content-addressed
/// per-note files that never collide with the store's bare-id cache files
/// (`listEntityIds` reads only the singular dirs, and the mirror's
/// convergence sweep only walks the plural ones). `deleted/` is shared
/// with the store's deletion service in the exact same per-note file
/// format, so tombstone facts are one and the same on both sides.
///
/// Lives in the io subtree (exported only through `lib/io.dart`); the CLI
/// boot wires it exactly like every other io-backed capability.
library;

import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

import '../env/execution_env.dart';
import 'execution_env_kb_storage.dart';
import 'git_mirror.dart';

final class MemoryGitMirrorIo implements MemoryGitMirror {
  MemoryGitMirrorIo({
    required ExecutionEnv env,
    required String storeDir,
    this.onDegrade,
  }) : _storage = ExecutionEnvKbStorage(env, storeDir),
       _dir = Directory(storeDir);

  final ExecutionEnvKbStorage _storage;
  final Directory _dir;

  /// Progress breadcrumbs (what an import/pass actually changed) — the
  /// CLI wires its diagnostic log here; a no-op pass stays silent.
  final void Function(String message)? onDegrade;

  /// The mirror over the store with the package's PLURAL entity dirs (see
  /// the library docs): the git tree gains `notes/`, `answers/`,
  /// `questions/` next to the store's singular cache dirs.
  MemoryFileMirror build() => MemoryFileMirror(
    _storage,
    entityDirs: MemoryFileMirror.standardEntityDirs,
  );

  @override
  Future<void> importFromGit() async {
    await _storage.initialize();
    final report = await build().importFrom(_dir);
    if (!report.isNoOp) {
      onDegrade?.call('memory git mirror: boot import — $report');
    }
  }

  @override
  Future<void> projectToGit() async {
    final report = await build().projectTo(_dir);
    if (!report.isNoOp) {
      onDegrade?.call('memory git mirror: projected — $report');
    }
  }
}
