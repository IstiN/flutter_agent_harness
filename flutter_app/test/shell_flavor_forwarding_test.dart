// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2497 rework: the shell-flavor capability must forward through the
// app-side decorator chain exactly like it does on the SDK side — the
// desktop app runs `ProjectMountEnv(LocalExecutionEnv(...))`
// (env_factory_io.dart), so a missing forwarding mixin silently disables
// the bash tool's runtime guidance on app hosts (the capability never
// reaches `shellTool`'s flavor switch).

import 'package:fa/sandbox/env_factory_io.dart' as app_env;
import 'package:fa/services/project_mount_env.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    resetShellFlavorDetection();
    detectShellFlavorProbeOverride = () async => ShellFlavor.dash;
  });

  tearDown(() {
    resetShellFlavorDetection();
    detectShellFlavorProbeOverride = null;
  });

  test(
    'ProjectMountEnv forwards the flavor to the delegate (desktop chain)',
    () async {
      // The exact desktop composition: mountedDesktopEnv(baseEnv) wraps a
      // LocalExecutionEnv — the capability must survive the wrap.
      final env = ProjectMountEnv(LocalExecutionEnv());
      expect(env, isA<ShellFlavorReporting>());
      expect(await env.shellFlavor(), ShellFlavor.dash);
    },
  );

  test('ProjectMountEnv over a non-reporting delegate answers unknown '
      '(never the process probe)', () async {
    // The override keeps answering dash — the honest unknown must come
    // from the delegate not reporting, not from a host re-probe.
    expect(
      await ProjectMountEnv(MemoryExecutionEnv()).shellFlavor(),
      ShellFlavor.unknown,
    );
  });

  test('SandboxedExecutionEnv (app-side) forwards to the delegate', () async {
    final env = app_env.SandboxedExecutionEnv(LocalExecutionEnv(), '/sandbox');
    expect(env, isA<ShellFlavorReporting>());
    expect(await env.shellFlavor(), ShellFlavor.dash);
  });

  test(
    'SandboxedExecutionEnv over a non-reporting delegate answers unknown',
    () async {
      expect(
        await app_env.SandboxedExecutionEnv(
          MemoryExecutionEnv(),
          '/sandbox',
        ).shellFlavor(),
        ShellFlavor.unknown,
      );
    },
  );
}
