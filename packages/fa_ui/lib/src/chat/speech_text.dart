// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

/// Strips Markdown syntax so a text-to-speech engine reads prose instead of
/// punctuation noise: fenced code markers, headings, emphasis, links/images,
/// blockquote/list markers and inline code backticks.
String plainSpeechText(String markdown) {
  var text = markdown;
  // Fenced code blocks: keep the code text, drop the fences/info strings.
  text = text.replaceAllMapped(
    RegExp(r'```[^\n]*\n?([\s\S]*?)```'),
    (match) => ' ${match.group(1) ?? ''} ',
  );
  // Images drop entirely; links keep their label.
  text = text.replaceAllMapped(RegExp(r'!\[[^\]]*\]\([^)]*\)'), (_) => ' ');
  text = text.replaceAllMapped(
    RegExp(r'\[([^\]]+)\]\([^)]*\)'),
    (match) => match.group(1) ?? '',
  );
  // Line-leading structure markers.
  text = text.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s{0,3}>\s?', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*[-*+]\s+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'^\s*\d+[.)]\s+', multiLine: true), '');
  // Inline emphasis/code markers and HTML tags. Underscores inside words
  // (ids like n_0002_6dd4) are data, not emphasis — keep them.
  text = text.replaceAllMapped(
    RegExp(r'(^|[^\w])_([^_\n]+)_(?=[^\w]|$)'),
    (match) => '${match.group(1)}${match.group(2)}',
  );
  text = text.replaceAll(RegExp(r'[*~`]+'), '');
  text = text.replaceAll(RegExp(r'<[^>]+>'), ' ');
  text = text.replaceAll(RegExp(r'\|'), ' ');
  text = text.replaceAll(RegExp(r'^\s*-{3,}\s*$', multiLine: true), ' ');
  text = text.replaceAll(RegExp(r'\.{3,}|…'), ', ');
  return text.replaceAll(RegExp(r'\s+'), ' ').trim();
}
