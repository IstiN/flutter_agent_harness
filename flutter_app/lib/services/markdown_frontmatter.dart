// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'package:yaml/yaml.dart';

/// A Markdown document split into YAML frontmatter and body.
final class MarkdownFrontmatter {
  const MarkdownFrontmatter({
    required this.fields,
    required this.body,
    required this.present,
  });

  /// Parsed top-level YAML fields (empty when no valid frontmatter).
  final Map<String, Object?> fields;

  /// The Markdown body without the delimiters/frontmatter.
  final String body;

  /// True when a valid frontmatter block was found and stripped.
  final bool present;
}

final _openingFence = RegExp(r'^---[ \t]*$', multiLine: true);

/// Splits a leading `---` YAML frontmatter block from [source].
///
/// Malformed YAML or an unclosed block leaves the source untouched — the
/// preview then falls back to rendering the raw Markdown.
MarkdownFrontmatter parseMarkdownFrontmatter(String source) {
  final normalized = source.replaceAll('\r\n', '\n');
  if (!normalized.startsWith('---\n')) {
    return MarkdownFrontmatter(fields: const {}, body: source, present: false);
  }
  final closing = _openingFence.allMatches(normalized, 4).firstOrNull;
  if (closing == null) {
    return MarkdownFrontmatter(fields: const {}, body: source, present: false);
  }
  final yamlText = normalized.substring(4, closing.start);
  final body = normalized
      .substring(closing.end)
      .replaceFirst(RegExp(r'^\n+'), '');
  try {
    final decoded = loadYaml(yamlText);
    if (decoded is! Map) {
      return MarkdownFrontmatter(
        fields: const {},
        body: source,
        present: false,
      );
    }
    return MarkdownFrontmatter(
      fields: _plainMap(decoded),
      body: body,
      present: true,
    );
  } on Object {
    return MarkdownFrontmatter(fields: const {}, body: source, present: false);
  }
}

Map<String, Object?> _plainMap(Map<Object?, Object?> map) => {
  for (final entry in map.entries)
    if (entry.key is String) entry.key as String: _plain(entry.value),
};

Object? _plain(Object? value) {
  if (value is Map) return _plainMap(value);
  if (value is Iterable) return [for (final item in value) _plain(item)];
  if (value is num || value is bool || value is String || value == null) {
    return value;
  }
  return value.toString();
}
