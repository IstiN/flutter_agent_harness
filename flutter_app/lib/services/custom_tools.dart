// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Product-owned custom tools: compact discovery hints in the base prompt,
/// full schemas only after `others` mounts the deferred tool.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import 'jsr_custom_tool_executor.dart';

const _maxResultChars = 48000;

String customToolsSystemPrompt(FaProductConfig product) {
  final lines = <String>[];
  for (final tool in product.customTools) {
    final hint = tool.discoveryHint;
    if (hint != null) lines.add('- `${tool.name}`: $hint');
  }
  if (lines.isEmpty) return '';
  return 'Product custom tools (deferred; call `others` to mount the full '
      'description and schema before use):\n${lines.join('\n')}';
}

final class CustomToolBinding {
  const CustomToolBinding(this.tool, this.executor);

  final AgentTool tool;
  final JsrCustomToolExecutor executor;

  Future<void> dispose() => executor.dispose();
}

List<CustomToolBinding> buildCustomToolBindings(
  FaProductConfig product, {
  CustomToolSourceLoader? sourceLoader,
  http.Client? client,
}) {
  return List.unmodifiable(
    product.customTools.map((config) {
      final executor = JsrCustomToolExecutor(
        productConfig: product,
        toolConfig: config,
        sourceLoader: sourceLoader,
        client: client,
      );
      final tool = AgentTool(
        name: config.name,
        description: config.description,
        parameters: config.parameters,
        tier: switch (config.approvalTier) {
          'read' => ApprovalTier.read,
          'write' => ApprovalTier.write,
          _ => ApprovalTier.exec,
        },
        execute: (arguments, cancelToken, onUpdate) async {
          final result = await executor.execute(arguments, cancelToken);
          var encoded = jsonEncode(result);
          if (encoded.length > _maxResultChars) {
            encoded =
                '${encoded.substring(0, _maxResultChars)}'
                '… [truncated]';
          }
          return ToolExecutionResult.text(encoded);
        },
      );
      return CustomToolBinding(tool, executor);
    }),
  );
}
