// Stdout-purity decorator for HEP events mode (issue #155), split out of
// `agent_cli.dart` to keep the facade under the repo's 2800-line size
// gate.
//
// A facade library importing `agent_cli.dart`, so its declarations reach
// the class's public/@internal surface with no other change.
library;

import 'package:meta/meta.dart';

import '../cli/hep.dart';
import '../cli/key_event.dart';
import '../cli/stream_json.dart';

import 'agent_cli.dart';

/// In `--output events` the HEP stream owns stdout: streaming deltas
/// ([CliIO.write]) are dropped — they ride `message_delta` frames — while
/// diagnostics ([CliIO.writeln]: banners, tool traces, errors) keep
/// flowing to the host's channel (stderr in headless mode).
class HepEventsIO implements CliIO {
  /// Wraps [inner].
  HepEventsIO(this.inner);

  final CliIO inner;

  @override
  void write(String text) {}

  @override
  void writeln(String text) => inner.writeln(text);

  @override
  Stream<String> get lines => inner.lines;

  @override
  Stream<void> get interrupts => inner.interrupts;

  @override
  Stream<KeyEvent> get keys => inner.keys;

  @override
  bool get supportsRawMode => inner.supportsRawMode;

  @override
  bool get isInteractive => inner.isInteractive;

  @override
  int get columns => inner.columns;

  @override
  int get rows => inner.rows;
}

/// Headless structured-output header writes (issues #155/#695): the HEP
/// `hep_header` frame and the stream-json session line are each the FIRST
/// stdout line of their mode, emitted the moment the session id exists —
/// before any agent event can race them. Split into this facade library
/// so [AgentCli.runHeadless] stays under the CRAP gate.
extension AgentCliHeadlessEvents on AgentCli {
  /// Writes the header of every structured mode the run carries (at most
  /// one of [hep]/[streamJson] is non-null in practice — the CLI rejects
  /// `--output` combined with `--output-format stream-json`).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> writeHeadlessEventHeaders({
    HepWriter? hep,
    StreamJsonWriter? streamJson,
  }) async {
    if (hep == null && streamJson == null) return;
    final sessionId = session!.cachedId ?? (await session!.getMetadata()).id;
    hep?.writeHeader(sessionId: sessionId);
    // Stream-json mode: the session header carries the run's cwd (pi's
    // session line shape). `env.cwd`, not `config.env.cwd`: the run
    // operates on the CwdOverrideEnv abstraction (session switching
    // mutates it), so the header reports the effective cwd, not the
    // delegate's original.
    streamJson?.writeHeader(sessionId: sessionId, cwd: env.cwd);
  }
}
