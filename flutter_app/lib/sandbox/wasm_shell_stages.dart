// Stage helpers for WasiSandboxShell (gh-1232: extracted from
// wasm_shell.dart so the primary file stays under the 2800-line guard).
//
// The expr evaluator, per-stage stdio state, stage result record and the
// redirect-write error all moved here verbatim — same library scope.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';


/// Precedence-climbing evaluator for `expr` integer arithmetic:
/// `*`/`/`/`%` bind tighter than `+`/`-`, comparisons loosest. Throws
/// [FormatException] with GNU-expr-shaped messages on malformed input.
final class ExprEvaluator {
  ExprEvaluator(this._args);

  final List<String> _args;
  var _pos = 0;

  String evaluate() {
    final left = _parseSum();
    if (_pos >= _args.length) return '$left';
    return _compare(left);
  }

  /// At most one trailing comparison; anything after the right operand is
  /// a syntax error.
  String _compare(int left) {
    const comparisons = {'=', '!=', '<', '<=', '>', '>='};
    final op = _args[_pos++];
    if (!comparisons.contains(op)) {
      throw FormatException('syntax error: $op');
    }
    final right = _parseSum();
    if (_pos != _args.length) throw const FormatException('syntax error');
    return _compareOp(op, left, right) ? '1' : '0';
  }

  /// The GNU expr comparison [op] applied to [left]/[right].
  static bool _compareOp(String op, int left, int right) {
    final equality = _equalityResult(op, left, right);
    if (equality != null) return equality;
    final less = _lessResult(op, left, right);
    if (less != null) return less;
    return _greaterResult(op, left, right)!;
  }

  /// The `=`/`!=` arm, or null when [op] is not an equality.
  static bool? _equalityResult(String op, int left, int right) => switch (op) {
    '=' => left == right,
    '!=' => left != right,
    _ => null,
  };

  /// The `<`/`<=` arm, or null when [op] is not a less-than.
  static bool? _lessResult(String op, int left, int right) => switch (op) {
    '<' => left < right,
    '<=' => left <= right,
    _ => null,
  };

  /// The `>`/`>=` arm, or null when [op] is not a greater-than.
  static bool? _greaterResult(String op, int left, int right) => switch (op) {
    '>' => left > right,
    '>=' => left >= right,
    _ => null,
  };

  int _parseValue() {
    if (_pos >= _args.length) throw const FormatException('syntax error');
    final value = int.tryParse(_args[_pos]);
    if (value == null) {
      throw FormatException('non-integer argument: ${_args[_pos]}');
    }
    _pos++;
    return value;
  }

  int _parseTerm() {
    var value = _parseValue();
    while (_pos < _args.length && _isMulOp(_args[_pos])) {
      value = _applyMul(value, _args[_pos++], _parseValue());
    }
    return value;
  }

  int _parseSum() {
    var value = _parseTerm();
    while (_pos < _args.length && _isAddOp(_args[_pos])) {
      final op = _args[_pos++];
      value = op == '+' ? value + _parseTerm() : value - _parseTerm();
    }
    return value;
  }

  static bool _isMulOp(String op) => op == '*' || op == '/' || op == '%';

  static bool _isAddOp(String op) => op == '+' || op == '-';

  /// `*` never divides; `/` and `%` reject a zero right operand like GNU
  /// expr.
  int _applyMul(int value, String op, int rhs) {
    if (op == '*') return value * rhs;
    if (rhs == 0) throw const FormatException('division by zero');
    return op == '/' ? value ~/ rhs : value % rhs;
  }
}

/// Mutable stdio state for one running WASM stage: captured bytes, the
/// first callback failure, and derived flags for outcome resolution.
final class StageIo {
  final stdoutBuffer = <int>[];
  final stderrBuffer = <int>[];
  ExecutionError? callbackError;

  /// Stream-closed markers (issue #1156 review): the drain can skip its
  /// quiet window entirely once both stdio streams are done — the common
  /// fast-exit-guest case.
  bool stdoutDone = false;
  bool stderrDone = false;

  bool get hasOutput => stdoutBuffer.isNotEmpty || stderrBuffer.isNotEmpty;

  /// Appends a raw chunk and mirrors it to the caller callback; callback
  /// failures are recorded (first one wins) instead of breaking the pump.
  void collect(
    List<int> target,
    Uint8List chunk,
    void Function(String)? callback,
  ) {
    target.addAll(chunk);
    if (callback == null) return;
    try {
      callback(utf8.decode(chunk, allowMalformed: true));
    } on Object catch (error) {
      callbackError ??= ExecutionError(
        ExecutionErrorCode.callbackError,
        error.toString(),
        cause: error,
      );
    }
  }
}

final class StageResult {
  const StageResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
  });
  final List<int> stdout;
  final List<int> stderr;
  final int exitCode;
}

/// A redirect-target write failure, already sanitized to sandbox terms:
/// [message] is the full stderr line in sh's shape (`sh: /ro_dir/f.txt:
/// Permission denied`) and never contains a host path.
final class RedirectWriteError implements Exception {
  RedirectWriteError(this.sandboxPath, String sanitized) {
    // The OS short phrase (`Permission denied`) when present, else the
    // whole sanitized message.
    final phrase = RegExp('OS Error: ([^,]+)').firstMatch(sanitized)?.group(1);
    message = 'sh: $sandboxPath: ${(phrase ?? sanitized).trim()}\n';
  }

  final String sandboxPath;
  late final String message;

  @override
  String toString() => message;
}
