/// The git file layer of the project memory store (gh-2607 owner revision
/// v1.1, AC8 + AC10-12).
///
/// The notes live as plain, content-addressed Markdown files under the
/// committed `.fah/memory/` tree, and the hosted store is layered ON TOP —
/// so a leg on a fresh runner sees prior legs' memory through the checkout
/// itself, with no backend reachable (AC8). The package's
/// `MemoryFileMirror` provides both directions; this interface is the
/// seam the pure `lib/` core invokes it through (`MemoryFileMirror` is
/// `dart:io`-based, and `lib/` stays web-compilable — the io host binds
/// the hooks in `git_mirror_io.dart`, the same way every other io-backed
/// capability rides an injected interface).
///
/// The controller calls [importFromGit] once at boot (before the first use
/// of the project store: a fresh checkout imports the tree, tombstones win
/// over live content — a deleted note never resurrects) and [projectToGit]
/// after every project-scope mutation and sync round (the store is the
/// source of truth; the git tree is its projection). Both calls are
/// degrade-wrapped: a failing git layer must never break the memory tools.
abstract interface class MemoryGitMirror {
  /// Boot import: the git tree → the store. Idempotent by id and
  /// fingerprint; tombstone facts come exclusively from the per-note
  /// `deleted/` files (never a shared ledger merge).
  Future<void> importFromGit();

  /// Mirror pass: the store → the git tree. Every live record becomes
  /// `<entityDir>/<id>_<fingerprint8>.md`, every tombstone becomes
  /// `deleted/<id>_<fingerprint8>.md`, and the convergence sweep keeps
  /// exactly one live file per id (an edit is a RENAME: the winner file is
  /// created, the stale-fingerprint file is removed).
  Future<void> projectToGit();
}
