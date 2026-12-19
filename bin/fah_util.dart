import 'package:meta/meta.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
// Windows console code-page tables (fah_console_cp.dart): kernel32 FFI —
// the second VM-only boundary besides dart:io above.
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:yaml/yaml.dart' as yaml;

const _fallbackVersion = '0.1.0';

/// Reads the package version with four fallbacks so compiled binaries stay
/// accurate: `-DFA_VERSION=` baked at compile time (legacy AOT builds), then
/// a `version.txt` file alongside the `dart build cli` bundle, then the
/// `pubspec.yaml` next to the executable (source runs), then the constant.
@internal
String fahPackageVersion() => fahPackageVersionFrom(
  fromEnv: const String.fromEnvironment('FA_VERSION'),
  resolvedExecutable: Platform.resolvedExecutable,
);

@internal
String fahPackageVersionFrom({
  required String fromEnv,
  required String resolvedExecutable,
  String? Function(String path)? readText,
}) {
  if (fromEnv.isNotEmpty) return fromEnv;
  final read =
      readText ??
      (path) {
        final file = File(path);
        return file.existsSync() ? file.readAsStringSync() : null;
      };
  try {
    // Platform.resolvedExecutable always returns the full canonical path,
    // even when the binary was invoked via a bare name or relative path.
    // Platform.script may return a relative path on some platforms, which
    // makes exeDir = cwd instead of the binary's real directory.
    final exeDir = File(resolvedExecutable).parent;
    final bundleRoot = exeDir.parent;
    // Try bundle/version.txt first (dart build cli layout).
    final bundleVersion = read('${bundleRoot.path}/version.txt')?.trim();
    if (bundleVersion != null && bundleVersion.isNotEmpty) {
      return bundleVersion;
    }
    // Try <exe_dir>/version.txt (installer layout: version.txt next to fa).
    final dirVersion = read('${exeDir.path}/version.txt')?.trim();
    if (dirVersion != null && dirVersion.isNotEmpty) return dirVersion;
    // Source run: pubspec.yaml sits two levels up from bin/.
    final source = read('${bundleRoot.path}/pubspec.yaml');
    if (source != null) {
      final doc = yaml.loadYaml(source) as Map;
      final value = doc['version'];
      if (value is String && value.isNotEmpty) return value;
    }
  } on Object {
    // Fall back to the compile-time constant when nothing is available.
  }
  return _fallbackVersion;
}

/// Internal: shared across the fah facade files.
@internal
Never fail(String message) {
  stderr.writeln('fa: $message');
  stderr.writeln('Run with --help for usage.');
  exit(64);
}

/// Internal: shared across the fah facade files.
@internal
Never exitWithUsage(String version) {
  stdout.write(cliHelpText(version));
  exit(0);
}

/// Set once the first SIGTERM arrived in a headless run (issue #155): a
/// second one escalates from graceful to forced.
@internal
var sigtermSeen = false;

/// The in-flight headless run, awaited by the SIGINT/SIGTERM graceful
/// exits (issue #155). Set before the signals can matter, read only from
/// the exit paths.
@internal
Future<int>? headlessRun;

/// Per-process plugin cleanup installed by `runApp` after resolution.
/// Currently removes the hub plugin's runtime plaintext-key overlay.
@internal
Future<void> Function()? fahPluginTeardown;

/// Hard ceiling for the double-press interactive exit. The graceful phase
/// includes terminal restoration, a bounded run wait, session metadata and
/// plugin teardown; any one of them may meet a wedged provider/hub. The
/// caller's `finally` owns exit(130), so completing this wait on timeout is
/// the guarantee that a stuck cleanup cannot keep the process alive.
@internal
const interactiveExitTimeout = Duration(seconds: 8);

/// Awaits one graceful interactive-exit phase without allowing a hung
/// teardown to veto the user's Ctrl+C exit. The unfinished phase remains
/// isolated by the timeout and dies with the process in the caller's
/// `finally`; ordinary non-exit plugin disposal keeps its wait semantics.
@internal
Future<void> awaitInteractiveExitBounded(
  Future<void> Function() body, {
  Duration timeout = interactiveExitTimeout,
}) => body().timeout(timeout, onTimeout: () {});

/// wire-serve (issue #1103): ends the transport (completing the serve
/// future) so a signal-driven exit tears down GRACEFULLY — runWireServe's
/// finally aborts any in-flight run, persists, and the process exits.
/// Null outside wire-serve mode.
@internal
void Function()? wireServeSettle;

/// Graceful headless abort shared by SIGINT and SIGTERM (issue #155):
/// abort the run, wait for it to settle (bounded — a wedged provider
/// cannot hold the exit), flush the HEP stream, exit 130.
///
/// gh-1763 AC3: the abort names its signal on stderr — a `SIGTERM` that
/// reached fa from a child process (a broad `pkill` inside a bash tool
/// call) must never read as a user Ctrl+C in the post-mortem log. The
/// exit code stays 130 (the pinned supervisor contract — a second SIGTERM
/// escalates to 143 in the caller).
@internal
void gracefulHeadlessExit(
  void Function() fireInterrupt, {
  String signal = 'SIGINT',
  void Function(int code)? exitFn,
}) {
  if (signal != 'SIGINT') {
    stderr.writeln(
      'fa: $signal received — aborting headless run gracefully '
      '(exit 130; a second $signal forces exit 143)',
    );
  }
  fireInterrupt();
  wireServeSettle?.call();
  final run = headlessRun;
  unawaited(
    Future(() async {
      if (run != null) {
        await run.timeout(const Duration(seconds: 10), onTimeout: () => 130);
      }
      try {
        await fahPluginTeardown?.call();
      } on Object {
        // Plugin cleanup is best-effort and must never replace exit 130.
      }
      // gh-1455: drain the serialized line chain instead of a bare flush —
      // a flush racing the in-flight per-line flushes is the exact
      // "StreamSink is bound to a stream" teardown crash.
      await drainStdoutLines();
    }).whenComplete(() => (exitFn ?? exit)(130)),
  );
}

/// gh-1455: the ONE write+flush chain for headless stdout (HEP v1 and
/// stream-json lines). `stdout.flush()` marks the sink "bound" while in
/// flight, so the old unawaited per-line `stdout.flush()` racing the next
/// `writeln` — or the exit paths' own flush — threw the synchronous
/// `StateError("StreamSink is bound to a stream")` from an event-callback
/// frame: an uncaught zone error that crashed shutdown (crash.log) and let
/// the process linger until the runner's stall-kill. Every link is
/// guarded, so the chain itself can never reject; nothing escapes after
/// teardown.
Future<void> _stdoutLineChain = Future<void>.value();

/// Appends one line to [_stdoutLineChain] — write, then flush, both
/// guarded. Never throws.
void _enqueueStdoutLine(String line) {
  _stdoutLineChain = _stdoutLineChain.then((_) async {
    try {
      stdout.writeln(line);
      await stdout.flush();
    } on Object {
      // The sink is being torn down (or its stream already closed): a
      // crashed writer must not surface as an uncaught zone error.
    }
  });
}

/// Drains the line chain and flushes once more — the exit paths call this
/// instead of a bare `await stdout.flush()` so a final flush can never
/// overlap an in-flight chain link. Re-drains while stragglers enqueue
/// behind us (bounded), so the final flush is the true last sink
/// operation. Never throws.
Future<void> drainStdoutLines() async {
  for (var round = 0; round < 8; round++) {
    final chain = _stdoutLineChain;
    await chain;
    if (identical(chain, _stdoutLineChain)) break;
  }
  try {
    await stdout.flush();
  } on Object {
    // Same teardown guard as [_enqueueStdoutLine].
  }
}

/// One HEP JSONL line to stdout, flushed immediately (issue #155): a
/// supervisor tailing the pipe must never wait on a buffer.
@internal
void writeHepLine(String line) {
  _enqueueStdoutLine(line);
}

/// One stream-json NDJSON line to stdout, flushed immediately (issue
/// #695): same live-pipe contract as HEP — `| jq` consumers tail the
/// stream line by line, and jsonEncode output is always single-line.
@internal
void writeStreamJsonLine(String line) {
  _enqueueStdoutLine(line);
}

/// The mime reported when the magic-byte sniff misses — callers treat it
/// as "not an image" (issue #196 `--attach` passthrough).
@internal
const unknownAttachMime = 'application/octet-stream';

/// Image type by magic bytes (issue #155 `--attach`): the file extension
/// is untrusted; the first bytes are. png/jpeg/gif/webp covered, else
/// [unknownAttachMime].
@internal
String sniffMime(Uint8List bytes) {
  bool startsWith(List<int> magic) {
    if (bytes.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) return false;
    }
    return true;
  }

  const png = [137, 80, 78, 71, 13, 10, 26, 10];
  if (startsWith(png)) return 'image/png';
  if (startsWith([0xFF, 0xD8, 0xFF])) return 'image/jpeg';
  if (startsWith([0x47, 0x49, 0x46, 0x38])) return 'image/gif';
  if (startsWith([0x52, 0x49, 0x46, 0x46]) &&
      bytes.length > 12 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return 'image/webp';
  }
  return unknownAttachMime;
}

/// Internal: shared across the fah facade files.
@internal
Never exitWithVersion(String version, {String? output}) {
  if (output == 'json') {
    // Machine-readable for supervisors (issue #155): version + HEP
    // protocol version, one JSON object.
    stdout.writeln(jsonEncode({'version': version, 'hep': hepVersion}));
    exit(0);
  }
  stdout.writeln('fa $version');
  exit(0);
}

/// Writes an uncaught error to `~/.fah/crash.log` and stderr, then exits
/// non-zero. This is the last-resort handler so users can report what
/// happened instead of the CLI silently disappearing.
@internal
void handleUncaughtError(
  Object error,
  StackTrace stackTrace, {
  String? homeOverride,
  void Function(int code)? exitFn,
}) {
  final message = 'fa crashed: $error';
  stderr.writeln(message);
  if (error is SessionException ||
      message.contains('Failed to create session directory')) {
    stderr.writeln(
      '\nTip: If this is a permission issue with session storage, you can fix it by running:\n'
      '  sudo chown -R \$(whoami) ~/Library/"Group Containers"/group.dev.fa1.shared\n'
      '  chmod -R u+rwx ~/Library/"Group Containers"/group.dev.fa1.shared\n'
      'Or start fa with a custom session storage path:\n'
      '  fa --session-root ~/.fah/sessions\n',
    );
  }
  try {
    final home =
        homeOverride ??
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'];
    if (home != null && home.isNotEmpty) {
      final dir = Directory('$home/.fah');
      dir.createSync(recursive: true);
      final log = File('${dir.path}/crash.log');
      final timestamp = DateTime.now().toUtc().toIso8601String();
      final version = fahPackageVersion();
      final buffer = StringBuffer()
        ..writeln('timestamp: $timestamp')
        ..writeln('version: $version')
        ..writeln('type: ${error.runtimeType}')
        ..writeln('error: $error')
        ..writeln('stack:')
        ..writeln(stackTrace);
      log.writeAsStringSync('$buffer\n', mode: FileMode.append);
      stderr.writeln('details appended to ${log.path}');
    }
  } on Object catch (e) {
    stderr.writeln('could not write crash log: $e');
  }
  stderr.writeln('Run with --help for usage.');
  (exitFn ?? exit)(1);
}

/// Internal: shared across the fah facade files.
@internal
String resolveApiKey(
  String provider,
  SecureKeyCache keys, {
  String? fallback,
  String? baseUrl,
  Iterable<String>? scopedKeyNames,
}) {
  final key =
      optionalProviderApiKey(
        provider,
        keys,
        baseUrl: baseUrl,
        scopedKeyNames: scopedKeyNames,
      ) ??
      fallback;
  if (key == null || key.isEmpty) {
    fail(
      'missing API key: set ${apiKeyEnvNames(provider).first} in the '
      'environment',
    );
  }
  return key;
}

/// Internal: shared across the fah facade files.
@internal
String defaultSessionRoot() {
  final home = homeDir();
  if (Platform.isMacOS) {
    // Share sessions with the app only when macOS materialized its App
    // Group container (i.e. the entitled app is installed). Probing must
    // NOT create the container ourselves: under a fake HOME (integration
    // tests) that would silently relocate the sessions they then read.
    final container = '$home/Library/Group Containers/group.dev.fa1.shared';
    final groupDir = '$container/fa/sessions';
    if (Directory(container).existsSync() && _isDirWritable(groupDir)) {
      return groupDir;
    }
    return '$home/.fah/sessions';
  }
  return '$home/.fah/sessions';
}

bool _isDirWritable(String path) {
  try {
    final dir = Directory(path);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final probe = File('$path/.probe_${DateTime.now().microsecondsSinceEpoch}');
    probe.writeAsStringSync('');
    probe.deleteSync();
    return true;
  } catch (_) {
    return false;
  }
}

/// Internal: shared across the fah facade files.
@internal
String homeDir() {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  if (home == null || home.isEmpty) {
    fail('cannot resolve home directory; pass --session-root');
  }
  return home;
}

/// This host's machine name for `name@machine` addressing (issue #27
/// phase 2). Null when the platform cannot name the host — suffixed
/// addresses then never resolve locally.
@internal
String? localMachineName() {
  try {
    final name = Platform.localHostname.trim();
    return name.isEmpty ? null : name;
  } on Object {
    return null;
  }
}

/// The runtime `FA_PROVIDERS` env override, applied at startup (the
/// dart-define always wins over it; see [providerEnabledInBuild]).
@internal
void applyProviderFilterEnv() {
  final value = Platform.environment['FA_PROVIDERS'];
  if (value != null && value.trim().isNotEmpty) {
    providerFilterEnvOverride = value;
  }
}

/// The runtime `CODEMIE_CLIENT_ID` env override, applied at startup (issue
/// #2426 review): orgs whose CodeMie gateway attributes budgets to a
/// different registered client id set it instead of patching the constant.
@internal
void applyCodeMieClientEnv() {
  codeMieClientOverride = resolveCodeMieClientOverride(Platform.environment);
}

/// Truthy env-var check (`1`/`true`/`yes`/`on`, case-insensitive).
/// The inverse default for flags that are ON unless explicitly disabled:
/// unset or a truthy value → true; only `0`/`false`/`no`/`off` → false.
@internal
bool envNotFalsy(String name, {Map<String, String>? env}) {
  final value = (env ?? Platform.environment)[name]?.trim().toLowerCase();
  return value != '0' && value != 'false' && value != 'no' && value != 'off';
}

/// Truthy env-var check for opt-in flags (`1`/`true`/`yes`/`on`).
@internal
bool envTruthy(String name, {Map<String, String>? env}) {
  final value = (env ?? Platform.environment)[name]?.trim().toLowerCase();
  return value == '1' || value == 'true' || value == 'yes' || value == 'on';
}

/// Tri-state env-var check: `1/true/yes/on` → true, `0/false/no/off` →
/// false, unset or unrecognized (e.g. `auto`) → null. Strict sets — any
/// other garbage must not silently force the flag on.
@internal
bool? envTristate(String name, {Map<String, String>? env}) {
  final raw = (env ?? Platform.environment)[name]?.trim().toLowerCase();
  if (raw == null || raw.isEmpty) return null;
  const on = {'1', 'true', 'yes', 'on'};
  const off = {'0', 'false', 'no', 'off'};
  if (on.contains(raw)) return true;
  if (off.contains(raw)) return false;
  return null;
}

/// The executable used to wake asleep cross-session mailboxes and to spawn
/// the connector daemon: this process's own path when it is a compiled
/// snapshot, or null to fall back to `fa` on PATH (a `dart run` VM cannot
/// be re-spawned with session args). See `resolveWakeExecutable` for why
/// this must not read `Platform.script` (gh-2592).
String? wakeExecutable() => resolveWakeExecutable(
  resolvedExecutable: Platform.resolvedExecutable,
  pathSeparator: Platform.pathSeparator,
);
