// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Pure core of `wakeExecutable()` (bin/): which binary re-spawns this
/// process — gh-2592.
///
/// `Platform.script` is NOT that path in a compiled snapshot: it is
/// argv[0]-based, so a PATH launch reports `<cwd>/fa` — a file that does
/// not exist — and the spawn died with "No such file or directory" (the
/// connector daemon was never started from a PATH-launched `fa`, the
/// machine sat off the network after every login; mailbox wakes broke the
/// same way). [Platform.resolvedExecutable] is the real binary for a
/// compiled snapshot and the VM for `dart run`.
library;

/// The resolved executable unless it is a Dart VM / AOT runtime (a `dart
/// run` VM cannot be re-spawned with session args → null → the caller
/// falls back to `fa` on PATH).
String? resolveWakeExecutable({
  required String resolvedExecutable,
  required String pathSeparator,
}) {
  final exe = resolvedExecutable;
  final base = exe.split(pathSeparator).last.toLowerCase();
  const vms = {'dart', 'dart.exe', 'dartaotruntime', 'dartaotruntime.exe'};
  if (vms.contains(base)) return null;
  return exe;
}
