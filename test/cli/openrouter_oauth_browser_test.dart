// Coverage for the top-level `openBrowser` in openrouter_oauth_server.dart
// (CRAP ratchet: 0%-covered helper tripped the gate). Only failure paths
// are exercised — a success call would pop a real browser/Finder window on
// the host.

import 'package:flutter_agent_harness/src/cli/openrouter_oauth_server.dart';
import 'package:test/test.dart';

void main() {
  group('openBrowser', () {
    test('a nonexistent file URL returns false', () async {
      expect(
        await openBrowser('file:///definitely/missing/path-xyz-123'),
        isFalse,
      );
    });

    test('a malformed URL returns false (launcher rejects it)', () async {
      expect(await openBrowser(':://not a url::'), isFalse);
    });
  });

  // gh-2821: on Windows the launch must go through `cmd /c start` —
  // `start` is a cmd.exe builtin, and `Process.run('start', …)` throws
  // ProcessException on every Windows invocation (no start.exe), so no
  // browser ever opened for CodeMie SSO (or any OAuth flow). The URL is
  // passed PRE-QUOTED: Dart's argument quoting covers spaces/tabs only,
  // and cmd splits an unquoted `&` into a second command.
  group('browserLaunchCommand (gh-2821 Windows browser launch)', () {
    test('Windows routes through cmd /c start with an empty title arg', () {
      final command = browserLaunchCommand(
        'https://org.example/code-assistant-api/v1/auth/login/51783',
        isMacOS: false,
        isLinux: false,
        isWindows: true,
      );
      expect(command, isNotNull);
      expect(command!.executable, 'cmd');
      expect(command.args, [
        '/c',
        'start',
        '',
        '"https://org.example/code-assistant-api/v1/auth/login/51783"',
      ]);
    });

    test('a URL with & stays ONE quoted argument (cmd does not split it)', () {
      final command = browserLaunchCommand(
        'https://so.example/oauth2/v2.0/authorize?response_type=code&client_id=abc',
        isMacOS: false,
        isLinux: false,
        isWindows: true,
      );
      expect(command, isNotNull);
      expect(command!.args, hasLength(4));
      expect(
        command.args.last,
        '"https://so.example/oauth2/v2.0/authorize?response_type=code&client_id=abc"',
      );
    });

    test('macOS keeps the open executable with the raw URL', () {
      final command = browserLaunchCommand(
        'https://example.com/login',
        isMacOS: true,
        isLinux: false,
        isWindows: false,
      );
      expect(command, isNotNull);
      expect(command!.executable, 'open');
      expect(command.args, ['https://example.com/login']);
    });

    test('Linux keeps xdg-open with the raw URL', () {
      final command = browserLaunchCommand(
        'https://example.com/login',
        isMacOS: false,
        isLinux: true,
        isWindows: false,
      );
      expect(command, isNotNull);
      expect(command!.executable, 'xdg-open');
      expect(command.args, ['https://example.com/login']);
    });

    test('no platform match yields no launch command', () {
      expect(
        browserLaunchCommand(
          'https://example.com/login',
          isMacOS: false,
          isLinux: false,
          isWindows: false,
        ),
        isNull,
      );
    });
  });
}
