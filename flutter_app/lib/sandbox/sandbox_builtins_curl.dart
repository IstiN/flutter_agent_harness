part of 'sandbox_builtins.dart';

extension _SandboxBuiltinsCurl on SandboxBuiltins {
  /// Routes a failure line to the injected sink (never throws — logging
  /// must not break the command).
  void _logFailure(String line) {
    try {
      logFailure?.call(line);
    } on Object {
      // Best-effort diagnostics.
    }
  }

  /// Resolves the POST body from the `-d/--data/--data-binary` arguments:
  /// `@file` reads the file's bytes, `-` reads stdin, plain values are sent
  /// verbatim, and multiple flags join with `&` (curl semantics). Returns
  /// `(null, error)` when a referenced file is missing or the body exceeds
  /// the sandbox size cap.
  Future<(List<int>?, String?)> _curlBody(
    List<(String, bool)> dataArgs, {
    List<int>? stdinBytes,
  }) async {
    if (dataArgs.isEmpty) return (null, null);
    final segments = BytesBuilder(copy: false);
    var first = true;
    for (final (value, expand) in dataArgs) {
      if (!first) segments.add(utf8.encode('&'));
      first = false;
      // Real curl reads the request body from stdin for `-d -` and `-d @-`.
      if (expand && (value == '-' || value == '@-') && stdinBytes != null) {
        segments.add(stdinBytes);
      } else if (expand && value.startsWith('@')) {
        final error = await _curlBodyFileSegment(
          segments,
          value.substring(1),
          readBinaryFile,
        );
        if (error != null) return (null, error);
      } else {
        segments.add(utf8.encode(value));
      }
    }
    return _curlBodyCapped(segments.toBytes());
  }
}
