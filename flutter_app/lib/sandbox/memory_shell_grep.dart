part of 'memory_shell.dart';

typedef IntStringIntTriple = (int?, String?, int);

extension _MemoryShellGrep on MemoryShell {
  Future<_StageResult> _grep(_Context ctx) async {
    final parsed = parseGrepArgs(ctx.args);
    if (parsed == null) {
      return _error('grep: option requires an argument -- e\n', exitCode: 2);
    }
    if (!parsed.isUsable) {
      return _error(parsed.error!, exitCode: 2);
    }
    if (parsed.pattern == null) {
      return _error(
        'usage: grep [-ivwxFcclnq] [-m N] [-A N] [-B N] [-C N] '
        '[--include=GLOB] [--exclude=GLOB] pattern [file...]\n',
        exitCode: 2,
      );
    }
    // The shared parser hands the letters (`-i`, `-v`, … from separate or
    // clustered shorts); the Dart engine compiles the rest. The flag
    // classification lives in `_planGrepEngine` (gh-1393 rework: `-m`/
    // `-o`/`-h` are honored, every flag the engine cannot honor
    // faithfully is a loud POSIX exit-2 — never a silent drop).
    final plan = _planGrepEngine(parsed);
    if (plan.error != null) {
      return _error(plan.error!, exitCode: 2);
    }
    final compiled = compileGrepQuery(
      plan.flags,
      parsed.pattern!,
      maxCount: plan.maxCount,
    );
    final compileError = compiled.error;
    if (compileError != null) {
      return _error(compileError.message, exitCode: compileError.exitCode);
    }
    final q = compiled.query!;
    final acc = GrepAccumulator();
    final err = StringBuffer();
    final (inputs, operandError) = await _grepResolveInputs(ctx, parsed, err);
    final runError = await _grepRunOnInputs(
      ctx,
      parsed,
      plan.flags,
      q,
      acc,
      err,
      inputs,
    );
    return _StageResult(
      stdout: q.quiet ? const [] : utf8.encode(acc.buffer.toString()),
      stderr: utf8.encode(err.toString()),
      exitCode: operandError || runError ? 2 : (acc.anyMatch ? 0 : 1),
    );
  }

  /// Consumes the `-m` cap token at [i] into [state]; returns the index
  /// of the last token the flag used.
  int _grepMaxCountToken(GrepArgs parsed, _GrepEnginePlanState state, int i) {
    final (count, error, next) = _grepMaxCountAt(parsed.flags, i);
    if (error != null) {
      state.error = error;
      return i;
    }
    state.maxCount = count;
    return next;
  }

  /// Consumes the flag token at [i] into [state], advancing past the
  /// tokens it used.
  int _grepEngineToken(GrepArgs parsed, _GrepEnginePlanState state, int i) {
    final token = parsed.flags.elementAt(i);
    if (token.startsWith('-') && token.startsWith('-m')) {
      // `-m5` attached or `-m 5` detached — the count rides the next
      // token for the detached shape.
      return _grepMaxCountToken(parsed, state, i);
    }
    return _grepLetterToken(parsed, state, i);
  }

  /// Scans [parsed.flags] into [state]; returns the exit-2 error for the
  /// first flag the engine cannot honor faithfully, if any.
  String? _grepEngineFlags(GrepArgs parsed, _GrepEnginePlanState state) {
    for (var i = 0; i < parsed.flags.length; i++) {
      i = _grepEngineToken(parsed, state, i);
      if (state.error != null) return state.error;
    }
    return null;
  }

  /// The Dart grep engine's view of the parsed flags: the letter set to
  /// compile, the `-m` cap (null = unlimited), or an exit-2 error message
  /// for a flag the engine cannot honor faithfully (gh-1393 E2).
  _GrepEnginePlan _planGrepEngine(GrepArgs parsed) {
    final state = _GrepEnginePlanState();
    if (parsed.quiet) state.flags.add('q');
    final error = _grepEngineFlags(parsed, state);
    if (error != null) {
      return _GrepEnginePlan.invalid(error);
    }
    if (state.flags.contains('v') && state.flags.contains('o')) {
      // GNU prints the non-matching segments with `-v -o`; the engine
      // can't honor that faithfully — a loud error, not a divergence.
      return _GrepEnginePlan.invalid(
        'grep: the sandbox grep engine does not support -v with -o\n',
      );
    }
    return _GrepEnginePlan(state.flags, state.maxCount);
  }

  /// The `-m` cap carried by the flag token at [i]: `-m5` attached, or
  /// `-m 5` with the count riding the next token. Returns the parsed
  /// count (null when malformed), the POSIX error message for that case,
  /// and the index of the last token the flag consumed.
  IntStringIntTriple _grepMaxCountAt(List<String> flags, int i) {
    final token = flags.elementAt(i);
    final value = token.length > 2
        ? token.substring(2)
        : (i + 1 < flags.length ? flags.elementAt(i + 1) : null);
    final count = value == null ? null : int.tryParse(value);
    if (count == null) {
      return (null, 'grep: option requires a numeric argument -- m\n', i);
    }
    return (count, null, token.length == 2 ? i + 1 : i);
  }
}

/// The Dart grep engine's compiled view of the parsed flags (gh-1393
/// rework): the letter set for `compileGrepQuery`, the `-m` cap (null =
/// unlimited), or an exit-2 message for a flag the engine has no faithful
/// translation for — E2's "never silently divergent".
final class _GrepEnginePlanState {
  final flags = <String>{};
  int? maxCount;
  String? error;
}

final class _GrepEnginePlan {
  const _GrepEnginePlan(this.flags, this.maxCount) : error = null;

  const _GrepEnginePlan.invalid(this.error)
    : flags = const <String>{},
      maxCount = null;

  final Set<String> flags;
  final int? maxCount;

  /// Non-null when a forwarded flag cannot be honored (exit 2).
  final String? error;
}
