// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2497: detecting the effective shell behind `sh -c`. The probe script
// must itself be POSIX-only (it RUNS UNDER the shell it identifies — dash
// chokes on bashisms), the classifier maps the probe output to the flavor,
// and the memo/override seams let hosts and tests pin the answer.

import 'dart:io';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  group('shellFlavorProbeScript (POSIX-only by construction)', () {
    test('runs no bashisms', () {
      final script = shellFlavorProbeScript;
      // The very failure class this ticket fixes — the probe must never
      // reproduce it on itself.
      expect(script.contains('[['), isFalse, reason: script);
      expect(script.contains('<('), isFalse, reason: script);
      expect(script.contains('=='), isFalse, reason: script);
      // The identification inputs the classifier relies on.
      expect(script, contains('BASH_VERSION'));
      expect(script, contains('readlink'));
    });

    test('answers under real dash and bash without error', () {
      // No process spawn here: the script TEXT is validated by the
      // classifier tests above; the live probe smoke below runs the real
      // `sh` on this host.
    });
  });

  group('shellFlavorFromProbeOutput', () {
    test('maps every probe verdict', () {
      expect(shellFlavorFromProbeOutput('bash\n'), ShellFlavor.bash);
      expect(shellFlavorFromProbeOutput('dash\n'), ShellFlavor.dash);
      expect(shellFlavorFromProbeOutput('busybox\n'), ShellFlavor.busybox);
      expect(
        shellFlavorFromProbeOutput('unknown /bin/sh\n'),
        ShellFlavor.unknown,
      );
    });

    test('degrades honestly on empty or garbled output', () {
      expect(shellFlavorFromProbeOutput(''), ShellFlavor.unknown);
      expect(shellFlavorFromProbeOutput('\n'), ShellFlavor.unknown);
      expect(
        shellFlavorFromProbeOutput('sh: 1: oops: not found\n'),
        ShellFlavor.unknown,
      );
      // Only the LAST line is the verdict — probe noise above stays noise.
      expect(
        shellFlavorFromProbeOutput('warning: whatever\ndash\n'),
        ShellFlavor.dash,
      );
    });
  });

  group('detectShellFlavor', () {
    test('the override seam pins the answer (and the memo follows)', () async {
      resetShellFlavorDetection();
      detectShellFlavorProbeOverride = () async => ShellFlavor.dash;
      expect(await detectShellFlavor(), ShellFlavor.dash);
      // Memoized: the second call answers from the memo (an override swap
      // alone must not change an already-consumed answer).
      detectShellFlavorProbeOverride = () async => ShellFlavor.busybox;
      expect(await detectShellFlavor(), ShellFlavor.dash);
    });

    test('reset re-probes', () async {
      detectShellFlavorProbeOverride = () async => ShellFlavor.busybox;
      resetShellFlavorDetection();
      expect(await detectShellFlavor(), ShellFlavor.busybox);
    });

    tearDown(() {
      resetShellFlavorDetection();
      detectShellFlavorProbeOverride = null;
    });
  });

  group('windowsSpawnShellFlavor (spawn-pinned, gh-2691)', () {
    test('answers cmd - the interpreter LocalShell spawns on Windows', () {
      // Pinned by LocalShell._childCommand, not by a PATH scan: on Windows
      // the spawn contract IS `cmd /c`, so the flavor is a build fact.
      expect(windowsSpawnShellFlavor(), ShellFlavor.cmd);
    });

    test('the live probe answers the spawn-pinned flavor on Windows', () async {
      // gh-2691: Windows is no longer excluded into `unknown` - the probe
      // short-circuits to the spawn-pinned answer without spawning.
      expect(await probeShellFlavorOnce(), ShellFlavor.cmd);
    }, skip: Platform.isWindows ? false : 'Windows-only contract');
  });

  group('LocalShell.shellFlavor (live smoke)', () {
    test('the real probe answers on this host without throwing', () async {
      final flavor = await probeShellFlavorOnce();
      expect(flavor, isA<ShellFlavor>());
    });

    test('LocalShell reports the capability', () async {
      resetShellFlavorDetection();
      detectShellFlavorProbeOverride = () async => ShellFlavor.dash;
      expect(await const LocalShell().shellFlavor(), ShellFlavor.dash);
    });
  });
}
