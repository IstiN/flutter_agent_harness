// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'package:fa/services/markdown_frontmatter.dart';
import 'package:fa_ui/fa_ui.dart' show plainSpeechText;

const _kSpeakableExtensions = {
  '.md',
  '.markdown',
  '.txt',
  '.text',
  '.log',
  '.csv',
  '.json',
  '.yaml',
  '.yml',
  '.xml',
  '.html',
  '.htm',
  '.dart',
  '.js',
  '.ts',
  '.go',
  '.py',
  '.sh',
  '.sql',
  '.css',
};

/// Whether [name] is a text-like file the «speak» preview action may read.
bool isSpeakableTextFile(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return false;
  return _kSpeakableExtensions.contains(name.substring(dot).toLowerCase());
}

/// Extracts the prose to synthesize from a text file: Markdown frontmatter
/// (notes metadata) is dropped, Markdown syntax is flattened, and whitespace
/// is normalized. Plain text files keep their text.
String speakableFileText(String name, String source) {
  final lower = name.toLowerCase();
  var text = source;
  if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
    text = parseMarkdownFrontmatter(text).body;
  }
  return plainSpeechText(text);
}
