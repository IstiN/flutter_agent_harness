// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// The structured-output helpers of the `task` tool, split out of
/// task_executor.dart for the gh-2472 god-file ceiling: the crap4dart 0.32
/// loc gate measures the executor library + its part files as ONE unit
/// (`is_aggregate_parts`), so the concern moves into a real library rather
/// than another part. Contents: the schema-usability gate, the per-attempt
/// parse+validate pass, the output capping, and the JSON-document
/// extraction (whole text → last fenced block → outermost span).
/// Mechanical move — the bodies are unchanged; the executor's private
/// statics became top-level functions so the call sites reach them across
/// the library boundary.
library;

import 'dart:convert';

import '../agent/param_validator.dart';
import '../json_parse.dart';
import 'task_types.dart';

typedef StructuredOutputContent = ({
  StructuredTaskOutput structured,
  String outputContent,
});
typedef DataErrors = ({Object? data, List<String> errors});
typedef CappedOutput = (String, bool);

/// Rejects schemas that are neither a JSON Schema object nor `true`
/// (`false` rejects every output, anything else is unsupported). Returns
/// the terminal outcome, or `null` when the schema is usable.
StructuredOutputContent? rejectUnusableSchema(
  Object outputSchema,
  String finalText,
) {
  if (outputSchema is! Map && outputSchema != true) {
    if (outputSchema == false) {
      return (
        structured: const StructuredTaskOutput(
          status: StructuredValidationStatus.invalid,
          error: 'boolean false schema rejects all outputs',
        ),
        outputContent: finalText,
      );
    }
    return (
      structured: StructuredTaskOutput(
        status: StructuredValidationStatus.unavailable,
        error:
            'unsupported outputSchema (${outputSchema.runtimeType}); '
            'expected a JSON Schema object or true',
      ),
      outputContent: finalText,
    );
  }
  return null;
}

/// One parse + validate pass over [text] (omp's per-attempt validation).
DataErrors validateOnce(String text, Object outputSchema) {
  final data = _extractJsonValue(text);
  if (data == null) {
    return (
      data: null,
      errors: const ['the final output contains no JSON document'],
    );
  }
  if (outputSchema is Map) {
    return (
      data: data,
      errors: validateJsonValue(
        value: data,
        schema: outputSchema.cast<String, dynamic>(),
      ),
    );
  }
  // outputSchema == true: any parseable JSON document is accepted.
  return (data: data, errors: const []);
}

/// Caps raw output at [maxTaskOutputLines] / [maxTaskOutputBytes] (omp's
/// per-subagent truncation; omp writes the uncapped output to disk, our
/// in-memory store keeps the capped form).
CappedOutput capOutput(String content) {
  var result = content;
  var truncated = false;
  final lines = result.split('\n');
  if (lines.length > maxTaskOutputLines) {
    result = lines.take(maxTaskOutputLines).join('\n');
    truncated = true;
  }
  final bytes = utf8.encode(result);
  if (bytes.length > maxTaskOutputBytes) {
    result = utf8.decode(
      bytes.sublist(0, maxTaskOutputBytes),
      allowMalformed: true,
    );
    truncated = true;
  }
  return (result, truncated);
}

/// Extracts the first parseable JSON document from [text]: the whole text,
/// then the last fenced code block, then the outermost `{…}`/`[…]` span
/// (omp's yield payload assembly, reduced to text output).
Object? _extractJsonValue(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  return _tryParseJson(trimmed) ??
      _jsonFromLastFence(trimmed) ??
      _jsonFromOutermostSpan(trimmed);
}

/// The first parseable JSON document inside a fenced code block, trying
/// the last fence first.
Object? _jsonFromLastFence(String trimmed) {
  final fence = RegExp('```(?:json|JSON)?\\s*\\r?\\n([\\s\\S]*?)```');
  final matches = fence.allMatches(trimmed).toList();
  for (final match in matches.reversed) {
    final captured = match.group(1);
    final value = captured == null ? null : _tryParseJson(captured.trim());
    if (value != null) return value;
  }
  return null;
}

/// The first parseable JSON document spanning the outermost `{…}` or
/// `[…]` of [trimmed].
Object? _jsonFromOutermostSpan(String trimmed) {
  for (final (open, close) in const [('{', '}'), ('[', ']')]) {
    final start = trimmed.indexOf(open);
    final end = trimmed.lastIndexOf(close);
    if (start >= 0 && end > start) {
      final value = _tryParseJson(trimmed.substring(start, end + 1));
      if (value != null) return value;
    }
  }
  return null;
}

Object? _tryParseJson(String text) {
  try {
    return parseJsonWithRepair(text);
  } on FormatException {
    return null;
  }
}
