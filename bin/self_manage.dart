/// Self-management quick commands for the `fa` executable: `fa update`
/// (fetch and swap in the latest release binary) and `fa uninstall`
/// (remove the binary, its PATH entry, and — after a second confirmation —
/// the `~/.fah` data directory).
///
/// `dart:io` is allowed here (same as `fah.dart`): everything the core
/// library cannot touch directly (process env, the registry, files).
library;

import 'dart:async' show Completer, StreamSubscription, TimeoutException, Timer;
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Uint8List;

import 'package:http/http.dart' as http;

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:cryptography/cryptography.dart' show RsaPublicKey;
import 'package:flutter_agent_harness/src/cli/binary_swap.dart';
import 'package:pointycastle/export.dart'
    show
        PublicKeyParameter,
        RSAPublicKey,
        RSASigner,
        RSASignature,
        SHA256Digest;

typedef StreamedResponseOutcomePair = (
  http.StreamedResponse?,
  ArchiveDownloadOutcome?,
);
typedef ArchiveDownloadOutcomeBoolPair = (ArchiveDownloadOutcome?, bool);
typedef IntStringPair = (int, String?);
typedef TagAttempts = ({String tag, int attempts});
typedef StopBytes = ({ApplyUpdateOutcome? stop, List<int> bytes});

const _repo = 'IstiN/flutter_agent_harness';

/// Network bounds for the self-update paths: metadata answers (latest
/// tag, manifest, signature) within [kFaUpdateNetworkTimeout]; the
/// archive body is bounded by NO-PROGRESS, not by a wall clock
/// (gh-2043). Anything exceeding its bound aborts the update —
/// fail-closed, never a hang (issue #1377 review r4).

/// Metadata answers (latest tag, manifest, signature) must land within
/// this bound; slower means the update aborts, fail-closed.
const Duration kFaUpdateNetworkTimeout = Duration(seconds: 15);

/// The no-progress bound for the archive body (gh-2043): a body that
/// delivers NO bytes for this long aborts with a "no progress for Ns"
/// message. The hang protection of the old 2-minute total cap survives;
/// a slow-but-steady link (~70–100 KB/s on corporate proxies) now
/// finishes its tens of MB, which the old TOTAL wall clock killed.
const Duration kFaUpdateStallTimeout = Duration(seconds: 45);

/// The generous backstop for one body attempt (gh-2043): the old
/// 2-minute total wall clock, raised. A pathological trickle that never
/// stalls but never finishes still cannot hang the update forever.
const Duration kFaUpdateTotalTimeout = Duration(minutes: 15);

/// Bytes between progress lines on the archive body (gh-2043): a slow
/// update must never look dead.
const int kFaUpdateProgressStepBytes = 2 * 1024 * 1024;

/// `9.5 MB`-style byte counts (MB = MiB, one decimal; KB below 1 MiB).
String _formatBytes(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) return '${(bytes / 1024).round()} KB';
  return '$bytes B';
}

/// `45s` / `2m15s` / `250ms`-style spans.
String _formatSpan(Duration span) {
  if (span.inMinutes >= 1) {
    return '${span.inMinutes}m${span.inSeconds % 60}s';
  }
  if (span.inSeconds >= 1) return '${span.inSeconds}s';
  return '${span.inMilliseconds}ms';
}

/// `2.1 MB/s` / `350 KB/s`-style average speed over [elapsed].
String _formatSpeed(int bytes, Duration elapsed) {
  final perSecond = elapsed.inMilliseconds > 0
      ? bytes * 1000 / elapsed.inMilliseconds
      : 0.0;
  if (perSecond >= 1024 * 1024) {
    return '${(perSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
  }
  return '${perSecond.round()} KB/s';
}

/// One MiB — the MB/KB unit boundary of the progress line.
const int _mib = 1024 * 1024;

/// The `4.2`/`9.5` side of a progress line (one decimal in MB, rounded
/// KB below one MiB) — one shared unit for both sides.
String _progressSide(int bytes, bool asMb) => asMb
    ? (bytes / _mib).toStringAsFixed(1)
    : (bytes / 1024).round().toString();

/// A progress line (`downloading… 4.2/9.5 MB`, gh-2043 AC2): the
/// denominator is the full archive size when known — `downloading… 400
/// KB` when it is not.
String _progressLine(int receivedNow, int? totalBytes) {
  if (totalBytes == null) return 'downloading… ${_formatBytes(receivedNow)}';
  final asMb = receivedNow >= _mib || totalBytes >= _mib;
  return 'downloading… '
      '${_progressSide(receivedNow, asMb)}/${_progressSide(totalBytes, asMb)} '
      '${asMb ? 'MB' : 'KB'}';
}

/// The FULL archive size implied by a resume response: the Content-Range
/// total (`bytes 100-999/1234`) is the truth when the server sends one;
/// `received + remainder` is the fallback — a 206's contentLength is the
/// REMAINDER, never the total (gh-2043 AC2/AC3).
int? _resumeTotalBytes(http.StreamedResponse response, int received) {
  final range = response.headers['content-range'];
  final ranged = range == null ? null : int.tryParse(range.split('/').last);
  if (ranged != null) return ranged;
  final remainder = response.contentLength;
  if (remainder == null || remainder < 0) return null;
  return received + remainder;
}

/// The outcome of a release-archive body download ([downloadArchiveBody],
/// gh-2043): [bytes] on success — otherwise [failureMessage] names why,
/// plus the HTTP [statusCode] when the failure happened at HTTP level.
final class ArchiveDownloadOutcome {
  const ArchiveDownloadOutcome.success(this.bytes, this.elapsed)
    : statusCode = null,
      failureMessage = null;

  /// A stall ("no progress for Ns") or the raised total backstop.
  const ArchiveDownloadOutcome.timedOut(this.failureMessage)
    : bytes = const [],
      elapsed = null,
      statusCode = null;

  /// A transport failure (connect failure, mid-body reset after the
  /// resume retries ran out, clean close below the promised length) —
  /// including a non-[Exception] `Error` thrown by the transport, which
  /// is mapped here instead of crashing the update with a stack trace.
  const ArchiveDownloadOutcome.transport(this.failureMessage)
    : bytes = const [],
      elapsed = null,
      statusCode = null;

  /// A non-200/206 answer: the caller may still have a fallback asset.
  ArchiveDownloadOutcome.http(int code)
    : bytes = const [],
      elapsed = null,
      statusCode = code,
      failureMessage = 'HTTP $code';

  /// The archive bytes; empty exactly on failure.
  final List<int> bytes;

  /// Wall time of the successful body transfer (failures: null).
  final Duration? elapsed;

  /// The HTTP status of the final attempt; null on success and when the
  /// failure happened below HTTP.
  final int? statusCode;

  /// The failure wording; null on success.
  final String? failureMessage;

  bool get ok => failureMessage == null;

  /// Whether the failure carries an HTTP status — the caller's signal to
  /// try a fallback asset (a stall or reset would fail it the same way).
  bool get isHttpFailure => statusCode != null;
}

/// Drains one response body segment into [builder], resetting a stall
/// timer on every chunk. Completes when the stream is done; throws
/// [TimeoutException] when no bytes arrive for [stallTimeout] ("no
/// progress for Ns", gh-2043 AC1) or the segment outlives [totalTimeout]
/// (the raised total backstop); rethrows any stream error (the resume
/// loop decides) — the bytes that arrived before the error STAY in
/// [builder], so a resume can continue from the true offset.
/// [onProgress] receives the absolute received count.
Future<void> _drainBody(
  Stream<List<int>> stream,
  BytesBuilder builder, {
  required Duration stallTimeout,
  required Duration totalTimeout,
  required void Function(int receivedNow) onProgress,
}) {
  final completer = Completer<void>();
  // Nullable, not `late final` (review r6): if `stream.listen` throws
  // synchronously, `fail` runs before any assignment — a `late final`
  // read there would crash the zone long after the outcome resolved.
  StreamSubscription<List<int>>? subscription;
  Timer? stallTimer;
  Timer? totalTimer;

  void fail(Object error) {
    if (completer.isCompleted) return;
    stallTimer?.cancel();
    totalTimer?.cancel();
    subscription?.cancel();
    completer.completeError(error);
  }

  // No-progress bound (gh-2043 AC1): armed before the first byte and
  // reset on every chunk — a slow-but-steady link keeps resetting it, a
  // hung body dies with the stall message.
  void armStall() {
    stallTimer?.cancel();
    stallTimer = Timer(stallTimeout, () {
      fail(
        TimeoutException(
          'no progress for ${_formatSpan(stallTimeout)}',
          stallTimeout,
        ),
      );
    });
  }

  try {
    // The raised total backstop (was the 2-minute wall clock, gh-2043).
    totalTimer = Timer(totalTimeout, () {
      fail(
        TimeoutException(
          'download exceeded ${_formatSpan(totalTimeout)}',
          totalTimeout,
        ),
      );
    });
    armStall();
    subscription = stream.listen(
      (chunk) {
        armStall();
        builder.add(chunk);
        onProgress(builder.length);
      },
      onError: fail,
      onDone: () {
        if (completer.isCompleted) return;
        stallTimer?.cancel();
        totalTimer?.cancel();
        completer.complete();
      },
      cancelOnError: true,
    );
  } on Object catch (error) {
    // A synchronous `listen` throw (review r6) must unwind through the
    // same fail path: the armed timers are cancelled and the error
    // becomes the drain failure, not a stray timer firing later.
    fail(error);
  }
  return completer.future;
}

/// The mutable state of one archive-body download (gh-2043): the bytes
/// received so far, the resume budget, and the full size once known.
/// One attempt = open (headers bound) + drain (stall/backstop bounds).
/// The loop lives in [run]; each decision is a small method so no single
/// function carries the whole complexity (crap4dart ratchet).
///
/// The behavioral contract — the bounds, the resume policy, the
/// progress output, "never throws" — is the one on the public
/// [downloadArchiveBody] and is NOT duplicated here (review r7).
final class _BodyDownload {
  _BodyDownload({
    required this.say,
    required this.progressStep,
    required this.maxResumeAttempts,
  }) : nextProgressAt = progressStep;

  final void Function(String message) say;
  final int progressStep;
  final int maxResumeAttempts;

  final builder = BytesBuilder(copy: false);
  final _wall = Stopwatch();
  var received = 0;
  var nextProgressAt = 0;
  int? totalBytes;
  var resumeAttempts = 0;

  /// Wall time across every attempt; valid once [run] returned null.
  var elapsed = Duration.zero;

  /// Prints a progress line at every [progressStep] crossing (AC2).
  void _progress(int receivedNow) {
    if (receivedNow < nextProgressAt) return;
    nextProgressAt = receivedNow + progressStep;
    say(_progressLine(receivedNow, totalBytes));
  }

  /// The shared soft-failure policy (send failure, mid-body reset, clean
  /// early close): retry from the received offset while the budget
  /// allows — [maxResumeAttempts] resume attempts — else the terminal
  /// transport outcome naming [exhaustedMessage]. Null means retry.
  ArchiveDownloadOutcome? _resumeOrGiveUp(String exhaustedMessage) {
    if (resumeAttempts >= maxResumeAttempts) {
      return ArchiveDownloadOutcome.transport(exhaustedMessage);
    }
    resumeAttempts++;
    say(
      'connection lost after ${_formatBytes(received)} — '
      'resuming (attempt $resumeAttempts/$maxResumeAttempts)…',
    );
    return null;
  }

  /// One attempt's headers phase: the request (Range from the received
  /// offset when resuming), the metadata bound on the status line (AC4),
  /// and the status classification. Returns `(response, failure)`: a
  /// non-null [failure] is terminal (an HTTP miss — the caller may have
  /// a fallback asset — or an exhausted resume budget); a null pair
  /// means the budget allows a retry.
  Future<StreamedResponseOutcomePair> _open(
    http.Client client,
    Uri url,
    Duration headersTimeout,
  ) async {
    final request = http.Request('GET', url);
    if (received > 0) request.headers['range'] = 'bytes=$received-';
    final http.StreamedResponse response;
    try {
      response = await client.send(request).timeout(headersTimeout);
    } catch (error) {
      // Any thrown object — `Exception` or `Error` (a misbehaving client
      // wrapper) — is a transport failure, never a crash (review r1).
      // Without bytes there is nothing to resume from: fail now.
      if (received == 0) {
        return (null, ArchiveDownloadOutcome.transport('$error'));
      }
      return (null, _resumeOrGiveUp('$error'));
    }
    if (response.statusCode != 200 && response.statusCode != 206) {
      return (null, ArchiveDownloadOutcome.http(response.statusCode));
    }
    return (response, null);
  }

  /// The total-bytes bookkeeping for a fresh response: a 200 answering a
  /// Range request is the WHOLE archive again (discard the partial
  /// prefix and restart from zero — appending would duplicate it); a
  /// first attempt takes contentLength; a 206 resume derives the full
  /// size from Content-Range / received + remainder (never the
  /// remainder itself).
  void _noteOpen(http.StreamedResponse response) {
    if (received > 0 && response.statusCode == 200) {
      builder.clear();
      received = 0;
      nextProgressAt = progressStep;
      totalBytes = response.contentLength;
      return;
    }
    if (received == 0) {
      totalBytes = response.contentLength;
      return;
    }
    totalBytes ??= _resumeTotalBytes(response, received);
  }

  /// Drains one attempt's body under the stall/backstop bounds (AC1).
  /// A stall or the backstop is terminal — fail-closed, never a resume
  /// case (gh-1377). Any other thrown failure — `Exception` or
  /// non-[Exception] `Error` (review r1) — goes through the resume
  /// policy, keeping the bytes that arrived in the builder so the retry
  /// continues from the true offset. Returns `(failure, retry)`: a
  /// non-null [failure] is terminal; `(null, true)` means retry with the
  /// resume budget spent — the loop must `continue`, never fall through
  /// to the early-close check.
  Future<ArchiveDownloadOutcomeBoolPair> _drain(
    http.StreamedResponse response, {
    required Duration stallTimeout,
    required Duration totalTimeout,
  }) async {
    try {
      await _drainBody(
        response.stream,
        builder,
        stallTimeout: stallTimeout,
        totalTimeout: totalTimeout,
        onProgress: _progress,
      );
    } on TimeoutException catch (error) {
      // Fail-closed (gh-1377): a body that stops delivering bytes — or a
      // trickle that outlives the raised backstop — is a dead download,
      // not a resume case.
      return (
        ArchiveDownloadOutcome.timedOut(error.message ?? 'timed out'),
        false,
      );
    } catch (error) {
      received = builder.length;
      final total = totalBytes;
      if (total != null && received >= total) {
        // Every promised byte is already in the builder (review r5): a
        // tail error — a reset racing the final byte, a proxy that
        // over-sends then dies — must not waste the complete archive on
        // a resume a well-behaved server answers 416.
        return (null, false);
      }
      if (error is! Exception) {
        // A non-network failure (a TypeError from a callback, a
        // StateError from a misbehaving wrapper) must surface, not
        // masquerade as a bad-link day (review r4.2).
        say(
          'download body failed with a non-network '
          '${error.runtimeType}: $error',
        );
      }
      final giveUp = _resumeOrGiveUp(
        'connection lost at ${_formatBytes(received)} '
        '($maxResumeAttempts resume attempts exhausted): $error',
      );
      return (giveUp, giveUp == null);
    }
    received = builder.length;
    return (null, false);
  }

  /// The attempt loop. Null = the archive is complete ([takeBytes]);
  /// non-null = the terminal failure.
  Future<ArchiveDownloadOutcome?> run(
    http.Client client,
    Uri url, {
    required Duration stallTimeout,
    required Duration totalTimeout,
    required Duration headersTimeout,
  }) async {
    _wall.start();
    while (true) {
      final (response, failure) = await _open(client, url, headersTimeout);
      if (failure != null) return failure;
      if (response == null) continue; // resume budget left — retry.
      _noteOpen(response);
      final (drained, retry) = await _drain(
        response,
        stallTimeout: stallTimeout,
        totalTimeout: totalTimeout,
      );
      if (drained != null) return drained;
      if (retry) continue; // resume budget spent on a mid-body death.
      final total = totalBytes;
      if (total != null && received < total) {
        // A clean close below the promised length is the same
        // broken-link family as a mid-body reset: resume if allowed.
        final giveUp = _resumeOrGiveUp(
          'connection closed early at ${_formatBytes(received)} '
          '($maxResumeAttempts resume attempts exhausted)',
        );
        if (giveUp != null) return giveUp;
        continue;
      }
      elapsed = _wall.elapsed;
      return null;
    }
  }

  /// The reassembled archive bytes (call only after [run] returned null).
  List<int> takeBytes() => builder.takeBytes();
}

/// Downloads a release-archive body with the gh-2043 bounds:
///
/// - Headers (the status line) must land within [headersTimeout] — the
///   metadata bound, unchanged (AC4).
/// - The body aborts when NO bytes arrive for [stallTimeout] — a slow
///   but steady link keeps receiving, a hung one dies with a
///   "no progress for Ns" message (AC1).
/// - [totalTimeout] stays as a generous per-attempt backstop for a
///   trickle that never stalls but never finishes (the old 2-minute
///   total wall clock, raised; AC1).
/// - Progress prints every [progressStep] bytes (`downloading… 4.2/9.5
///   MB`) and a final line reports elapsed + average speed (AC2), via
///   [log] (default [_say]).
/// - A mid-body transport error (reset) or a clean close below the
///   promised length retries with an HTTP `Range` from the received
///   offset at most [maxResumeAttempts] times; a server that answers
///   200 to a Range request restarts from zero (AC3). A stall is NOT a
///   resume case — fail-closed (gh-1377).
///
/// Never throws: every failure — an HTTP miss, a stall or backstop
/// timeout, or a transport death (including a non-[Exception] `Error`
/// thrown by the client) — is an [ArchiveDownloadOutcome] (review r1).
Future<ArchiveDownloadOutcome> downloadArchiveBody(
  http.Client client,
  Uri url, {
  void Function(String message)? log,
  Duration stallTimeout = kFaUpdateStallTimeout,
  Duration totalTimeout = kFaUpdateTotalTimeout,
  int progressStep = kFaUpdateProgressStepBytes,
  int maxResumeAttempts = 3,
  Duration headersTimeout = kFaUpdateNetworkTimeout,
}) async {
  final download = _BodyDownload(
    say: log ?? _say,
    progressStep: progressStep,
    maxResumeAttempts: maxResumeAttempts,
  );
  final failure = await download.run(
    client,
    url,
    stallTimeout: stallTimeout,
    totalTimeout: totalTimeout,
    headersTimeout: headersTimeout,
  );
  if (failure != null) return failure;
  final bytes = download.takeBytes();
  final elapsed = download.elapsed;
  download.say(
    'downloaded ${_formatBytes(bytes.length)} in ${_formatSpan(elapsed)} '
    '(${_formatSpeed(bytes.length, elapsed)})',
  );
  return ArchiveDownloadOutcome.success(bytes, elapsed);
}

void _say(String text) => stdout.writeln(text);
void _warn(String text) => stderr.writeln('fa: $text');

/// The host OS/arch pair as used in the release asset names.
String? _archiveName() => archiveNameFor(Abi.current().toString());

/// The release asset name for an OS/arch pair (`windows_x64`, `macos_arm64`,
/// … as `Abi.current()` reports them), or null when there is no prebuilt
/// archive for the platform.
String? archiveNameFor(String abi) {
  return switch (abi) {
    'windows_x64' => 'fa-windows-x64.zip',
    'macos_x64' => 'fa-macos-x64.tar.gz',
    'macos_arm64' => 'fa-macos-arm64.tar.gz',
    'linux_x64' => 'fa-linux-x64.tar.gz',
    'linux_arm64' => 'fa-linux-arm64.tar.gz',
    _ => null,
  };
}

/// How this fa was installed: a release binary, a `dart pub global`
/// activation, or a source/dev run (update/uninstall refuse the latter).
enum InstallKind { binary, pubGlobal, devRun }

/// The detected install (kind + executable path).
final class Install {
  /// Creates the install descriptor.
  const Install(this.kind, this.executable);

  /// How this fa was installed.
  final InstallKind kind;

  /// The executable to replace/remove (binary installs only).
  final String executable;
}

/// Magic bytes of native executables: Mach-O (32/64-bit + fat), ELF, PE.
const _nativeMagics = [
  [0xFE, 0xED, 0xFA, 0xCE], // Mach-O 32-bit
  [0xFE, 0xED, 0xFA, 0xCF], // Mach-O 64-bit
  [0xCE, 0xFA, 0xED, 0xFE], // Mach-O 32-bit (byte-swapped)
  [0xCF, 0xFA, 0xED, 0xFE], // Mach-O 64-bit (byte-swapped)
  [0xCA, 0xFE, 0xBA, 0xBE], // Mach-O fat
  [0x7F, 0x45, 0x4C, 0x46], // ELF
  [0x4D, 0x5A], // PE (MZ)
];

/// Whether [bytes] starts with [magic].
bool _matchesMagic(List<int> bytes, List<int> magic) {
  if (bytes.length < magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (bytes[i] != magic[i]) return false;
  }
  return true;
}

bool _isNativeExecutable(String path) {
  final file = File(path);
  if (!file.existsSync()) return false;
  final bytes = file.openSync().readSync(4);
  return _nativeMagics.any((magic) => _matchesMagic(bytes, magic));
}

/// Classifies the install from the two platform paths (injectable for
/// tests): a `.dart` script is a dev run; a pub-cache path holding a pub
/// snapshot is a pub-global activation; anything else — including a NATIVE
/// AOT binary placed under pub-cache (installer/manual swap), which pub
/// cannot rebuild over ("Failed to decode data using encoding 'utf-8'") —
/// is a release binary.
Install classifyInstall({
  required String scriptPath,
  required String executablePath,
}) {
  if (scriptPath.endsWith('.dart')) {
    return Install(InstallKind.devRun, scriptPath);
  }
  final lower = executablePath.toLowerCase();
  if ((lower.contains('pub-cache') || lower.contains(r'pub\cache')) &&
      !_isNativeExecutable(executablePath)) {
    return Install(InstallKind.pubGlobal, executablePath);
  }
  return Install(InstallKind.binary, executablePath);
}

Install _detectInstall() => classifyInstall(
  scriptPath: Platform.script.toFilePath(),
  executablePath: Platform.resolvedExecutable,
);

/// Fetches the latest release tag (e.g. `v0.1.44`). The HTML permalink's
/// 302 is tried first (the API's unauthenticated rate limit is easy to hit
/// on shared IPs); the JSON API is the fallback. Null when neither works.
///
/// [client] defaults to a fresh [http.Client] (closed before returning).
Future<String?> fetchLatestTag({http.Client? client}) async {
  final own = client ?? http.Client();
  try {
    final permalink = Uri.parse('https://github.com/$_repo/releases/latest');
    final request = http.Request('GET', permalink)..followRedirects = false;
    final redirected = await own.send(request);
    final location = redirected.headers['location'];
    if (location != null) {
      final match = RegExp(r'/releases/tag/([^/]+)').firstMatch(location);
      if (match != null) return match.group(1);
    }
    final response = await own.get(
      Uri.parse('https://api.github.com/repos/$_repo/releases/latest'),
      headers: {'Accept': 'application/vnd.github+json'},
    );
    if (response.statusCode != 200) return null;
    final body = jsonDecode(response.body);
    return body is Map<String, dynamic> ? body['tag_name'] as String? : null;
  } finally {
    if (client == null) own.close();
  }
}

/// Compares two dotted version strings (`v` prefix ignored, missing
/// components are zero): negative when [a] is older than [b], positive
/// when newer, zero when equal.
int compareVersions(String a, String b) {
  List<int> parts(String v) => [
    for (final piece in v.replaceFirst(RegExp('^v'), '').split('.'))
      int.tryParse(piece) ?? 0,
  ];
  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

/// The pinned release trust anchor — byte-identical to
/// TRUSTED_SIGNING_PEM in site/install.sh. Archives are only applied when
/// their signed SHA256SUMS verifies against this key.
const String kFaReleaseSigningPem =
    '-----BEGIN PUBLIC KEY-----\n'
    'MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA/F/wk8xOz9U/sjsGJKn2\n'
    'sDuqF3KxG8UXJsC95fSp6Bpm3hjPEVF1wsYycEy4KeCRpKBeyJGqhIoiEBeQBUgz\n'
    'NKEOjEoGuZxLgtOL2/0OkDVLpXA/q5gmdey0yWx+P5I9ShDMuQWgbG1wR55ti6lD\n'
    '0b/jhG9OUVTDjSDG2jvbxx27gAx1NMX6IgMAx6u3djYKyRMdj/DRqZXkv2cUO8RS\n'
    'elhwcSChDKrVjrIaFru8iw7eBS0c5SNV1D9qLESNklFR5tTf9R4Uv1/ixTIN56tk\n'
    'j8l7HrWT0NmFNU5d2sy33pbbsACqqGHSeCVnAEZmrn0vzZ25onFQbr68qIhPCQUq\n'
    'z7DTlxKxdRViEkZwRGpKTSWnS5stu/Y+ReD/XeZgKFduje98kcVvHFyyfaQt6Wee\n'
    '6ZO/s6AMByqPTI1eJCkxe53LkIiQs5py3a5whKrkPy99/C1uOrmGiJurA3luAbhD\n'
    'guzhAH54jqj2XuzD8HQujgq+5Edt80HK4jvfbzN3XQE+XQB7s10KAvAcmhoPONn3\n'
    'JctJXd6etpAaHg56YciFqzOa+/oyE4sgjunGqq0s4hx0ROHIhLC2almcekZFLEit\n'
    '+GmhARJnFP2Nem6owJ1PSYzIWT5zVjrA4pK4VJGA6EC2H2poBq4x7tkDugQYxdgC\n'
    'P2gLH2uyw0KaQBQa1CQVCnUCAwEAAQ==\n'
    '-----END PUBLIC KEY-----';

/// Whether two byte lists are identical.
bool _listEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Minimal DER reader: hands out the value octets of consecutive
/// tag-length-value elements.
final class _DerReader {
  _DerReader(this.bytes);

  final List<int> bytes;
  var pos = 0;

  /// Reads the next element — which must carry [tag] — and returns its
  /// value octets.
  List<int> take(int tag) {
    if (pos >= bytes.length || bytes[pos++] != tag) {
      throw const FormatException('unexpected DER tag');
    }
    var length = bytes[pos++];
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | bytes[pos++];
      }
    }
    final value = bytes.sublist(pos, pos + length);
    pos += length;
    return value;
  }
}

/// The rsaEncryption OID (1.2.840.113549.1.1.1) in DER form.
const _rsaEncryptionOid = [
  0x2a,
  0x86,
  0x48,
  0x86,
  0xf7,
  0x0d,
  0x01,
  0x01,
  0x01,
];

/// Drops the sign padding of a DER positive INTEGER (one leading 0x00).
List<int> _unsignedInteger(List<int> bytes) =>
    bytes.length > 1 && bytes.first == 0 ? bytes.sublist(1) : bytes;

/// Reads an unsigned big-endian byte list (DER INTEGER content) as a
/// [BigInt] for pointycastle's RSA key.
BigInt _bytesToBigInt(List<int> bytes) => BigInt.parse(
  bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
  radix: 16,
);

/// Parses a PEM `BEGIN PUBLIC KEY` (SPKI) RSA public key into its
/// modulus/exponent bytes. Public for the provenance tests.
RsaPublicKey rsaPublicKeyFromPem(String pem) {
  final base64Body = pem
      .split('\n')
      .where((line) => !line.startsWith('-----'))
      .join();
  final der = base64Decode(base64Body.replaceAll(RegExp(r'\s'), ''));
  final spki = _DerReader(der);
  // spki content: SEQUENCE{OID rsaEncryption, NULL}, BIT STRING{key}.
  final content = _DerReader(spki.take(0x30));
  final algorithm = _DerReader(content.take(0x30)); // AlgorithmIdentifier
  if (!_listEquals(algorithm.take(0x06), _rsaEncryptionOid)) {
    throw const FormatException('not an rsaEncryption SPKI');
  }
  // BIT STRING: one unused-bits octet, then SEQUENCE{INTEGER n, INTEGER e}.
  final rsa = _DerReader(_DerReader(content.take(0x03).sublist(1)).take(0x30));
  return RsaPublicKey(
    n: _unsignedInteger(rsa.take(0x02)), // INTEGER modulus
    e: _unsignedInteger(rsa.take(0x02)), // INTEGER exponent
  );
}

/// The hex digest [archiveName] is listed with in a sha256sum-style
/// [manifest] (`<hex>  <name>`, the `*` binary-mode marker tolerated), or
/// null when it is not listed.
String? _manifestDigest(String manifest, String archiveName) {
  for (final line in manifest.split('\n')) {
    // sha256sum text mode emits TWO spaces between digest and name; the
    // `*` binary-mode marker is tolerated. Whitespace around the name is
    // never part of it.
    final match = RegExp(
      r'^([0-9a-fA-F]{64})[ \t]+\*?(.+?)[ \t]*$',
    ).firstMatch(line.trim());
    if (match != null && match.group(2) == archiveName) return match.group(1);
  }
  return null;
}

/// Verifies the release provenance of [archiveBytes]: fetches the
/// SHA256SUMS manifest of [tag] and its signature, checks the RSA
/// PKCS#1 v1.5 SHA-256 signature against the [pem] trust anchor, and
/// compares the manifest digest for [archiveName] with the archive.
/// False — never a throw — on ANY failure (missing assets, bad signature,
/// unlisted or mismatched digest), so a broken release is just an aborted
/// update.
Future<bool> verifyReleaseProvenance({
  required http.Client client,
  required String tag,
  required String archiveName,
  required List<int> archiveBytes,
  String pem = kFaReleaseSigningPem,
}) async {
  try {
    final sumsUri = Uri.parse(
      'https://github.com/$_repo/releases/download/$tag/SHA256SUMS',
    );
    final sums = await client.get(sumsUri).timeout(kFaUpdateNetworkTimeout);
    final sig = await client
        .get(sumsUri.replace(path: '${sumsUri.path}.sig'))
        .timeout(kFaUpdateNetworkTimeout);
    if (sums.statusCode != 200 || sig.statusCode != 200) return false;
    // package:cryptography's RsaSsaPkcs1v15 throws UnimplementedError on
    // the VM (only WebCrypto backs it) — verify with pointycastle's pure
    // Dart RSA instead (issue #1377 review r7). PKCS#1 v1.5 + SHA-256,
    // the exact scheme `openssl dgst -sha256 -verify` checks.
    final key = rsaPublicKeyFromPem(pem);
    final signer = RSASigner(SHA256Digest(), '0609608648016503040201');
    signer.init(
      false,
      PublicKeyParameter<RSAPublicKey>(
        RSAPublicKey(_bytesToBigInt(key.n), _bytesToBigInt(key.e)),
      ),
    );
    final verified = signer.verifySignature(
      Uint8List.fromList(sums.bodyBytes),
      RSASignature(Uint8List.fromList(sig.bodyBytes)),
    );
    if (!verified) return false;
    final expected = _manifestDigest(sums.body, archiveName);
    if (expected == null) return false;
    return sha256.convert(archiveBytes).toString() == expected.toLowerCase();
  } catch (_) {
    return false;
  }
}

/// Runs the NEW executable's managed-connector restart after a successful
/// binary swap/activation. Update success never depends on this best-effort
/// restart: the new CLI is already installed and an unmanaged/stopped daemon
/// intentionally stays stopped. Windows has no managed connector service.
Future<void> restartConnectorAfterBinarySwap(
  String executable,
  Future<ProcessResult> Function(String, List<String>) runProcess,
) async {
  if (Platform.isWindows) return;
  try {
    final result = await runProcess(executable, ['connector', 'restart']);
    if (result.exitCode != 0) {
      _warn(
        'updated fa, but the connector daemon restart failed; '
        'run `fa connector restart` manually.',
      );
    }
  } on Object {
    _warn(
      'updated fa, but the connector daemon restart failed; '
      'run `fa connector restart` manually.',
    );
  }
}

/// `fa update`: downloads the latest release binary for this platform and
/// swaps it in (atomic rename on Unix; rename-aside of the locked exe on
/// Windows). Pub-global installs re-activate; dev runs are refused.
///
/// [detectInstall], [newClient], and [runProcess] are test seams; the
/// defaults are the real platform behavior. [stallTimeout]/[totalTimeout]
/// are the gh-2043 body bounds (see [downloadArchiveBody]).
Future<int> runSelfUpdate({
  required String currentVersion,
  Install Function() detectInstall = _detectInstall,
  http.Client Function() newClient = http.Client.new,
  Future<ProcessResult> Function(String, List<String>) runProcess = Process.run,
  String pem = kFaReleaseSigningPem,
  Duration stallTimeout = kFaUpdateStallTimeout,
  Duration totalTimeout = kFaUpdateTotalTimeout,
}) async {
  final install = detectInstall();
  if (install.kind == InstallKind.devRun) {
    _warn('fa update works for installed binaries, not source runs.');
    return 1;
  }

  final client = newClient();
  try {
    _say('current version: $currentVersion');
    final tag = await fetchLatestTag(client: client);
    if (tag == null) {
      _warn('cannot reach GitHub Releases (network or rate limit)');
      return 1;
    }
    final latest = tag.replaceFirst('v', '');
    _say('latest release:  $latest');
    if (compareVersions(latest, currentVersion) <= 0) {
      _say('already up to date.');
      return 0;
    }

    if (install.kind == InstallKind.pubGlobal) {
      final update = await _pubGlobalUpdate(
        currentVersion: currentVersion,
        latest: latest,
        runProcess: runProcess,
      );
      final (updateExitCode, _) = update;
      if (updateExitCode == 0) {
        await restartConnectorAfterBinarySwap(_whichFa() ?? 'fa', runProcess);
      }
      return updateExitCode;
    }

    return await _binaryUpdate(
      client,
      install,
      tag,
      latest,
      runProcess,
      pem,
      stallTimeout: stallTimeout,
      totalTimeout: totalTimeout,
    );
  } finally {
    client.close();
  }
}

/// Pub-global update path: re-activate the package, forcing a clean
/// re-activation first when pub believes a NEWER spec than the running
/// binary.
Future<IntStringPair> _pubGlobalUpdate({
  required String currentVersion,
  required String latest,
  required Future<ProcessResult> Function(String, List<String>) runProcess,
}) async {
  _say('updating via dart pub global activate…');
  // A stale or half-written snapshot: pub believes a NEWER spec than the
  // running binary, so a plain activate no-ops (or chokes decoding the
  // old snapshot). Force a clean re-activation then.
  final listed = await runProcess('dart', ['pub', 'global', 'list']);
  final activeVersion = RegExp(
    r'flutter_agent_harness\s+(\d+\.\d+\.\d+)',
  ).firstMatch('${listed.stdout}${listed.stderr}')?.group(1);
  if (activeVersion != null &&
      compareVersions(activeVersion, currentVersion) > 0) {
    _say(
      'rebuilding the activated snapshot '
      '(spec $activeVersion, running $currentVersion)…',
    );
    final deactivate = await runProcess('dart', [
      'pub',
      'global',
      'deactivate',
      'flutter_agent_harness',
    ]);
    stdout.write(deactivate.stdout);
    stderr.write(deactivate.stderr);
  }
  final result = await runProcess('dart', [
    'pub',
    'global',
    'activate',
    'flutter_agent_harness',
  ]);
  stdout.write(result.stdout);
  stderr.write(result.stderr);
  if (result.exitCode == 0 &&
      compareVersions(latest, activeVersion ?? currentVersion) > 0) {
    _say(
      'note: pub.dev lags behind GitHub ($latest available as a binary) — '
      'curl -fsSL https://fa1.dev/install.sh | sh',
    );
  }
  final activated = RegExp(
    r'[Aa]ctivated flutter_agent_harness (\d+\.\d+\.\d+)',
  ).firstMatch('${result.stdout}${result.stderr}')?.group(1);
  return (result.exitCode, activated);
}

/// Binary update path: download the release archive for this platform,
/// verify its provenance, and swap in the new binary + dylibs. Falls back
/// to the macOS `.zip` asset when the archive is missing from the release.
Future<int> _binaryUpdate(
  http.Client client,
  Install install,
  String tag,
  String latest,
  Future<ProcessResult> Function(String, List<String>) runProcess,
  String pem, {
  Duration stallTimeout = kFaUpdateStallTimeout,
  Duration totalTimeout = kFaUpdateTotalTimeout,
}) async {
  final archive = _archiveName();
  if (archive == null) {
    _warn('no prebuilt archive for this platform — install via Dart instead');
    return 1;
  }
  final target = install.executable;
  final installDir = File(target).parent;
  final url = 'https://github.com/$_repo/releases/download/$tag/$archive';
  _say('downloading $archive…');
  final outcome = await downloadArchiveBody(
    client,
    Uri.parse(url),
    log: _say,
    stallTimeout: stallTimeout,
    totalTimeout: totalTimeout,
  );
  if (outcome.ok) {
    if (!await verifyReleaseProvenance(
      client: client,
      tag: tag,
      archiveName: archive,
      archiveBytes: outcome.bytes,
      pem: pem,
    )) {
      _warn('update aborted: release provenance check failed for $archive');
      return 1;
    }
    final swapCode = await _extractAndSwap(
      outcome.bytes,
      archive,
      target,
      installDir,
      latest,
      runProcess,
    );
    // A refused swap already printed its reason; the command still fails.
    return swapCode == _swapRefusedCode ? 1 : swapCode;
  }
  // Fallback: macOS release may only have the versioned .zip (the sandboxed
  // app bundle). Try the stable zip name and extract the binary from the app
  // bundle — but only for a real HTTP miss: a stalled/reset link would fail
  // the zip the same way.
  if (outcome.isHttpFailure && Platform.isMacOS) {
    final zipAsset = _zipAssetName();
    if (zipAsset != null) {
      _say('archive not found — trying $zipAsset…');
      return fallbackZipUpdate(
        client,
        tag,
        zipAsset,
        target,
        latest,
        runProcess,
        pem: pem,
        stallTimeout: stallTimeout,
        totalTimeout: totalTimeout,
      );
    }
  }
  if (outcome.isHttpFailure) {
    _warn('download failed (HTTP ${outcome.statusCode}): $url');
  } else {
    _warn('download failed (network): ${outcome.failureMessage}');
  }
  return 1;
}

/// The macOS zip assets by ABI (uploaded by build-macos.yml).
const _macZipAssets = {
  'macos_arm64': 'fa-macos-arm64-mac.zip',
  'macos_x64': 'fa-macos-x64-mac.zip',
};

/// The stable zip asset name for macOS. The caller reaches this only on
/// macOS; the const-table lookup keeps non-macOS runners cost-free
/// (gh-1713).
String? _zipAssetName() => _macZipAssets[Abi.current().toString()];

/// Extracts the `Fa.app/Contents/MacOS/Fa` binary bytes from a decoded
/// macOS `.zip` archive, or `null` if the entry is missing.
List<int>? _extractMacBinary(Archive archive) {
  for (final entry in archive) {
    if (entry.name.endsWith('Contents/MacOS/Fa') && entry.isFile) {
      return entry.content as List<int>;
    }
  }
  return null;
}

/// Replaces [target] with the file at [staging] (issue #2052).
///
/// The swap itself lives in `lib/src/cli/binary_swap.dart`: a bare
/// rename-aside + rename-in pair left the install with `fa.exe.old` and no
/// `fa.exe` whenever the second rename failed or the process died between
/// them, and nothing verified the result. The module validates the staged
/// file, rolls the parked binary back on failure and verifies the target.
Future<void> _atomicSwap(
  String staging,
  String target,
  Future<ProcessResult> Function(String, List<String>) runProcess,
) => swapBinary(staging: staging, target: target, runProcess: runProcess);

/// Extracts a tar.gz archive into [tmpDir] via the system `tar` command.
///
/// Returns `null` on success, or an error message string on failure.
Future<String?> _extractTarGz(
  List<int> archiveBytes,
  String archiveName,
  Directory tmpDir,
  Future<ProcessResult> Function(String, List<String>) runProcess,
) async {
  final archiveFile = File('${tmpDir.path}/bundle.tar.gz');
  await archiveFile.writeAsBytes(archiveBytes);
  final result = await runProcess('tar', [
    '-xzf',
    archiveFile.path,
    '-C',
    tmpDir.path,
  ]);
  return result.exitCode == 0 ? null : 'failed to extract $archiveName';
}

/// Extracts a zip archive into [tmpDir] in-process (no system command).
void _extractZip(List<int> archiveBytes, Directory tmpDir) {
  final archive = ZipDecoder().decodeBytes(archiveBytes);
  for (final entry in archive) {
    if (!entry.isFile) continue;
    final parts = entry.name.split('/');
    final dest = File('${tmpDir.path}/${parts.join('/')}');
    dest.parent.createSync(recursive: true);
    dest.writeAsBytesSync(entry.content as List<int>);
  }
}

/// Extracts a tar.gz or zip archive into [tmpDir].
///
/// Returns `null` on success, or an error message string on failure.
Future<String?> extractArchive(
  List<int> archiveBytes,
  String archiveName,
  Directory tmpDir,
  Future<ProcessResult> Function(String, List<String>) runProcess,
) async {
  if (archiveName.endsWith('.tar.gz')) {
    return _extractTarGz(archiveBytes, archiveName, tmpDir, runProcess);
  }
  if (archiveName.endsWith('.zip')) {
    _extractZip(archiveBytes, tmpDir);
    return null;
  }
  return 'unknown archive format: $archiveName';
}

/// Copies the `bundle/lib/` shared libraries to `<installDir>/../lib` — the
/// directory the AOT binary's native-assets resolver reads
/// (`<exe_dir>/../lib`; the `dart build cli` bundle layout is
/// `bin/<exe>` + `lib/<dylibs>`). Installing beside the binary instead
/// (`<installDir>/lib`) breaks SQLite loads on flat installs (gh-1574).
///
/// Public so the self-management unit tests can pin the layout.
Future<void> copyBundleLibs(Directory bundleDir, Directory installDir) async {
  final srcLib = Directory('${bundleDir.path}/lib');
  if (!srcLib.existsSync()) return;
  final libDir = Directory('${installDir.parent.path}/lib');
  libDir.createSync(recursive: true);
  await for (final entity in srcLib.list()) {
    if (entity is File) {
      await entity.copy('${libDir.path}/${entity.uri.pathSegments.last}');
    }
  }
}

/// Extracts the downloaded archive and swaps the binary + dylibs in place.
///
/// The archive contains a `bundle/` directory with `bin/fa[.exe]` and
/// `lib/*.dylib|.so|.dll`. We extract to a temp dir, copy the binary over
/// the target, and copy the lib files next to it.
/// Exit code for "the swap refused the archive" — distinct from a download
/// failure so the autonomous path can name it (issue #2052 review).
const int _swapRefusedCode = 2;

Future<int> _extractAndSwap(
  List<int> archiveBytes,
  String archiveName,
  String target,
  Directory installDir,
  String latest,
  Future<ProcessResult> Function(String, List<String>) runProcess,
) async {
  final tmpDir = Directory.systemTemp.createTempSync('fa-update');
  try {
    final extractError = await extractArchive(
      archiveBytes,
      archiveName,
      tmpDir,
      runProcess,
    );
    if (extractError != null) {
      _warn(extractError);
      return 1;
    }
    final bundleDir = Directory('${tmpDir.path}/bundle');
    if (!bundleDir.existsSync()) {
      _warn('archive did not contain a bundle/ directory');
      return 1;
    }
    final exeName = Platform.isWindows ? 'fa.exe' : 'fa';
    final srcExe = File('${bundleDir.path}/bin/$exeName');
    if (!srcExe.existsSync()) {
      _warn('archive did not contain bundle/bin/$exeName');
      return 1;
    }
    final staging = '$target.new';
    await File(staging).writeAsBytes(srcExe.readAsBytesSync());
    // issue #2052 review: a refused swap (missing staged binary, locked side
    // copy, unrepairable install) is not a crash and not a download failure -
    // print the named reason and hand the caller a distinct code.
    try {
      await _atomicSwap(staging, target, runProcess);
    } on StateError catch (error) {
      _warn(error.message);
      return _swapRefusedCode;
    }
    await copyBundleLibs(bundleDir, installDir);
    // gh-2040: the native fa-clip pasteboard helper rides the bundle —
    // keep it beside the swapped binary so image paste survives updates
    // (the reader resolves it relative to the fa executable, never PATH).
    await copyBundleClipboardHelper(bundleDir, installDir, runProcess);
    // Copy version.txt so the new binary reports its version correctly.
    final srcVersion = File('${bundleDir.path}/version.txt');
    if (srcVersion.existsSync()) {
      await File(
        '${installDir.path}/version.txt',
      ).writeAsBytes(srcVersion.readAsBytesSync());
    }
    await restartConnectorAfterBinarySwap(target, runProcess);
    _say('updated to $latest — restart fa to use it.');
    return 0;
  } finally {
    await tmpDir.delete(recursive: true);
  }
}

/// Copies the bundle's `bin/fa-clip` pasteboard helper (gh-2040) beside the
/// installed binary: the macOS image reader resolves `fa-clip` relative to
/// the fa executable, so the helper must live where the binary lives.
///
/// Public so the self-management unit tests can pin it, like
/// [copyBundleLibs]. A bundle without the helper is a no-op — the reader
/// degrades to the named pasteboard-unavailable path when the helper is
/// missing (gh-2040 AC5), never blocking paste.
Future<void> copyBundleClipboardHelper(
  Directory bundleDir,
  Directory installDir, [
  Future<ProcessResult> Function(String, List<String>)? runProcess,
]) async {
  if (Platform.isWindows) return; // macOS-only helper
  final src = File('${bundleDir.path}/bin/fa-clip');
  if (!src.existsSync()) return;
  final helperTarget = File('${installDir.path}/fa-clip');
  await helperTarget.writeAsBytes(src.readAsBytesSync());
  if (runProcess != null) {
    try {
      await runProcess('chmod', ['+x', helperTarget.path]);
    } on Object {
      // Best-effort — a non-executable helper is the AC5 degradation
      // shape (named diagnostic), never a blocked update.
    }
  }
}

/// Downloads the [zipAsset] (a `.zip` containing `Fa.app`), extracts the
/// binary from `Fa.app/Contents/MacOS/Fa`, and swaps it in.
///
/// Public only so the self-management unit tests can exercise the macOS
/// zip fallback path on non-macOS hosts; not intended for external callers.
Future<int> fallbackZipUpdate(
  http.Client client,
  String tag,
  String zipAsset,
  String target,
  String latest,
  Future<ProcessResult> Function(String, List<String>) runProcess, {
  String pem = kFaReleaseSigningPem,
  Duration stallTimeout = kFaUpdateStallTimeout,
  Duration totalTimeout = kFaUpdateTotalTimeout,
}) async {
  final zipUrl = 'https://github.com/$_repo/releases/download/$tag/$zipAsset';
  final outcome = await downloadArchiveBody(
    client,
    Uri.parse(zipUrl),
    log: _say,
    stallTimeout: stallTimeout,
    totalTimeout: totalTimeout,
  );
  if (!outcome.ok) {
    if (outcome.isHttpFailure) {
      _warn('download failed (HTTP ${outcome.statusCode}): $zipUrl');
    } else {
      _warn('download failed (network): ${outcome.failureMessage}');
    }
    return 1;
  }
  _say('extracting $zipAsset…');
  if (!await verifyReleaseProvenance(
    client: client,
    tag: tag,
    archiveName: zipAsset,
    archiveBytes: outcome.bytes,
    pem: pem,
  )) {
    _warn('update aborted: release provenance check failed for $zipAsset');
    return 1;
  }
  final archive = ZipDecoder().decodeBytes(outcome.bytes.toList());
  final data = _extractMacBinary(archive);
  if (data == null) {
    _warn('could not find Fa binary inside $zipAsset');
    return 1;
  }
  final staging = '$target.new';
  await File(staging).writeAsBytes(data);
  try {
    await _atomicSwap(staging, target, runProcess);
  } on StateError catch (error) {
    _warn(error.message);
    return _swapRefusedCode;
  }
  await restartConnectorAfterBinarySwap(target, runProcess);
  _say('updated to $latest — restart fa to use it.');
  return 0;
}

/// The successor argv for a restart ([applyUpdate]'s `launchArgs` input):
/// the ORIGINAL argv with `--session <sessionId>` appended when the id is
/// known and the argv does not already carry one — a live session must
/// survive the restart (issue #1377: same terminal, same session).
List<String> successorArgs(List<String> args, String? sessionId) {
  final carriesSession = args.any(
    (arg) => arg == '--session' || arg.startsWith('--session='),
  );
  if (sessionId == null || carriesSession) return args;
  return [...args, '--session', sessionId];
}

/// The default convergence-guard state file (`~/.fah/update-state.json`);
/// null when the host has no home directory (guard disabled, disclosed).
String? _convergenceStatePath() {
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  if (home.isEmpty) return null;
  return '$home/.fah/update-state.json';
}

/// Reads the convergence-guard state: the tag the updater last attempted
/// and how many times. Null when absent/corrupt (a fresh attempt is then
/// allowed — the guard caps REPEAT attempts, not first ones).
TagAttempts? _readConvergence(String? statePath) {
  if (statePath == null) return null;
  try {
    final doc = jsonDecode(File(statePath).readAsStringSync());
    final tag = doc is Map<String, dynamic> ? doc['tag'] : null;
    if (tag is String && tag.isNotEmpty) {
      return (tag: tag, attempts: (doc['attempts'] as int?) ?? 0);
    }
  } catch (_) {
    // Corrupt/missing state: the guard opens (a first attempt is honest).
  }
  return null;
}

/// Records an attempt to reach [tag] in the convergence-guard state.
void _writeConvergence(String? statePath, String tag) {
  if (statePath == null) return;
  try {
    final previous = _readConvergence(statePath);
    final attempts = previous != null && previous.tag == tag
        ? previous.attempts + 1
        : 1;
    final file = File(statePath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(jsonEncode({'tag': tag, 'attempts': attempts}));
  } catch (_) {
    // The guard must never break the update it guards.
  }
}

/// Clears the convergence-guard state: a boot that finds itself up to
/// date closes the loop, so a FUTURE release gets its attempts back.
void _clearConvergence(String? statePath) {
  if (statePath == null) return;
  try {
    File(statePath).deleteSync();
  } catch (_) {
    // Nothing to clear; the guard must never break the boot.
  }
}

/// The result of [applyUpdate], the autonomous update path
/// (`auto_update: on` at boot, `/update` in a session).
enum ApplyUpdateOutcome {
  applied,
  upToDate,
  refusedDevRun,
  provenanceFailed,
  downloadFailed,

  /// The archive arrived and verified, but swapping it in was REFUSED by the
  /// swap module (missing/empty staged binary, locked side copy, an install
  /// that cannot be repaired). Distinct from [downloadFailed]: reporting it as
  /// a download failure hid the actionable reason (issue #2052 review).
  swapFailed,
  unsupportedPlatform,
  restartFailed,
  convergenceGuard,
}

/// Updates fa autonomously: fetch the latest tag, download and VERIFY the
/// release archive, swap it in, and spawn the successor with [launchArgs]
/// (the ORIGINAL argv, so the session resumes through the new process).
/// Never throws; every failure is an outcome and the current binary keeps
/// running. A restart failure leaves the new binary in place, with
/// `<target>.bak` for manual rollback.
///
/// [detectInstall], [newClient], [runProcess], [spawn], [pem],
/// [settleDelay], and [logLine] are test seams; the defaults are the real
/// platform behavior.
Future<ApplyUpdateOutcome> applyUpdate({
  required String currentVersion,
  required List<String> launchArgs,
  Install Function()? detectInstall,
  http.Client Function()? newClient,
  Future<ProcessResult> Function(String, List<String>)? runProcess,
  Future<bool> Function(String, List<String>)? spawn,
  String pem = kFaReleaseSigningPem,
  Duration settleDelay = const Duration(seconds: 2),
  void Function(String message)? logLine,
  String? statePath,
  Duration networkTimeout = kFaUpdateNetworkTimeout,
  Duration stallTimeout = kFaUpdateStallTimeout,
  Duration totalTimeout = kFaUpdateTotalTimeout,
}) async {
  final install = (detectInstall ?? _detectInstall)();
  if (install.kind == InstallKind.devRun) {
    return ApplyUpdateOutcome.refusedDevRun;
  }
  final log = logLine ?? logUpdateLine;
  final state = statePath ?? _convergenceStatePath();
  final client = (newClient ?? http.Client.new)();
  try {
    final target = await _resolveUpdateTarget(
      client: client,
      currentVersion: currentVersion,
      state: state,
      log: log,
      networkTimeout: networkTimeout,
    );
    final stop = target.stop;
    if (stop != null) return stop;
    final tag = target.tag!;
    final latest = target.latest!;

    if (install.kind == InstallKind.pubGlobal) {
      return await _applyPubGlobalUpdate(
        install: install,
        currentVersion: currentVersion,
        latest: latest,
        launchArgs: launchArgs,
        runProcess: runProcess ?? Process.run,
        spawn: spawn,
        settleDelay: settleDelay,
        log: log,
      );
    }

    final archive = _archiveName();
    if (archive == null) {
      // Unspawned, unprompted and UNPRINTED otherwise: say why nothing
      // happened (unknown linux arch, freebsd, …) instead of a silent
      // no-op.
      _warn(
        'no prebuilt fa archive for this platform — install via '
        '`dart pub global activate flutter_agent_harness` instead',
      );
      return ApplyUpdateOutcome.unsupportedPlatform;
    }
    final download = await _downloadVerifiedArchive(
      client: client,
      tag: tag,
      archive: archive,
      pem: pem,
      log: log,
      networkTimeout: networkTimeout,
      stallTimeout: stallTimeout,
      totalTimeout: totalTimeout,
    );
    final failed = download.stop;
    if (failed != null) return failed;
    return await _swapAndRestartArchive(
      bytes: download.bytes,
      archive: archive,
      install: install,
      currentVersion: currentVersion,
      latest: latest,
      launchArgs: launchArgs,
      runProcess: runProcess ?? Process.run,
      spawn: spawn,
      settleDelay: settleDelay,
      log: log,
    );
  } on StateError catch (error) {
    // A refused swap (issue #2052): name it, never report it as a download
    // failure — the reason is actionable and the binary is untouched.
    log('update aborted: ${error.message}');
    return ApplyUpdateOutcome.swapFailed;
  } catch (_) {
    // The update must never crash the boot: any surprise (socket reset,
    // file error) is just a failed update.
    return ApplyUpdateOutcome.downloadFailed;
  } finally {
    client.close();
  }
}

/// One resolved update candidate: [stop] non-null ends the update with
/// that outcome; otherwise [tag]/[latest] name the release to apply.
typedef _ResolvedUpdate = ({
  ApplyUpdateOutcome? stop,
  String? tag,
  String? latest,
});

/// Fetches the latest tag and resolves it against the current version and
/// the convergence ledger (issue #1377): up to date closes the loop (the
/// attempts ledger clears), a twice-attempted tag pauses the respawn, a
/// fresh tag arms the ledger and proceeds.
Future<_ResolvedUpdate> _resolveUpdateTarget({
  required http.Client client,
  required String currentVersion,
  required String? state,
  required void Function(String message) log,
  required Duration networkTimeout,
}) async {
  final tag = await fetchLatestTag(
    client: client,
  ).timeout(networkTimeout, onTimeout: () => null);
  if (tag == null) {
    return (stop: ApplyUpdateOutcome.downloadFailed, tag: null, latest: null);
  }
  final latest = tag.replaceFirst('v', '');
  if (compareVersions(latest, currentVersion) <= 0) {
    // Up to date: the loop is closed — a future release gets its
    // attempts back.
    _clearConvergence(state);
    return (stop: ApplyUpdateOutcome.upToDate, tag: null, latest: null);
  }

  // Convergence guard (issue #1377): auto_update:on + a channel that
  // lags (pub.dev propagation, stale release assets) must not respawn
  // forever. Two attempts per target tag; the state clears as soon as
  // a boot reports up to date.
  final convergence = _readConvergence(state);
  if (convergence != null &&
      convergence.tag == tag &&
      convergence.attempts >= 2) {
    log(
      'fa update paused: v$latest attempted ${convergence.attempts}× '
      'and still not resolving — not respawning again',
    );
    return (stop: ApplyUpdateOutcome.convergenceGuard, tag: null, latest: null);
  }
  _writeConvergence(state, tag);
  return (stop: null, tag: tag, latest: latest);
}

/// The pub-global arm (issue #1377 review r4): run the update, verify the
/// ACTIVATED version actually advanced — pub exit 0 without an advance is
/// propagation lag, and respawning would reboot the SAME binary — then
/// restart through the shared successor spawn.
Future<ApplyUpdateOutcome> _applyPubGlobalUpdate({
  required Install install,
  required String currentVersion,
  required String latest,
  required List<String> launchArgs,
  required Future<ProcessResult> Function(String, List<String>) runProcess,
  required Future<bool> Function(String, List<String>)? spawn,
  required Duration settleDelay,
  required void Function(String message) log,
}) async {
  final pub = await _pubGlobalUpdate(
    currentVersion: currentVersion,
    latest: latest,
    runProcess: runProcess,
  );
  final (pubExitCode, activated) = pub;
  if (pubExitCode != 0) return ApplyUpdateOutcome.downloadFailed;
  if (activated != null && compareVersions(activated, currentVersion) > 0) {
    log('fa update applied: v$currentVersion -> v$activated');
  } else {
    log(
      'fa update: pub resolved v${activated ?? currentVersion} '
      '(release v$latest not on pub.dev yet)',
    );
    return ApplyUpdateOutcome.convergenceGuard;
  }
  await restartConnectorAfterBinarySwap(_whichFa() ?? 'fa', runProcess);
  final restarted = await _restartAfterUpdate(
    install,
    launchArgs,
    spawn: spawn,
    settleDelay: settleDelay,
    logLine: log,
  );
  return restarted
      ? ApplyUpdateOutcome.applied
      : ApplyUpdateOutcome.restartFailed;
}

/// Downloads the prebuilt archive and verifies its provenance before any
/// byte is trusted (issue #1377 round 7): a non-200 is a download
/// failure, a failed signature check is a provenance failure. The body
/// itself runs under the gh-2043 stall/progress/resume bounds.
Future<StopBytes> _downloadVerifiedArchive({
  required http.Client client,
  required String tag,
  required String archive,
  required String pem,
  required void Function(String message) log,
  required Duration networkTimeout,
  required Duration stallTimeout,
  required Duration totalTimeout,
}) async {
  final url = 'https://github.com/$_repo/releases/download/$tag/$archive';
  final outcome = await downloadArchiveBody(
    client,
    Uri.parse(url),
    // The same seam every other message on this path uses (review r3):
    // the boot hook logs the body phase to fa.log, the /update slash
    // command renders it in-session — never raw stdout.
    log: log,
    stallTimeout: stallTimeout,
    totalTimeout: totalTimeout,
    headersTimeout: networkTimeout,
  );
  if (!outcome.ok) {
    return (stop: ApplyUpdateOutcome.downloadFailed, bytes: const <int>[]);
  }
  if (!await verifyReleaseProvenance(
    client: client,
    tag: tag,
    archiveName: archive,
    archiveBytes: outcome.bytes,
    pem: pem,
  )) {
    return (stop: ApplyUpdateOutcome.provenanceFailed, bytes: const <int>[]);
  }
  return (stop: null, bytes: outcome.bytes);
}

/// Extracts and swaps in the verified archive, then restarts onto it (the
/// prebuilt-binary arm). A failed swap is a download outcome; the locked
/// Windows exe cannot relaunch in-process (the swap already printed the
/// restart hint).
Future<ApplyUpdateOutcome> _swapAndRestartArchive({
  required List<int> bytes,
  required String archive,
  required Install install,
  required String currentVersion,
  required String latest,
  required List<String> launchArgs,
  required Future<ProcessResult> Function(String, List<String>) runProcess,
  required Future<bool> Function(String, List<String>)? spawn,
  required Duration settleDelay,
  required void Function(String message) log,
}) async {
  final swapCode = await _extractAndSwap(
    bytes,
    archive,
    install.executable,
    File(install.executable).parent,
    latest,
    runProcess,
  );
  if (swapCode == _swapRefusedCode) return ApplyUpdateOutcome.swapFailed;
  if (swapCode != 0) return ApplyUpdateOutcome.downloadFailed;
  log('fa update applied: v$currentVersion -> v$latest');
  if (Platform.isWindows) {
    return ApplyUpdateOutcome.unsupportedPlatform;
  }
  final restarted = await _restartAfterUpdate(
    install,
    launchArgs,
    spawn: spawn,
    settleDelay: settleDelay,
    logLine: log,
  );
  return restarted
      ? ApplyUpdateOutcome.applied
      : ApplyUpdateOutcome.restartFailed;
}

/// Restarts fa after a successful update: the injected [spawn] seam for
/// binary installs, [spawnSuccessor] (which detects the install kind)
/// otherwise. A false result is logged and warned about exactly once —
/// the new binary stays installed.
Future<bool> _restartAfterUpdate(
  Install install,
  List<String> launchArgs, {
  Future<bool> Function(String, List<String>)? spawn,
  required Duration settleDelay,
  required void Function(String) logLine,
}) async {
  var restarted = false;
  if (spawn != null) {
    // Test seam: the injected spawner covers BOTH install kinds. The exe
    // follows the same rule the real path uses — the swapped AOT binary
    // for release installs, the `fa` PATH shim for pub-global ones.
    final exe = install.kind == InstallKind.binary
        ? Platform.resolvedExecutable
        : (_whichFa() ?? 'fa');
    restarted = await spawn(exe, launchArgs);
  } else {
    restarted = await spawnSuccessor(
      launchArgs: launchArgs,
      settleDelay: settleDelay,
    );
  }
  if (restarted) return true;
  logLine('fa update restart failed');
  _warn('installed the new fa but the restart failed — start fa manually.');
  return false;
}

/// Starts [exe] with [args]: the successor owns the terminal (stdio
/// inherited) and outlives this process — the spawn-successor-then-exit
/// restart contract (Dart has no exec-replace).
Future<Process> _startSuccessor(String exe, List<String> args) {
  return Process.start(exe, args, mode: ProcessStartMode.detachedWithStdio);
}

/// Spawns the freshly installed fa over this one. [launchArgs] is the
/// ORIGINAL argv, so the successor resumes the same session (the session
/// flag rides along). Binary installs exec the swapped binary directly;
/// pub-global installs exec the `fa` shim from PATH, which now points at
/// the re-activated snapshot (a plain `'fa'` when PATH has no shim). After
/// [settleDelay], a successor that already exited non-zero counts as a
/// failed restart; anything still running counts as started.
Future<bool> spawnSuccessor({
  required List<String> launchArgs,
  Future<Process> Function(String, List<String>)? spawn,
  Duration settleDelay = const Duration(seconds: 2),
}) async {
  final exe = _detectInstall().kind == InstallKind.binary
      ? Platform.resolvedExecutable
      : (_whichFa() ?? 'fa');
  try {
    final process = await (spawn ?? _startSuccessor)(exe, launchArgs);
    await Future<void>.delayed(settleDelay);
    final exitCode = await process.exitCode
        .then<int?>((code) => code)
        .timeout(Duration.zero, onTimeout: () => null);
    return exitCode == null || exitCode == 0;
  } catch (_) {
    return false; // Nothing was spawned.
  }
}

/// Locates the `fa` launcher on PATH (the pub-global shim), or null.
String? _whichFa() {
  final path = Platform.environment['PATH'] ?? '';
  for (final rawEntry in path.split(Platform.isWindows ? ';' : ':')) {
    final entry = rawEntry.trim();
    if (entry.isEmpty) continue;
    final candidate = File('$entry/fa${Platform.isWindows ? '.exe' : ''}');
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

/// Appends `<ISO timestamp> <message>` to `~/.fah/logs/fa.log`, creating
/// `~/.fah/logs` on the way — the same file and line format the CLI's
/// diagnostic log uses. Never throws: the log must not break the CLI.
void logUpdateLine(String message, {String? home}) {
  try {
    final root =
        home ??
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'];
    if (root == null || root.isEmpty) return;
    final dir = Directory('$root/.fah/logs')..createSync(recursive: true);
    File('${dir.path}/fa.log').writeAsStringSync(
      '${DateTime.now().toIso8601String()} $message\n',
      mode: FileMode.append,
    );
  } catch (_) {
    // Diagnostics must never break the CLI.
  }
}

/// Whether a terminal answer is an affirmative `y`/`yes` (any casing,
/// surrounding whitespace ignored); null/anything else is a NO.
bool isYesAnswer(String? answer) {
  final normalized = answer?.trim().toLowerCase();
  return normalized == 'y' || normalized == 'yes';
}

/// Reads a y/N answer from the terminal; non-interactive input defaults to
/// NO (safe for pipes/CI).
Future<bool> _confirm(String question) async {
  if (!stdin.hasTerminal) {
    _warn('$question — cannot ask without a terminal; aborted (safe).');
    return false;
  }
  stdout.write('$question [y/N] ');
  return isYesAnswer(stdin.readLineSync(encoding: utf8));
}

/// `fa uninstall`: confirmation, PATH cleanup, binary removal, and an
/// optional second confirmation for the `~/.fah` data directory.
///
/// [detectInstall], [confirm], [runProcess], and [environment] are test
/// seams; the defaults are the real platform behavior.
Future<int> runSelfUninstall({
  Install Function() detectInstall = _detectInstall,
  Future<bool> Function(String) confirm = _confirm,
  Future<ProcessResult> Function(String, List<String>) runProcess = Process.run,
  Map<String, String>? environment,
}) async {
  final install = detectInstall();
  if (install.kind == InstallKind.devRun) {
    _warn('fa uninstall works for installed binaries, not source runs.');
    return 1;
  }

  if (!await confirm('Uninstall fa (binary + PATH entry)?')) {
    _say('aborted.');
    return 1;
  }

  if (install.kind == InstallKind.pubGlobal) {
    await _pubGlobalDeactivate(runProcess);
  } else {
    _removeBinaryInstall(install);
  }

  await _maybeRemoveDataDir(confirm, environment);
  _say('fa uninstalled.');
  return 0;
}

/// Pub-global uninstall path: deactivate the activated package.
Future<void> _pubGlobalDeactivate(
  Future<ProcessResult> Function(String, List<String>) runProcess,
) async {
  _say('deactivating via dart pub global…');
  final result = await runProcess('dart', [
    'pub',
    'global',
    'deactivate',
    'flutter_agent_harness',
  ]);
  stdout.write(result.stdout);
  stderr.write(result.stderr);
}

/// Binary uninstall path: the Windows user-PATH entry, the executable,
/// and — on Windows — the whole `%LOCALAPPDATA%\Fa` directory.
void _removeBinaryInstall(Install install) {
  final exe = File(install.executable);
  final windowsRoot = _windowsInstallRoot(install);
  if (Platform.isWindows) {
    _removeFromUserPath(File(install.executable).parent.path);
  }
  if (exe.existsSync()) exe.deleteSync();
  if (windowsRoot != null && windowsRoot.existsSync()) {
    windowsRoot.deleteSync(recursive: true);
  }
  _say('removed ${install.executable}');
}

/// The install root to remove on Windows: the release layout is
/// `%LOCALAPPDATA%\Fa\bin\fa.exe`, so the whole Fa directory (the
/// executable's grandparent) is ours; null elsewhere, where just the
/// binary file is.
Directory? _windowsInstallRoot(Install install) {
  return Platform.isWindows ? File(install.executable).parent.parent : null;
}

/// Offers to delete the `~/.fah` data directory (a second confirmation);
/// kept silently when declined or absent.
Future<void> _maybeRemoveDataDir(
  Future<bool> Function(String) confirm,
  Map<String, String>? environment,
) async {
  final env = environment ?? Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'];
  if (home != null && home.isNotEmpty) {
    final dataDir = Directory('$home/.fah');
    if (dataDir.existsSync() &&
        await confirm('Also delete $home/.fah (sessions, config, logs)?')) {
      dataDir.deleteSync(recursive: true);
      _say('removed ${dataDir.path}');
    } else if (dataDir.existsSync()) {
      _say('kept ${dataDir.path} (sessions and config preserved).');
    }
  }
}

/// Removes [binDir] from the Windows user PATH (registry), mirroring how
/// install.ps1 added it.
void _removeFromUserPath(String binDir) {
  final script =
      '\$p = [Environment]::GetEnvironmentVariable("Path", "User"); '
      '\$parts = \$p -split ";" | Where-Object { \$_ -and ' // crap:ignore: literal $ for PowerShell variables — intentional escaping, not Dart interpolation
      '(\$_.TrimEnd("\\") -ne "$binDir".TrimEnd("\\")) }; '
      '[Environment]::SetEnvironmentVariable(' // crap:ignore: same PowerShell literal-$ script (see above)
      '"Path", (\$parts -join ";"), "User")';
  try {
    Process.runSync('powershell', ['-NoProfile', '-Command', script]);
  } on ProcessException catch (error) {
    _warn('could not update the user PATH: $error');
  }
}
