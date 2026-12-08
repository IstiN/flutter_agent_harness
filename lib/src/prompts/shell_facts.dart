// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2691: the spawn-time shell-facts section — the system-prompt block
// that names the interpreter behind the `bash` tool and its syntax
// contract BEFORE the first command runs. Pure Dart: the flavor VALUE
// arrives already probed (the dart:io probe lives in
// `lib/src/env/shell_identity_io.dart`, exported through `lib/io.dart`),
// so web-safe hosts can render the section without any IO. `unknown`
// renders nothing — honest silence, never guessed lessons. Host parity:
// every host renders the block from its probed flavor; hosts without a
// shell tool stay silent (off is invisible everywhere).

import '../env/execution_env.dart';
import 'prompts.g.dart';

/// The spawn-time shell-facts prompt section for [flavor], or `''` when
/// the flavor is [ShellFlavor.unknown] (nothing is known, nothing is
/// taught).
String shellFactsPromptSection(ShellFlavor? flavor) => switch (flavor) {
  ShellFlavor.cmd => shellFactsCmdPrompt,
  ShellFlavor.bash => shellFactsPosixPrompt.replaceAll(
    '{{flavor}}',
    'bash (POSIX mode)',
  ),
  ShellFlavor.dash => shellFactsPosixPrompt.replaceAll('{{flavor}}', 'dash'),
  ShellFlavor.busybox => shellFactsPosixPrompt.replaceAll(
    '{{flavor}}',
    'busybox ash',
  ),
  ShellFlavor.unknown || null => '',
};
