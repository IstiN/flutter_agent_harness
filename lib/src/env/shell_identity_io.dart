// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2497: identifies the effective shell behind the `sh -c` spawn
// contract. The probe script runs UNDER the very shell it identifies, so
// it must stay POSIX-only (dash chokes on bashisms — the exact failure
// class this ticket teaches the agent to avoid). The result feeds the bash
// tool's runtime guidance and the spawn-time shell-facts section (gh-2691);
// `unknown` is the honest answer, never a guess. Windows never probes:
// its interpreter is pinned by the spawn code itself (`cmd /c`), so it
// answers [windowsSpawnShellFlavor] — unknown-when-known is a lie.

import 'dart:io';

import 'execution_env.dart';

/// The identity probe executed as `sh -c <script>`.
///
/// POSIX-only by construction (no `[[ ]]`, no `==` in `[ ]`, no process
/// substitution): bash-in-POSIX-mode sets `$BASH_VERSION` (macOS `/bin/sh`
/// answers `bash`); anything else falls through to resolving the `sh` on
/// PATH — a symlink whose target names dash or busybox. An unidentified
/// target prints `unknown <target>` and classifies as [ShellFlavor
/// .unknown].
const String shellFlavorProbeScript =
    "if [ -n \"\$BASH_VERSION\" ]; then\n"
    "  echo bash\n"
    "else\n"
    "  p=\$(command -v sh 2>/dev/null) || p=/bin/sh\n"
    "  t=\$(readlink \"\$p\" 2>/dev/null) || t=\$p\n"
    "  case \$t in\n"
    "    *dash*) echo dash ;;\n"
    "    *busybox*) echo busybox ;;\n"
    "    *) echo \"unknown \$t\" ;;\n"
    "  esac\n"
    "fi";

/// Maps one probe run's stdout to the flavor. The LAST output line is the
/// verdict; anything above it (or nothing readable) classifies as
/// [ShellFlavor.unknown] — never a guess.
ShellFlavor shellFlavorFromProbeOutput(String output) {
  final lines = output
      .trim()
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.isEmpty) return ShellFlavor.unknown;
  return switch (lines.last) {
    'bash' => ShellFlavor.bash,
    'dash' => ShellFlavor.dash,
    'busybox' => ShellFlavor.busybox,
    _ => ShellFlavor.unknown,
  };
}

/// Test seam (gh-2497): replaces the live `sh` probe. Set BEFORE the first
/// [detectShellFlavor] call in the process; combined with
/// [resetShellFlavorDetection] to swap an answer mid-test.
Future<ShellFlavor> Function()? detectShellFlavorProbeOverride;

Future<ShellFlavor>? _detectMemo;

/// Test-only reset of the per-process memo (the answer a host computed
/// stays until this is called — tests only).
void resetShellFlavorDetection() => _detectMemo = null;

/// The flavor the spawn contract itself pins on Windows (gh-2691):
/// `LocalShell._childCommand` ALWAYS spawns `cmd /c` there, regardless of
/// any `sh` on PATH — the interpreter is a build fact of the spawn code,
/// so probing (or answering `unknown`) would deny a fact the code already
/// contains. Exposed as a function so tests can pin the contract on every
/// host.
ShellFlavor windowsSpawnShellFlavor() => ShellFlavor.cmd;

/// The real probe: one `sh -c` spawn identifying the effective shell.
/// Windows short-circuits to the spawn-pinned [windowsSpawnShellFlavor]
/// (no probe needed); any POSIX probe failure degrades to
/// [ShellFlavor.unknown].
Future<ShellFlavor> probeShellFlavorOnce() async {
  if (Platform.isWindows) return windowsSpawnShellFlavor();
  try {
    final run = await Process.run('sh', <String>['-c', shellFlavorProbeScript]);
    if (run.exitCode != 0) return ShellFlavor.unknown;
    return shellFlavorFromProbeOutput(run.stdout.toString());
  } on Object {
    return ShellFlavor.unknown;
  }
}

/// The process's effective shell flavor, probed once and memoized (the
/// binary behind `sh` does not change under a running process).
Future<ShellFlavor> detectShellFlavor() => _detectMemo ??= _runProbe();

Future<ShellFlavor> _runProbe() async {
  final override = detectShellFlavorProbeOverride;
  if (override != null) return override();
  return probeShellFlavorOnce();
}
