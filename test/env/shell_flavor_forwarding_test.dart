// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2497: the shell-flavor capability forwards through the env decorator
// chain exactly like BackgroundShell does — a wrapped LocalExecutionEnv
// still reports, a decorator that never declared the mixin must not
// advertise it, and a non-reporting delegate degrades to `unknown`
// honestly.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  setUp(() {
    resetShellFlavorDetection();
    detectShellFlavorProbeOverride = () async => ShellFlavor.dash;
  });

  tearDown(() {
    resetShellFlavorDetection();
    detectShellFlavorProbeOverride = null;
  });

  test('LocalShell carries the capability itself', () async {
    expect(await const LocalShell().shellFlavor(), ShellFlavor.dash);
  });

  test('LocalExecutionEnv forwards to its shell', () async {
    expect(await LocalExecutionEnv().shellFlavor(), ShellFlavor.dash);
  });

  test('CwdOverrideEnv forwards to the delegate', () async {
    expect(
      await CwdOverrideEnv(LocalExecutionEnv()).shellFlavor(),
      ShellFlavor.dash,
    );
  });

  test('SessionVarsExecutionEnv forwards to the delegate', () async {
    expect(
      await SessionVarsExecutionEnv(
        LocalExecutionEnv(),
        () => const <String, String>{},
      ).shellFlavor(),
      ShellFlavor.dash,
    );
  });

  test('SecretsExecutionEnv forwards to the delegate', () async {
    expect(
      await SecretsExecutionEnv(LocalExecutionEnv(), const {}).shellFlavor(),
      ShellFlavor.dash,
    );
  });

  test(
    'SandboxedExecutionEnv (passthrough) forwards to the delegate',
    () async {
      expect(
        await SandboxedExecutionEnv(LocalExecutionEnv(), null).shellFlavor(),
        ShellFlavor.dash,
      );
    },
  );

  test('a decorator over a non-reporting delegate answers unknown', () async {
    expect(
      await CwdOverrideEnv(MemoryExecutionEnv()).shellFlavor(),
      ShellFlavor.unknown,
    );
  });

  test(
    'LocalExecutionEnv over a non-reporting shell answers unknown',
    () async {
      expect(
        await LocalExecutionEnv(shell: MemoryExecutionEnv()).shellFlavor(),
        ShellFlavor.unknown,
      );
    },
  );

  test('a plain memory env does not advertise the capability', () {
    expect(MemoryExecutionEnv(), isNot(isA<ShellFlavorReporting>()));
  });

  test('the cmd flavor forwards through the decorator chain (gh-2691)', () async {
    resetShellFlavorDetection();
    detectShellFlavorProbeOverride = () async => ShellFlavor.cmd;
    expect(
      await CwdOverrideEnv(LocalExecutionEnv()).shellFlavor(),
      ShellFlavor.cmd,
    );
    expect(await LocalExecutionEnv().shellFlavor(), ShellFlavor.cmd);
  });
}
