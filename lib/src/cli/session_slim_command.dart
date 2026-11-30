import 'package:flutter_agent_harness/src/env/execution_env.dart';
import 'package:flutter_agent_harness/src/session/attach/session_presence.dart';
import 'package:flutter_agent_harness/src/session_image_slim.dart';

import 'session_repair_command.dart' show resolveSessionCliTarget;

/// The headless `fa session slim <sessionId|path> [--dry-run]` command
/// (issue #2509): one-shot externalization of a legacy ledger's inline
/// base64 image payloads into the image registry beside the file —
/// ≥80% off a photo-heavy ledger, record ids and tree untouched, the
/// original preserved at `<path>.bak`. The same live-session guard as
/// repair applies: a fresh presence heartbeat refuses the pass (rewriting
/// under a writer loses appends). [write]/[writeln] are the host's output
/// channel (a [CliIO] tear-off pair) so this file stays a standalone
/// library.
Future<int> runSessionSlimCliCommand({
  required void Function(String text) write,
  required void Function(String text) writeln,
  required FileSystem env,
  required String sessionRoot,
  String? sessionId,
  bool dryRun = false,
  SessionPresenceStore? presenceStore,
}) async {
  final target = sessionId?.trim() ?? '';
  if (target.isEmpty) {
    writeln('usage: fa session slim <sessionId|path> [--dry-run]');
    return 1;
  }
  final path = await resolveSessionCliTarget(
    verb: 'slim',
    target: target,
    writeln: writeln,
    env: env,
    sessionRoot: sessionRoot,
    presenceStore: presenceStore,
  );
  if (path == null) return 1;
  try {
    final report = await slimSessionImages(env, path, dryRun: dryRun);
    for (final line in report.summaryLines()) {
      writeln(line);
    }
    return 0;
  } on SessionSlimException catch (error) {
    writeln('session slim: ${error.message}');
    return 1;
  } on Object catch (error) {
    writeln('session slim failed: $error');
    return 1;
  }
}
