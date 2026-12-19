import 'package:fa/services/file_speech.dart';
import 'package:fa/services/markdown_frontmatter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const note = '''---
rev: 2
id: "n_0002_6dd4"
type: "note"
title: "Пользователь владеет Tesla Model X"
author: "agent"
date: "2026-12-09T18:05:29.983Z"
area: "user"
topics: []
source: "agent"
accessCount: 0
importance: 0.5
tags: ["#note", "#source_agent", "user-profile"]
---

# Note: n_0002_6dd4

Пользователь владеет автомобилем.
''';

  test('splits YAML frontmatter fields from the markdown body', () {
    final doc = parseMarkdownFrontmatter(note);
    expect(doc.present, isTrue);
    expect(doc.fields['type'], 'note');
    expect(doc.fields['author'], 'agent');
    expect(doc.fields['importance'], 0.5);
    expect(doc.fields['tags'], ['#note', '#source_agent', 'user-profile']);
    expect(doc.body, startsWith('# Note: n_0002_6dd4'));
    expect(doc.body, contains('Пользователь владеет автомобилем.'));
    expect(doc.body, isNot(contains('accessCount')));
  });

  test('markdown without frontmatter keeps the source intact', () {
    final doc = parseMarkdownFrontmatter('# Just a note\n\nBody.');
    expect(doc.present, isFalse);
    expect(doc.fields, isEmpty);
    expect(doc.body, startsWith('# Just a note'));
  });

  test('malformed or unclosed frontmatter falls back to raw source', () {
    expect(parseMarkdownFrontmatter('---\nfoo: [\n---\nbody').present, isFalse);
    expect(parseMarkdownFrontmatter('---\nfoo: bar\nbody').present, isFalse);
  });

  test('speakable file text drops metadata and markdown syntax', () {
    expect(
      speakableFileText('n_0002_6dd4.md', note),
      'Note: n_0002_6dd4 Пользователь владеет автомобилем.',
    );
    expect(speakableFileText('plain.txt', '  hello   world\n'), 'hello world');
  });

  test('only text-like extensions expose the speak action', () {
    expect(isSpeakableTextFile('notes.md'), isTrue);
    expect(isSpeakableTextFile('data.json'), isTrue);
    expect(isSpeakableTextFile('photo.png'), isFalse);
    expect(isSpeakableTextFile('audio.mp3'), isFalse);
    expect(isSpeakableTextFile('README'), isFalse);
  });
}
