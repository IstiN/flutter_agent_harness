/// `fa config check|path|get|set` (issue #29 S3): headless read/write
/// access to the user + project config pair, on top of the pure
/// [ConfigService]. The fa-self-config skill drives these verbs instead
/// of hand-editing YAML, and the parity contract keeps every documented
/// verb working (see `test/skills/cli_parity_test.dart`).
///
/// All file access goes through [env]; output goes through [CliIO] so the
/// verbs are testable without a terminal.
library;

import '../config/config_service.dart';
import '../env/execution_env.dart';
import '../exceptions.dart';
import 'agent_cli.dart';
import 'cli_args.dart';

/// Runs one `fa config <verb>` command and returns the process exit code.
///
/// Exit codes: 0 success; 1 the command failed (invalid config, unknown
/// key, write refused) — the message is printed, nothing thrown, so a
/// scripting agent always gets a clean textual answer.
Future<int> runConfigServiceCommand(
  ConfigCliCommand cmd, {
  required CliIO io,
  required ExecutionEnv env,
  required String? homeDir,
  Map<String, String>? environment,
}) async {
  final service = ConfigService(
    env: env,
    homeDir: homeDir,
    environment: environment,
  );
  try {
    switch (cmd.verb) {
      case 'check':
        return await _check(service, io);
      case 'path':
        return await _path(service, io);
      case 'get':
        return await _get(service, io, cmd.key!);
      case 'set':
        return await _set(service, io, cmd.key!, cmd.value!, cmd.scope);
    }
  } on ConfigException catch (error) {
    io.writeln('error: ${error.message}');
    return 1;
  }
  // Unreachable: the parser admits exactly the four verbs above.
  return 1;
}

Future<int> _check(ConfigService service, CliIO io) async {
  final report = await service.check();
  io.write(renderConfigCheckReport(report));
  return report.ok ? 0 : 1;
}

Future<int> _path(ConfigService service, CliIO io) async {
  for (final info in await service.paths()) {
    io.writeln('${info.label}: ${info.path}');
  }
  return 0;
}

Future<int> _get(ConfigService service, CliIO io, String key) async {
  final result = await service.get(key);
  if (result.notApplicable != null) {
    io.writeln('not applicable: ${result.notApplicable}');
    return 1;
  }
  if (!result.found) {
    io.writeln('not set: $key');
    return 1;
  }
  // gh-2582 review r2 (the machine contract): the compaction knob path
  // splits channels — stdout (`write`) carries the bare effective value
  // in every layer, stderr (`writeln`) names the winning layer. In
  // headless mode `TerminalCliIO` routes write→stdout / writeln→stderr,
  // so a value parser pipes stdout untouched and the provenance rides
  // the diagnostic channel. Other keys keep the legacy single line.
  if (key == 'compaction' || key.startsWith('compaction.')) {
    io.write('${result.display ?? ''}\n');
    final channel = result.file == null
        ? result.scope!
        : '${result.scope} (${result.file})';
    io.writeln('— source: $channel');
    return 0;
  }
  io.writeln(result.display ?? '');
  return 0;
}

Future<int> _set(
  ConfigService service,
  CliIO io,
  String key,
  String value,
  ConfigScope? scope,
) async {
  final result = await service.set(key, value, scope: scope);
  io.writeln(
    'set ${result.key} = ${result.newDisplay} '
    '(${result.scope}: ${result.file})',
  );
  return 0;
}
