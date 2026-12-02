// The CLI IO surface, split out of `agent_cli.dart` to keep that file
// under the repo's 2800-line size gate (a facade library importing
// `agent_cli.dart`).
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../agent/image_recovery.dart'
    show imageRecoveryFailedText, imageRecoveryNotice, imageRecoveryNoticeText;
import '../agent/image_registry.dart'
    show imageCapLearnedNotice, imageDropReportNotice;
import '../plugins/plugin.dart';
import '../providers/payload_stall.dart'
    show payloadStallAdvice, payloadStallAdviceLine;
import '../providers/copilot_oauth.dart' show copilotProviderCardNotice;
import '../providers/provider_common.dart' show textOnlyImageDropNotice;
import '../providers/stream_trace.dart';
import '../providers/transient_retry_stream.dart';
import '../skills/operative_pins.dart' show operativePinNotice;
import '../task/deliverables.dart' show deliverableDurabilityLog;
import '../task/delivery_slo.dart' show deliverySloSink;
import 'agent_cli.dart';
import 'key_event.dart';
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';
import 'prompt_templates.dart' show defaultAgentMode;
import 'tui_repl.dart' show TuiStyle;
import 'tui_theme.dart' show tuiAccent2Soft, tuiAccentSoft;

/// Terminal IO abstracted for testability.
///
/// The real implementation (in `bin/fah.dart`) binds [lines] to stdin,
/// [write]/[writeln] to stdout, and [interrupts] to SIGINT; tests substitute
/// scripted lines and capture output in memory.
///
/// The two output methods are separate channels: [write] carries the primary
/// stream (assistant text deltas, the input prompt), [writeln] carries
/// one-line diagnostics (tool indicators, notices, errors). The interactive
/// terminal merges both on stdout; a headless host routes [writeln] to
/// stderr so stdout stays pipeable.
abstract interface class CliIO {
  /// User-typed input lines, without the trailing newline.
  Stream<String> get lines;

  /// Cancel signals (Ctrl-C). Each event aborts the current run.
  Stream<void> get interrupts;

  /// Raw key events when the terminal is in raw mode. Non-raw hosts (tests,
  /// headless, web) provide an empty stream.
  Stream<KeyEvent> get keys;

  /// Whether the underlying terminal supports raw-mode character input with
  /// ANSI escape sequences. True for dart:io terminals; false for tests.
  bool get supportsRawMode;

  /// Writes [text] without a trailing newline (streaming deltas).
  void write(String text);

  /// Writes [text] followed by a newline.
  void writeln(String text);

  /// Whether a human is present to answer approval prompts (a real terminal,
  /// not piped input). When false, prompt-policy tool calls are denied with
  /// a reason — the safe non-interactive default.
  bool get isInteractive;

  /// Terminal width in columns. Non-TUI hosts use the 80-column default.
  int get columns => 80;

  /// Terminal height in rows. Non-TUI hosts use the 24-row default.
  int get rows => 24;
}

/// The default system prompt for the CLI agent.
String defaultAgentCliSystemPrompt(String cwd) =>
    defaultAgentMode(cwd).systemPrompt;

/// Adapts [CliIO] to the [PluginIO] surface exposed to plugins.
final class CliPluginIO implements PluginIO {
  CliPluginIO(this._io);

  final CliIO _io;

  @override
  void write(String text) => _io.write(text);

  @override
  void writeln(String text) => _io.writeln(text);
}

/// Wraps another [CliIO] and routes [write]/[writeln] into the active
/// [FaTuiController] output history while it is running. Input and interrupt
/// streams are delegated unchanged.
final class TuiCliIO implements CliIO {
  TuiCliIO(this._delegate);

  final CliIO _delegate;
  /// Internal: shared across the agent_cli facade files.
  @internal
  FaTuiController? tui;

  @override
  Stream<String> get lines => _delegate.lines;

  @override
  Stream<void> get interrupts => _delegate.interrupts;

  @override
  Stream<KeyEvent> get keys => _delegate.keys;

  @override
  bool get supportsRawMode => _delegate.supportsRawMode;

  @override
  bool get isInteractive => _delegate.isInteractive;

  @override
  int get columns => _delegate.columns;

  @override
  int get rows => _delegate.rows;

  @override
  void write(String text) {
    final tui = this.tui;
    if (tui != null) {
      // StreamTrace render mark (diagnostic, no-op unless active): text
      // and thinking deltas both reach the screen through this seam in
      // TUI mode — the emit→render gap names the loop/UI cost. Only the
      // sendOutput branch marks: when the TUI is not attached yet this
      // write delegates to the raw terminal IO, whose own write carries
      // the mark — a surface write is never double-counted.
      StreamTrace.mark(StreamTraceMark.render, '+${text.length}ch');
      tui.sendOutput(text);
    } else {
      _delegate.write(text);
    }
  }

  @override
  void writeln(String text) {
    final tui = this.tui;
    if (tui != null) {
      tui.sendOutput(text, newline: true);
    } else {
      _delegate.writeln(text);
    }
  }
}

/// Minimal ANSI styling helper. When [enabled] is false all methods return
/// the input unchanged, which keeps tests deterministic and avoids escape
/// sequences in headless / piped output.
/// Internal: shared across the agent_cli facade files.
@internal
final class Style implements TuiStyle {
  Style({required this.enabled});
  final bool enabled;

  String _wrap(String text, String code) =>
      enabled ? '\x1B[${code}m$text\x1B[0m' : text;

  @override
  String bold(String text) => _wrap(text, '1');
  @override
  String dim(String text) => _wrap(text, '2');
  String italic(String text) => _wrap(text, '3');
  String underline(String text) => _wrap(text, '4');
  @override
  String cyan(String text) => _wrap(text, '36');
  @override
  String green(String text) => _wrap(text, '32');
  @override
  String yellow(String text) => _wrap(text, '33');
  String red(String text) => _wrap(text, '31');
  @override
  String magenta(String text) => _wrap(text, '35');

  /// The theme's first accent (fg only), used for the banner title.
  String teal(String text) => enabled ? tuiAccentSoft(text) : text;

  /// The theme's second accent (fg only), used for tool call markers.
  String indigo(String text) => enabled ? tuiAccent2Soft(text) : text;
}

/// Run-notice wiring for [AgentCli], split from agent_cli.dart to keep it
/// under the repo's 2800-line size gate.
extension AgentCliRunNotices on AgentCli {
  /// Test hook: wires the run notices without a full [AgentCli.run] (the
  /// size-gate split moved them beyond a plain unit test's reach).
  void wireRunNoticesForTesting() {
    wireTransientRetryNotice();
    wireCopilotProviderCard();
    wireImageDropNotice();
    _wireImageCapLearnedNotice();
    _wireImageRecoveryNotice();
    _wireTextOnlyImageDropNotice();
    wirePayloadStallAdvice();
    wireDeliverySloNotice();
    wireDeliverableDurabilityLog();
    wireOperativePinNotice();
  }

  /// Transient network retry visibility (the Wi-Fi-switch case): the
  /// retry itself lives in providerStreamFunction; here it gets a voice —
  /// a dim transcript line + an fa.log entry instead of a silent 5s pause.
  ///
  /// gh-1602: a rate-limit-class retry (the ladder's 429 backoff) says
  /// `rate limited` instead of `connection lost` and appends the hidden
  /// `429_retry` record to the session JSONL — the post-mortem surface
  /// that shows a quota blip was absorbed instead of killing the trial.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireTransientRetryNotice() {
    // gh-2476: the per-attempt facts (elapsed + pooled-connection reuse)
    // land immediately before each transport notice — the handler below
    // consumes them when it stamps the `net_retry` record.
    transientRetryAttemptFacts = (facts) => netRetryAttemptFacts = facts;
    transientRetryNotice = (attempt, maxAttempts, delay, reason) {
      // A zero delay is not a retry schedule — it's the connect-stall
      // janitor reporting an abandoned attempt that answered late
      // (issue #1121): drop the retry tail for it.
      final retryTail = delay == Duration.zero
          ? ''
          : ' — retrying in ${delay.inSeconds}s '
                '(attempt ${attempt + 1}/$maxAttempts)';
      // Classification sees the FULL line the ladder passes (gh-1602
      // review r1 thread 5): the ladder hands over the untruncated
      // provider error, so rate-limit wording past the display cap still
      // reads as rate limited and lands in the 429_retry record.
      // Truncation is display-only ([_shortNoticeLine]).
      final rateLimited = matchesRateLimitWording(reason);
      final line = _shortNoticeLine(reason);
      io.writeln(
        style.dim(
          '${rateLimited ? '[net] rate limited' : '[net] connection lost'} '
          '($line)$retryTail',
        ),
      );
      logDiagnostic(
        'transient retry sid=$logSid attempt=${attempt + 1}/$maxAttempts '
        'reason=$line',
      );
      if (rateLimited) {
        _recordRateLimitRetry(attempt, maxAttempts, delay, line);
      } else {
        // gh-2476: every transport-class replay leaves an always-on
        // per-attempt record — the post-mortem surface was rate-limit-only,
        // so "what did the provider say per attempt" was unanswerable for
        // plain connection failures.
        recordNetRetry(attempt, maxAttempts, delay, reason);
      }
    };
  }

  /// The display-only truncation for a notice reason: the first line,
  /// bounded at 120 chars like the ladder's per-attempt evidence log.
  /// Classification never sees this — the notice's reason arrives
  /// untruncated and is classified whole (gh-1602 review r1 thread 5).
  String _shortNoticeLine(String text) {
    final line = text.split('\n').first;
    return line.length <= 120 ? line : '${line.substring(0, 120)}...';
  }

  /// Copilot provider-failure cards (issue #2327 AC3): the token
  /// exchange's geo-restriction family surfaces LOUD — bold transcript
  /// line + fa.log entry. The 2026-11-19 incident's 403 existed only as a
  /// raw fa.log line; the user never saw why Copilot died.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireCopilotProviderCard() {
    copilotProviderCardNotice = (card) {
      io.writeln(style.bold('[copilot] $card'));
      logDiagnostic('copilot card sid=$logSid ${_shortNoticeLine(card)}');
    };
  }

  /// Appends the `429_retry` session record (gh-1602) for a rate-limit
  /// retry the ladder announced. Best-effort — a persist failure never
  /// takes the run down (the task-ledger convention); the fa.log entry
  /// above already carries the facts.
  void _recordRateLimitRetry(
    int attempt,
    int maxAttempts,
    Duration delay,
    String reason,
  ) {
    final session = this.session;
    if (session == null) return;
    unawaited(
      session
          .appendCustomEntry(
            customType: rateLimitRetryRecordType,
            data: {
              // The notice's attempt is the 1-based attempt that JUST
              // FAILED — the count of rate-limit attempts consumed when
              // the retry was scheduled (the notice contract). The faces
              // render attempt + 1, the retry about to run ("attempt
              // 2/4"); the record keeps the contract value so the
              // transcript, fa.log and this record tell one story
              // (gh-1602 review r1 thread 1).
              'attempt': attempt,
              'max_attempts': maxAttempts,
              // 0 = an immediate replay — the watchdog janitor or a
              // mid-answer resume. A cancelled wait records nothing (the
              // notice does not fire for it), so 0 never means "a retry
              // was scheduled and then abandoned" (gh-1602 review r1
              // thread 6).
              'delay_ms': delay.inMilliseconds,
              'reason': reason,
              'ts': DateTime.now().toIso8601String(),
            },
          )
          .then((_) {})
          .catchError((Object error) {
            logDiagnostic('429_retry persist failed sid=$logSid: $error');
          }),
    );
  }

  /// Appends the `net_retry` session record (gh-2476) for a TRANSPORT-class
  /// replay the ladder announced. Best-effort like the 429 sibling — a
  /// persist failure never takes the run down. The reason rides WHOLE (the
  /// gh-2476 capture keeps it bounded ≤2KB) so the record carries the
  /// provider's own detail, plus the HTTP status when the failure message
  /// carries the `ProviderHttpError` `"<code>: …"` head — matched anywhere
  /// in the reason (a watchdog replay story prefixes the provider line).
  /// The ticket-required per-attempt facts (gh-2476 review: elapsed +
  /// pooled-connection reuse, ticket.md:18) ride from the ladder's facts
  /// seam, consumed on read so a facts-less notice (a mid-answer resume)
  /// never stamps a stale replay's facts.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void recordNetRetry(
    int attempt,
    int maxAttempts,
    Duration delay,
    String reason,
  ) {
    final session = this.session;
    if (session == null) return;
    final facts = netRetryAttemptFacts;
    netRetryAttemptFacts = null;
    unawaited(
      session
          .appendCustomEntry(
            customType: netRetryRecordType,
            data: {
              // The 429_retry contract (gh-1602 review r1 thread 1): the
              // 1-based attempt that JUST FAILED.
              'attempt': attempt,
              'max_attempts': maxAttempts,
              'delay_ms': delay.inMilliseconds,
              'status': ?netRetryStatusFromReason(reason),
              // ticket.md:18 — the failed attempt's own duration and the
              // pooled-connection fact, always-on (never a FA_CONN_DEBUG
              // dependency).
              'elapsed_ms': ?facts?.elapsed.inMilliseconds,
              'conn_reused': ?facts?.connReused,
              'reason': reason,
              'ts': DateTime.now().toIso8601String(),
            },
          )
          .then((_) {})
          .catchError((Object error) {
            logDiagnostic('net_retry persist failed sid=$logSid: $error');
          }),
    );
  }

  /// Image registry drop visibility (issues #171 + #1889): the per-image
  /// detail lands in fa.log (never silent at the debug surface), while
  /// the transcript shows ONE latched, aggregated notice per meaningful
  /// drop-situation change — the same dropped set on later requests is
  /// silence, a change or a recovery is one updated line.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireImageDropNotice() {
    imageDropReportNotice = (report) {
      for (final drop in report.drops) {
        logDiagnostic(
          'image registry drop sid=$logSid index=${drop.index} '
          'key=${drop.keyPreview}${drop.fromCurrentMessage ? ' (current)' : ''}',
        );
      }
      final view = imageDropUx.observe(report);
      if (view == null) return;
      final line = '[images] ${view.line}';
      io.writeln(view.prominent ? style.bold(line) : style.dim(line));
    };
  }

  /// Repeated identical-payload stalls (issue #1916 AC3): ONE actionable
  /// advice line per stalled payload instead of endless silent retries —
  /// the dim `[net]` transcript line + fa.log entry, same as the other
  /// net notices.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wirePayloadStallAdvice() {
    payloadStallAdvice = (bytes, fingerprint) {
      io.writeln(style.dim('[net] ${payloadStallAdviceLine(bytes)}'));
      logDiagnostic(
        'payload stall advice sid=$logSid bytes=$bytes fp=$fingerprint',
      );
    };
  }

  /// Adaptive image-cap visibility (issue #1750): when a provider
  /// image-count refusal teaches the loop a smaller cap, say so before
  /// the per-image drop lines follow — never silent.
  void _wireImageCapLearnedNotice() {
    imageCapLearnedNotice = (modelId, cap) {
      io.writeln(
        style.dim(
          '[images] provider refused: too many images for $modelId — '
          'cap learned: $cap; re-sending with fewer images',
        ),
      );
      logDiagnostic('image cap learned sid=$logSid model=$modelId cap=$cap');
    };
  }

  /// gh-1934: the 413 image-payload recovery ladder's voice — the same
  /// dim transcript line + fa.log entry shape as the other image notices.
  /// Pass notices print `[images] recovered from 413: dropped N, stripped
  /// M` once per pass; the exhaustion event prints the actionable failure
  /// (switch provider / lower the budget) exactly once.
  void _wireImageRecoveryNotice() {
    imageRecoveryNotice = (event) {
      if (event.failed) {
        final line = imageRecoveryFailedText(event.providerError ?? 'unknown');
        io.writeln(style.dim(line));
        logDiagnostic(
          'image 413 recovery failed sid=$logSid '
          'error=${event.providerError}',
        );
        return;
      }
      io.writeln(
        style.dim(
          imageRecoveryNoticeText(
            dropped: event.dropped,
            stripped: event.stripped,
          ),
        ),
      );
      logDiagnostic(
        'image 413 recovery pass=${event.pass} sid=$logSid '
        'dropped=${event.dropped} stripped=${event.stripped}',
      );
    };
  }

  /// Skill-pin notice visibility (gh-1409 P4/P5/P6 "never silent"):
  /// budget drops, lifecycle supersedes/drops, and AC3 repairs get the
  /// same dim transcript line + fa.log entry as the image drops.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireOperativePinNotice() {
    operativePinNotice = (notice) {
      io.writeln(style.dim('[skills] $notice'));
      logDiagnostic('operative pin sid=$logSid $notice');
    };
  }

  /// Text-only model image drop visibility (issue #638): when a model
  /// declared text-only forced the request-time strip, say so - a dim
  /// transcript line + an fa.log entry instead of a silent degradation.
  void _wireTextOnlyImageDropNotice() {
    textOnlyImageDropNotice = (dropped) {
      io.writeln(
        style.dim(
          '[images] $dropped image(s) dropped — model declared text-only',
        ),
      );
      logDiagnostic('text-only image drop sid=$logSid count=$dropped');
    };
  }

  /// Delivery SLO visibility (issue #647 AC6): every delivery stage line
  /// lands in fa.log; a BREACH additionally surfaces as a dim transcript
  /// line (stderr in headless mode, where writeln routes) naming the
  /// stalled stage — no silent queues.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireDeliverySloNotice() {
    deliverySloSink = (line) {
      logDiagnostic('delivery slo sid=$logSid $line');
      if (line.contains('BREACH')) io.writeln(style.dim(line));
    };
  }

  /// Deliverable durability visibility (gh-1956 review): a failed or
  /// dropped best-effort artifact row lands in fa.log AND surfaces as a
  /// dim transcript line — the degradation is otherwise only discovered
  /// when a post-resume pointer fails to resolve.
    /// Internal: shared across the agent_cli facade files.
  @internal
  void wireDeliverableDurabilityLog() {
    deliverableDurabilityLog = (line) {
      logDiagnostic('deliverable durability sid=$logSid $line');
      io.writeln(style.dim(line));
    };
  }
}
