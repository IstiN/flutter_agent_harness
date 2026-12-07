// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2691: the spawn-time shell-facts block. The section renders from the
// probed flavor BEFORE the first command runs — flavor-true on every host,
// honest silence (`unknown`) rather than guessed lessons, and never a
// leaked `{{token}}` placeholder.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('shellFactsPromptSection (gh-2691)', () {
    test('cmd renders the Windows block', () {
      final section = shellFactsPromptSection(ShellFlavor.cmd);
      expect(section, contains('## Shell environment'));
      expect(section, contains('cmd.exe'));
      expect(section, contains('%VAR%'));
      expect(section, contains('powershell'));
    });

    test('POSIX flavors render the identity block', () {
      expect(
        shellFactsPromptSection(ShellFlavor.bash),
        contains('bash (POSIX mode)'),
      );
      expect(shellFactsPromptSection(ShellFlavor.dash), contains('dash'));
      expect(
        shellFactsPromptSection(ShellFlavor.busybox),
        contains('busybox ash'),
      );
    });

    test('the POSIX block keeps the bash-only escape hatch', () {
      final section = shellFactsPromptSection(ShellFlavor.dash);
      expect(section, contains('bash -c'));
    });

    test('unknown renders nothing (honest silence)', () {
      expect(shellFactsPromptSection(ShellFlavor.unknown), isEmpty);
      expect(shellFactsPromptSection(null), isEmpty);
    });

    test('no placeholder leaks into any rendered section', () {
      for (final flavor in ShellFlavor.values) {
        final section = shellFactsPromptSection(flavor);
        expect(
          section.contains('{{'),
          isFalse,
          reason: '$flavor leaked a placeholder: $section',
        );
      }
    });
  });
}
