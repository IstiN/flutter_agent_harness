// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Bounded, text-only curl/wget GET execution over an injectable host relay.
///
/// This library deliberately contains no direct-target transport. Browser
/// shells install a relay (or [UnavailableWebShellHttpRelay]); native/stock
/// shells keep using the existing `package:http` curl builtin instead.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

typedef ValueConsumed = ({String value, int consumed});

const int webShellMaxBodyBytes = 1024 * 1024;
const int webShellMaxRedirects = 5;
const Duration webShellMaxTimeout = Duration(seconds: 120);

/// One completely validated basic-GET command. There is intentionally no
/// method/body/auth/cookie field: every relayable invocation is a GET.
final class ParsedWebShellGet {
  const ParsedWebShellGet._({
    required this.program,
    required this.url,
    required this.headers,
    required this.outputFile,
    required this.silent,
    required this.followRedirects,
    required this.timeout,
    required this.writeOut,
    required this.fail,
  });

  /// Parses curl's bounded GET surface at the existing parsed-argv seam.
  static ParsedWebShellGet curl(List<String> args, {String cwd = '/'}) {
    final parsed = _CurlGetArgs();
    for (var i = 0; i < args.length; i++) {
      i = parsed.consume(args, i);
    }
    return parsed.build(cwd);
  }

  /// Parses wget's bounded GET surface. Redirects are on by default.
  static ParsedWebShellGet wget(List<String> args, {String cwd = '/'}) {
    final parsed = _WgetGetArgs();
    for (var i = 0; i < args.length; i++) {
      i = parsed.consume(args, i);
    }
    return parsed.build(cwd);
  }

  final String program;
  final Uri url;
  final Map<String, String> headers;
  final String? outputFile;
  final bool silent;
  final bool followRedirects;
  final Duration? timeout;
  final String? writeOut;
  final bool fail;
}

/// Shared positional-argument handling for the curl/wget argv builders.
mixin _WebShellGetPositional {
  String? rawUrl;
  var positionalOnly = false;

  void _consumePositional(String arg, String program) {
    if (rawUrl != null) {
      throw WebShellGetException(program, 2, 'exactly one URL is supported');
    }
    rawUrl = arg;
  }
}

/// Mutable curl argv accumulator; one [consume] call per argv element.
final class _CurlGetArgs with _WebShellGetPositional {
  var silent = false;
  var follow = false;
  var fail = false;
  String? output;
  String? writeOut;
  Duration? timeout;
  final headers = <String, String>{};

  /// Consumes args[i] (and any option value); returns the new index.
  int consume(List<String> args, int i) {
    final arg = args[i];
    if (!positionalOnly) {
      if (_consumeSimpleFlag(arg)) return i;
      final consumed = _consumeOption(args, i);
      if (consumed != null) return consumed;
      if (arg.startsWith('-') && arg != '-') {
        throw WebShellGetException('curl', 2, 'unsupported option: $arg');
      }
    }
    _consumePositional(arg, 'curl');
    return i;
  }

  bool _consumeSimpleFlag(String arg) {
    if (_consumeNamedFlag(arg)) return true;
    return _consumeCombinedFlags(arg);
  }

  bool _consumeNamedFlag(String arg) {
    switch (arg) {
      case '--':
        positionalOnly = true;
        return true;
      case '-s':
      case '--silent':
        silent = true;
        return true;
      case '-L':
      case '--location':
        follow = true;
        return true;
      case '-f':
      case '--fail':
        fail = true;
        return true;
      case '-S':
        // curl's show-error only changes progress output. This bounded shell
        // has no progress meter and always surfaces transport errors.
        return true;
    }
    return false;
  }

  bool _consumeCombinedFlags(String arg) {
    if (arg.length <= 2 || !arg.startsWith('-') || arg.startsWith('--')) {
      return false;
    }
    final flags = arg.substring(1);
    final supported = flags
        .split('')
        .every(
          (flag) => flag == 's' || flag == 'S' || flag == 'L' || flag == 'f',
        );
    if (!supported) return false;
    silent = silent || flags.contains('s');
    follow = follow || flags.contains('L');
    fail = fail || flags.contains('f');
    return true;
  }

  int? _consumeOption(List<String> args, int i) {
    final arg = args[i];
    if (_optionMatches(arg, '-A', '--user-agent')) {
      final option = _optionValue(args, i, 'curl', '-A', '--user-agent');
      _setHeader(headers, 'User-Agent', option.value, 'curl');
      return i + option.consumed;
    }
    if (_optionMatches(arg, '-H', '--header')) {
      final option = _optionValue(args, i, 'curl', '-H', '--header');
      _parseHeader(headers, option.value, 'curl');
      return i + option.consumed;
    }
    if (_optionMatches(arg, null, '--max-time')) {
      final option = _optionValue(args, i, 'curl', null, '--max-time');
      timeout = _parseTimeout(option.value, 'curl');
      return i + option.consumed;
    }
    if (_optionMatches(arg, '-w', '--write-out')) {
      final option = _optionValue(args, i, 'curl', '-w', '--write-out');
      _validateWriteOut(option.value, 'curl');
      writeOut = option.value;
      return i + option.consumed;
    }
    if (_optionMatches(arg, '-o', '--output')) {
      final option = _optionValue(args, i, 'curl', '-o', '--output');
      output = option.value;
      return i + option.consumed;
    }
    return null;
  }

  ParsedWebShellGet build(String cwd) {
    final raw = rawUrl;
    if (raw == null) {
      throw const WebShellGetException('curl', 2, 'no URL specified');
    }
    final url = _parseUrl(raw, 'curl');
    final out = output;
    if (out != null) _validateOutputPath(out, cwd, 'curl');
    return ParsedWebShellGet._(
      program: 'curl',
      url: url,
      headers: Map.unmodifiable(headers),
      outputFile: output,
      silent: silent,
      followRedirects: follow,
      timeout: timeout,
      writeOut: writeOut,
      fail: fail,
    );
  }
}

/// Mutable wget argv accumulator; one [consume] call per argv element.
final class _WgetGetArgs with _WebShellGetPositional {
  var silent = false;
  String? output;
  Duration? timeout;
  final headers = <String, String>{};

  /// Consumes args[i] (and any option value); returns the new index.
  int consume(List<String> args, int i) {
    final arg = args[i];
    if (!positionalOnly) {
      if (_consumeSimpleFlag(arg)) return i;
      final consumed = _consumeOption(args, i);
      if (consumed != null) return consumed;
      if (arg.startsWith('-') && arg != '-') {
        throw WebShellGetException('wget', 2, 'unsupported option: $arg');
      }
    }
    _consumePositional(arg, 'wget');
    return i;
  }

  bool _consumeSimpleFlag(String arg) {
    switch (arg) {
      case '--':
        positionalOnly = true;
        return true;
      case '-q':
      case '--quiet':
        silent = true;
        return true;
    }
    return false;
  }

  int? _consumeOption(List<String> args, int i) {
    final arg = args[i];
    if (_optionMatches(arg, '-O', '--output-document')) {
      final option = _optionValue(args, i, 'wget', '-O', '--output-document');
      output = option.value;
      return i + option.consumed;
    }
    if (_optionMatches(arg, null, '--header')) {
      final option = _optionValue(args, i, 'wget', null, '--header');
      _parseHeader(headers, option.value, 'wget');
      return i + option.consumed;
    }
    if (_optionMatches(arg, null, '--user-agent')) {
      final option = _optionValue(args, i, 'wget', null, '--user-agent');
      _setHeader(headers, 'User-Agent', option.value, 'wget');
      return i + option.consumed;
    }
    if (_optionMatches(arg, null, '--timeout')) {
      final option = _optionValue(args, i, 'wget', null, '--timeout');
      timeout = _parseTimeout(option.value, 'wget');
      return i + option.consumed;
    }
    return null;
  }

  ParsedWebShellGet build(String cwd) {
    final raw = rawUrl;
    if (raw == null) {
      throw const WebShellGetException('wget', 2, 'no URL specified');
    }
    final url = _parseUrl(raw, 'wget');
    final out = output;
    if (out != null && out != '-') {
      _validateOutputPath(out, cwd, 'wget');
    }
    return ParsedWebShellGet._(
      program: 'wget',
      url: url,
      headers: Map.unmodifiable(headers),
      outputFile: output,
      silent: silent,
      followRedirects: true,
      timeout: timeout,
      writeOut: null,
      fail: false,
    );
  }
}

/// A usage/validation failure raised before either transport is called.
final class WebShellGetException implements Exception {
  const WebShellGetException(this.program, this.exitCode, this.message);

  final String program;
  final int exitCode;
  final String message;

  @override
  String toString() => message;
}

/// The only request shape a web-shell relay can send.
final class WebShellHttpRequest {
  const WebShellHttpRequest({
    required this.url,
    required this.headers,
    required this.timeout,
    this.maxBytes = webShellMaxBodyBytes,
  });

  final Uri url;
  final Map<String, String> headers;
  final Duration timeout;
  final int maxBytes;
}

/// A validated single-origin-hop response view shared by curl and wget.
final class WebShellHttpResponse {
  const WebShellHttpResponse({
    required this.status,
    required this.finalUrl,
    required this.redirects,
    required this.contentType,
    required this.headers,
    required this.body,
    required this.truncated,
    required this.bodyBytes,
  });

  final int status;
  final Uri finalUrl;
  final int redirects;
  final String contentType;
  final Map<String, String> headers;
  final String body;
  final bool truncated;
  final int bodyBytes;

  WebShellHttpResponse copyWith({Uri? finalUrl}) => WebShellHttpResponse(
    status: status,
    finalUrl: finalUrl ?? this.finalUrl,
    redirects: redirects,
    contentType: contentType,
    headers: headers,
    body: body,
    truncated: truncated,
    bodyBytes: bodyBytes,
  );
}

/// Safe relay failure data; never retains a raw response body or credential.
final class WebShellHttpFailure implements Exception {
  const WebShellHttpFailure({
    required this.operation,
    this.statusCode,
    this.errorType,
    this.message,
    this.retryAfter,
    this.retryAfterCapped = false,
    this.diagnostic,
  });

  final String operation;
  final int? statusCode;
  final String? errorType;
  final String? message;
  final Duration? retryAfter;
  final bool retryAfterCapped;

  /// An already-redacted host renderer string, when one is available.
  final String? diagnostic;

  @override
  String toString() => diagnostic ?? message ?? 'host request failed';
}

/// Narrow host-only transport seam. Implementations must never fall back to
/// a direct target request.
/// A relay owns response-protocol and text-MIME validation. The executor
/// checks transfer integrity and redirect policy but deliberately does not
/// maintain a second, drifting MIME allowlist.
abstract class WebShellHttpRelay {
  Future<WebShellHttpResponse> execute(
    WebShellHttpRequest request, {
    CancelToken? cancelToken,
  });
}

/// Optional profile-default timeout supplied by a relay.
abstract class WebShellHttpDefaultTimeout {
  Duration get defaultTimeout;
}

/// Browser fail-closed behavior when no `tools.webFetch.url` is configured.
final class UnavailableWebShellHttpRelay implements WebShellHttpRelay {
  const UnavailableWebShellHttpRelay();

  @override
  Future<WebShellHttpResponse> execute(
    WebShellHttpRequest request, {
    CancelToken? cancelToken,
  }) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      errorType: 'host_not_configured',
      message:
          'browser curl/wget requires host transport configured by tools.webFetch.url',
    );
  }
}

/// Shell-visible result, independent of the legacy builtin result type.
final class WebShellGetResult {
  const WebShellGetResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
  });

  final List<int> stdout;
  final List<int> stderr;
  final int exitCode;
}

typedef WebShellOutputWriter =
    Future<void> Function(String path, List<int> body);
typedef WebShellOutputValidator = Future<void> Function(String path);

final class _WebShellDeadlineExceeded {
  const _WebShellDeadlineExceeded();
}

final class _WebShellPlanComplete {
  const _WebShellPlanComplete();
}

/// Executes one parsed plan, including client-authorized redirect hops and
/// curl/wget output semantics. No direct HTTP client exists in this class.
final class WebShellGetExecutor {
  const WebShellGetExecutor({
    required this.relay,
    required this.writeOutput,
    this.validateOutput,
    this.networkGate,
    this.defaultTimeout,
  });

  final WebShellHttpRelay relay;
  final WebShellOutputWriter writeOutput;
  final WebShellOutputValidator? validateOutput;
  final CubeNetworkGate? Function()? networkGate;
  final Duration? defaultTimeout;

  Future<WebShellGetResult> execute(
    ParsedWebShellGet plan, {
    Duration? commandTimeout,
    CancelToken? cancelToken,
  }) async {
    var attempted = false;
    final linked = CancelTokenSource();
    Timer? deadline;
    try {
      cancelToken?.throwIfCancelled();
      final timeout = _effectiveTimeout(plan, commandTimeout);
      if (cancelToken != null) {
        unawaited(
          cancelToken.onCancel.then(
            (_) => linked.cancel(cancelToken.cancelReason),
          ),
        );
      }
      deadline = Timer(
        timeout,
        () => linked.cancel(const _WebShellDeadlineExceeded()),
      );
      final output = plan.outputFile;
      if (output != null && output != '-' && validateOutput != null) {
        await cancellable(linked.token, () => validateOutput!(output));
      }
      return await _executePlan(
        plan,
        timeout,
        linked.token,
        onAttempt: () => attempted = true,
      );
    } on TimeoutException {
      linked.cancel(const _WebShellDeadlineExceeded());
      return _timeoutFailure(plan, attempted);
    } on CancelledException {
      if (linked.token.cancelReason is _WebShellDeadlineExceeded) {
        return _timeoutFailure(plan, attempted);
      }
      return _failure(
        plan,
        const WebShellHttpFailure(
          operation: 'web_shell',
          errorType: 'cancelled',
          message: 'request cancelled',
        ),
        attempted: attempted,
        exitCode: 130,
      );
    } on WebShellGetException catch (error) {
      return WebShellGetResult(
        stdout: const [],
        stderr: utf8.encode('${error.program}: ${error.message}\n'),
        exitCode: error.exitCode,
      );
    } on WebShellHttpFailure catch (error) {
      return _failure(plan, error, attempted: attempted);
    } on Object {
      return _failure(
        plan,
        const WebShellHttpFailure(
          operation: 'web_shell',
          errorType: 'transport',
          message: 'host transport failed',
        ),
        attempted: attempted,
      );
    } finally {
      deadline?.cancel();
      linked.cancel(const _WebShellPlanComplete());
    }
  }

  WebShellGetResult _timeoutFailure(ParsedWebShellGet plan, bool attempted) =>
      _failure(
        plan,
        const WebShellHttpFailure(
          operation: 'web_shell',
          statusCode: 504,
          errorType: 'timeout',
          message: 'Operation timed out',
        ),
        attempted: attempted,
        exitCode: 28,
      );

  Duration _effectiveTimeout(ParsedWebShellGet plan, Duration? commandTimeout) {
    final profileDefault =
        defaultTimeout ??
        (relay is WebShellHttpDefaultTimeout
            ? (relay as WebShellHttpDefaultTimeout).defaultTimeout
            : const Duration(seconds: 20));
    var result = plan.timeout ?? commandTimeout ?? profileDefault;
    if (commandTimeout != null && commandTimeout < result) {
      result = commandTimeout;
    }
    if (result > webShellMaxTimeout) result = webShellMaxTimeout;
    if (result <= Duration.zero) {
      throw WebShellGetException(plan.program, 2, 'timeout must be positive');
    }
    return result;
  }

  Future<WebShellGetResult> _executePlan(
    ParsedWebShellGet plan,
    Duration timeout,
    CancelToken? cancelToken, {
    required void Function() onAttempt,
  }) async {
    var current = plan.url;
    final visited = <String>{current.toString()};
    var redirects = 0;

    while (true) {
      cancelToken?.throwIfCancelled();
      final denial = networkGate?.call()?.denialFor(current);
      if (denial != null) {
        throw WebShellGetException(plan.program, 7, denial);
      }
      onAttempt();
      final request = WebShellHttpRequest(
        url: current,
        headers: plan.headers,
        timeout: timeout,
      );
      final response = await _awaitRelay(request, cancelToken);
      cancelToken?.throwIfCancelled();
      _validateResponse(response, current, plan.program);
      cancelToken?.throwIfCancelled();

      final location = _redirectLocation(response, plan.program);
      if (location != null && plan.followRedirects) {
        if (redirects >= webShellMaxRedirects) {
          throw WebShellGetException(
            plan.program,
            7,
            'redirect limit exceeded',
          );
        }
        final next = _resolveRedirect(current, location, plan.program);
        cancelToken?.throwIfCancelled();
        if (!visited.add(next.toString())) {
          throw WebShellGetException(plan.program, 7, 'redirect loop detected');
        }
        redirects++;
        current = next;
        continue;
      }
      cancelToken?.throwIfCancelled();
      return _success(plan, response, cancelToken);
    }
  }

  Future<WebShellHttpResponse> _awaitRelay(
    WebShellHttpRequest request,
    CancelToken? token,
  ) {
    final pending = relay.execute(request, cancelToken: token);
    if (token == null) return pending;
    return Future.any([
      pending,
      token.onCancel.then<WebShellHttpResponse>(
        (_) => throw CancelledException(token.cancelReason),
      ),
    ]);
  }

  Future<WebShellGetResult> _success(
    ParsedWebShellGet plan,
    WebShellHttpResponse response,
    CancelToken? cancelToken,
  ) async {
    cancelToken?.throwIfCancelled();
    final writeOut = plan.writeOut == null
        ? const <int>[]
        : utf8.encode(renderWebShellWriteOut(plan.writeOut!, response.status));
    if (plan.fail && response.status >= 400) {
      cancelToken?.throwIfCancelled();
      final status = plan.silent ? '' : 'HTTP ${response.status}\n';
      return WebShellGetResult(
        stdout: writeOut,
        stderr: utf8.encode(
          '$status${plan.program}: (22) origin HTTP ${response.status}\n',
        ),
        exitCode: 22,
      );
    }

    final body = utf8.encode(response.body);
    final output = plan.outputFile;
    if (output != null && output != '-') {
      cancelToken?.throwIfCancelled();
      try {
        await writeOutput(output, body);
      } on Object {
        throw WebShellGetException(plan.program, 23, 'output write failed');
      }
      cancelToken?.throwIfCancelled();
      return WebShellGetResult(
        stdout: writeOut,
        stderr: plan.silent
            ? const []
            : utf8.encode('HTTP ${response.status}\n'),
        exitCode: 0,
      );
    }
    cancelToken?.throwIfCancelled();
    return WebShellGetResult(
      stdout: [...body, ...writeOut],
      stderr: plan.silent ? const [] : utf8.encode('HTTP ${response.status}\n'),
      exitCode: 0,
    );
  }

  WebShellGetResult _failure(
    ParsedWebShellGet plan,
    WebShellHttpFailure error, {
    required bool attempted,
    int? exitCode,
  }) {
    final statusOut = attempted && plan.writeOut != null
        ? utf8.encode(renderWebShellWriteOut(plan.writeOut!, null))
        : const <int>[];
    return WebShellGetResult(
      stdout: statusOut,
      stderr: utf8.encode('${plan.program}: ${_renderFailure(error)}\n'),
      exitCode:
          exitCode ??
          switch (error.statusCode) {
            504 => 28,
            413 => 63,
            _ => 7,
          },
    );
  }
}

String _renderFailure(WebShellHttpFailure error) {
  if (error.errorType == 'host_not_configured') {
    return error.message!;
  }
  if (error.diagnostic != null && error.diagnostic!.trim().isNotEmpty) {
    return error.diagnostic!.trim();
  }
  if (error.statusCode == 429 || error.errorType == 'rate_limited') {
    final retry = error.retryAfter;
    final cooldown = retry != null && retry > Duration.zero
        ? '; retry after ${_durationText(retry, error.retryAfterCapped)}; '
              'do not retry until then'
        : '';
    final message = error.message == null ? '' : '; ${error.message}';
    return '${error.operation}: host rate limit '
        '(HTTP ${error.statusCode ?? 429})$cooldown$message.';
  }
  final status = error.statusCode == null ? '' : 'HTTP ${error.statusCode} ';
  final type = error.errorType == null ? '' : '${error.errorType}: ';
  return '${error.operation}: ${status}host request failed; '
      '$type${error.message ?? 'unknown host failure'}';
}

String _durationText(Duration duration, bool capped) {
  if (capped) return 'at least 24 hours (capped)';
  final seconds = duration.inSeconds;
  return '$seconds second${seconds == 1 ? '' : 's'}';
}

/// Expands the core write-out language. [status] null renders `000`.
String renderWebShellWriteOut(String template, int? status) {
  final out = StringBuffer();
  for (var i = 0; i < template.length; i++) {
    final char = template[i];
    if (char == r'\') {
      if (i + 1 >= template.length) {
        throw const FormatException('trailing write-out escape');
      }
      out.write(_writeOutEscape(template[++i]));
    } else if (char == '%') {
      i = _writeOutVariable(out, template, i, status);
    } else {
      out.write(char);
    }
  }
  return out.toString();
}

String _writeOutEscape(String escaped) => switch (escaped) {
  'n' => '\n',
  'r' => '\r',
  't' => '\t',
  _ => throw const FormatException('unsupported write-out escape'),
};

/// Handles the `%` at [index]; returns the new loop index.
int _writeOutVariable(
  StringBuffer out,
  String template,
  int index,
  int? status,
) {
  if (index + 1 < template.length && template[index + 1] == '%') {
    out.write('%');
    return index + 1;
  }
  if (template.startsWith('%{http_code}', index)) {
    out.write(status == null ? '000' : '$status');
    return index + '%{http_code}'.length - 1;
  }
  throw const FormatException('unsupported write-out variable');
}

void _validateWriteOut(String template, String program) {
  try {
    renderWebShellWriteOut(template, null);
  } on FormatException catch (error) {
    throw WebShellGetException(program, 2, error.message);
  }
}

bool _optionMatches(String arg, String? short, String long) =>
    arg == short || arg == long || arg.startsWith('$long=');

ValueConsumed _optionValue(
  List<String> args,
  int index,
  String program,
  String? short,
  String long,
) {
  final arg = args[index];
  if (arg.startsWith('$long=')) {
    return (value: arg.substring(long.length + 1), consumed: 0);
  }
  if (index + 1 >= args.length) {
    throw WebShellGetException(program, 2, 'option requires a value: $arg');
  }
  return (value: args[index + 1], consumed: 1);
}

const Map<String, String> _canonicalHeaderNames = {
  'user-agent': 'User-Agent',
  'accept': 'Accept',
  'accept-language': 'Accept-Language',
};

void _parseHeader(Map<String, String> headers, String raw, String program) {
  final colon = raw.indexOf(':');
  if (colon <= 0) {
    throw WebShellGetException(program, 2, 'malformed header');
  }
  final rawName = raw.substring(0, colon);
  final rawValue = raw.substring(colon + 1);
  // Never let trim() erase HTAB/CR/LF/DEL/C1 before validation. Field names
  // are tokens verbatim (whitespace around ':' is not accepted); values may
  // lose ordinary U+0020 padding only after the raw Cc check.
  if (!_isHeaderToken(rawName)) {
    throw WebShellGetException(program, 2, 'malformed header name');
  }
  final canonical = _canonicalHeaderNames[rawName.toLowerCase()];
  if (canonical == null) {
    throw WebShellGetException(program, 2, 'header is not allowed: $rawName');
  }
  if (_hasControl(rawValue)) {
    throw WebShellGetException(program, 2, 'control in $canonical header');
  }
  _setHeader(headers, canonical, _trimOrdinarySpaces(rawValue), program);
}

String _trimOrdinarySpaces(String value) {
  var start = 0;
  var end = value.length;
  while (start < end && value.codeUnitAt(start) == 0x20) {
    start++;
  }
  while (end > start && value.codeUnitAt(end - 1) == 0x20) {
    end--;
  }
  return value.substring(start, end);
}

void _setHeader(
  Map<String, String> headers,
  String canonical,
  String value,
  String program,
) {
  if (_hasControl(value)) {
    throw WebShellGetException(program, 2, 'control in $canonical header');
  }
  headers.removeWhere(
    (name, _) => name.toLowerCase() == canonical.toLowerCase(),
  );
  headers[canonical] = value;
}

bool _isHeaderToken(String name) {
  if (name.isEmpty) return false;
  const punctuation = "!#\$%&'*+-.^_`|~";
  for (final unit in name.codeUnits) {
    final alphaNumeric =
        (unit >= 0x30 && unit <= 0x39) ||
        (unit >= 0x41 && unit <= 0x5a) ||
        (unit >= 0x61 && unit <= 0x7a);
    if (!alphaNumeric && !punctuation.contains(String.fromCharCode(unit))) {
      return false;
    }
  }
  return true;
}

Duration _parseTimeout(String raw, String program) {
  final seconds = num.tryParse(raw);
  if (seconds == null || !seconds.isFinite || seconds <= 0 || seconds > 120) {
    throw WebShellGetException(
      program,
      2,
      'timeout must be a positive finite number no greater than 120 seconds',
    );
  }
  final milliseconds = (seconds * 1000).ceil();
  if (milliseconds <= 0 || milliseconds > 120000) {
    throw WebShellGetException(program, 2, 'invalid timeout');
  }
  return Duration(milliseconds: milliseconds);
}

Uri _parseUrl(String raw, String program) {
  if (_hasControl(raw)) {
    throw WebShellGetException(program, 3, 'invalid URL');
  }
  final Uri uri;
  try {
    uri = Uri.parse(raw);
  } on FormatException {
    throw WebShellGetException(program, 3, 'invalid URL');
  }
  if (!uri.isAbsolute ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw WebShellGetException(program, 3, 'invalid URL');
  }
  return uri;
}

void _validateOutputPath(String path, String cwd, String program) {
  if (path.isEmpty || path.endsWith('/') || _hasControl(path)) {
    throw WebShellGetException(program, 23, 'invalid output path');
  }
  final rooted = path.startsWith('/') ? path : '$cwd/$path';
  final segments = <String>[];
  for (final segment in rooted.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (segments.isEmpty) {
        throw WebShellGetException(program, 23, 'output path escapes sandbox');
      }
      segments.removeLast();
    } else {
      segments.add(segment);
    }
  }
  if (segments.isEmpty) {
    throw WebShellGetException(program, 23, 'invalid output path');
  }
}

bool _hasControl(String value) {
  for (final rune in value.runes) {
    if (rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)) return true;
  }
  return false;
}

void _validateResponse(
  WebShellHttpResponse response,
  Uri requested,
  String program,
) {
  if (response.redirects != 0 || response.finalUrl != requested) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      errorType: 'protocol_error',
      message: 'invalid single-hop host response',
    );
  }
  if (response.status < 100 || response.status > 599) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      errorType: 'protocol_error',
      message: 'invalid origin status',
    );
  }
  final bytes = utf8.encode(response.body);
  if (response.truncated ||
      response.bodyBytes != bytes.length ||
      bytes.length > webShellMaxBodyBytes ||
      !_validUnicode(response.body)) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      statusCode: 413,
      errorType: 'too_large',
      message: 'invalid, truncated, or over-cap text body',
    );
  }
  // MIME validation belongs to the relay contract. In particular, V1 admits
  // empty Content-Type on empty 204/302 responses and synthesizes text/plain
  // for headerless text; a second shell-side allowlist would reject those
  // already-validated responses or drift from application/yaml support.
  // Validate every supplied 3xx Location, even when this command does not
  // follow it. A bad value is a relay protocol failure, never hidden data.
  if (response.status >= 300 && response.status < 400) {
    _redirectLocation(response, program);
  }
}

bool _isHighSurrogate(int unit) => unit >= 0xd800 && unit <= 0xdbff;

bool _isLowSurrogate(int unit) => unit >= 0xdc00 && unit <= 0xdfff;

bool _validUnicode(String value) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (_isLowSurrogate(unit)) return false;
    if (!_isHighSurrogate(unit)) continue;
    if (i + 1 >= value.length) return false;
    final next = value.codeUnitAt(++i);
    if (!_isLowSurrogate(next)) return false;
  }
  return true;
}

String? _redirectLocation(WebShellHttpResponse response, String program) {
  if (response.status < 300 || response.status >= 400) return null;
  String? location;
  for (final entry in response.headers.entries) {
    if (entry.key.toLowerCase() == 'location') location = entry.value;
  }
  if (location == null) return null;
  if (utf8.encode(location).length > 2048 || _hasControl(location)) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      statusCode: 502,
      errorType: 'protocol_error',
      message: 'invalid redirect location',
    );
  }
  return location;
}

Uri _resolveRedirect(Uri base, String location, String program) {
  final Uri target;
  try {
    target = base.resolve(location);
  } on FormatException {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      statusCode: 502,
      errorType: 'protocol_error',
      message: 'invalid redirect location',
    );
  }
  if ((target.scheme != 'http' && target.scheme != 'https') ||
      target.host.isEmpty ||
      target.userInfo.isNotEmpty ||
      _hasControl(target.toString())) {
    throw const WebShellHttpFailure(
      operation: 'web_shell',
      statusCode: 502,
      errorType: 'protocol_error',
      message: 'invalid redirect location',
    );
  }
  return target;
}
