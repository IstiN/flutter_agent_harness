/// The `fah` executable: a terminal coding agent on top of
/// `flutter_agent_harness`.
///
/// Usage:
///
/// ```sh
/// dart run bin/fah.dart [--model <id>] [--provider <kind>] [--base-url <url>]
///                       [--cwd <dir>] [--session-root <dir>]
/// dart run bin/fah.dart [options] "summarize the changelog"   # headless
/// dart run bin/fah.dart --prompt-file prompt.md               # from file
/// dart run bin/fah.dart [options] notes.md "summarize this"   # file prompt
/// ```
///
/// With no prompt arguments the CLI starts an interactive REPL; with `-p`/
/// `--prompt` or positional arguments it runs a single headless prompt and
/// exits (response on stdout, diagnostics on stderr). Run with `--help` for
/// the full reference (`cliHelpText` in `lib/src/cli/cli_help.dart`).
///
/// API keys come from the environment: `OPENROUTER_API_KEY` (fallback
/// `OPENAI_API_KEY`) for the default `openai-completions` provider,
/// `ANTHROPIC_API_KEY` for `anthropic`, `GOOGLE_API_KEY` for `google`.
///
/// This is one of the two places `dart:io` is allowed (the other is
/// `lib/io.dart`); everything it drives is pure Dart.
library;

import 'dart:async';
import 'dart:io';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/hub/hub_teardown_error.dart';
import 'fah_util.dart';

import 'fah_runapp.dart';

export 'fah_util.dart' show drainStdoutLines;

Future<void> main(List<String> args) async {
  // Issue #2415: the macOS launchd default soft fd limit (256) is far
  // below what a long-lived orchestrator session spikes to (3 pipes per
  // bash call, subagent hooks, watchers) — raise it once, best-effort,
  // before anything spawns. Hard limit is unlimited on this host class,
  // so the target is min(hard, 10240).
  final fdSoftBefore = fdLimits()?.soft;
  final fdSoftAfter = raiseFdLimitOnce()?.soft;
  if (fdSoftBefore != null &&
      fdSoftAfter != null &&
      fdSoftAfter > fdSoftBefore) {
    stderr.writeln(
      '[fd] raised soft file-descriptor limit: $fdSoftBefore → $fdSoftAfter',
    );
  }
  // gh-2645: publish the isolate-backed media pipeline (package:image
  // decode/resize/re-encode for read/inspect_image) — heavy pixel work
  // never blocks the CLI's main isolate, capped at 2 concurrent decodes.
  imagePipelineExecutor = IsolateImagePipelineExecutor();
  // Provider forensics composition root (gh-1395 review round 1): the
  // pure barrel carries only the contracts; the io seams (env knob
  // lookup, [conn-trace] stderr lines, the observed dart:io client, the
  // sentinel's disk sink) install here — the ONE dart:io boundary.
  installProviderStallForensics();
  // StreamTrace (diagnostic): FA_STREAM_TRACE=1 arms the per-chunk
  // net→emit→render timing trail at ~/.fah/logs/stream-trace.log — the
  // "streamed x ms, rendered y ms" post-mortem for bursty endpoints.
  // HOME everywhere except Windows (USERPROFILE there) — same fallback
  // as homeDir().
  final homeDir =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  if (homeDir != null && homeDir.isNotEmpty) {
    maybeStartStreamTrace(
      File('$homeDir/.fah/logs/stream-trace.log'),
      envLookup: (key) => Platform.environment[key],
    );
  }
  // Session segment rotation warnings (fa gh-1077): the session layer has
  // no console dependency — the CLI surfaces hard-cap truncations and
  // rotation fallbacks on stderr. Same boot default for the gh-2178
  // quarantine report (a malformed persisted record quarantines itself;
  // the pre-construction window reports on stderr).
  JsonlSessionStorage.onRotationWarning = stderr.writeln;
  SessionQuarantine.onQuarantined = stderr.writeln;
  await runZoned(
    () => runApp(args),
    zoneSpecification: ZoneSpecification(
      handleUncaughtError: (self, parent, zone, error, stackTrace) {
        // fa_hub_client can fail a LEAKED waiter (no listener left) with
        // StateError('connection closed') when the socket drops — e.g. a
        // flush() waiter abandoned after _send threw on a dead socket.
        // The error lands here as an unhandled async error no call-site
        // try/catch can reach; the fabric already fell back to files, so
        // log it and keep running instead of crashing the CLI.
        if (isHubConnectionTeardown(error)) {
          stderr.writeln(
            'fa: hub connection closed mid-operation — '
            'continuing on the file fabric',
          );
          return;
        }
        handleUncaughtError(error, stackTrace);
      },
    ),
  );
}
