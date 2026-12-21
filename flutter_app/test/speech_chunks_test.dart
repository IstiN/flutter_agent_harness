// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/speech_chunks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('short text stays one chunk', () {
    expect(splitSpeechChunks('Привет, как дела?'), ['Привет, как дела?']);
    expect(splitSpeechChunks('   '), isEmpty);
  });

  test('sentences are merged up to the minimum size', () {
    final chunks = splitSpeechChunks(
      'Первое короткое предложение. Второе тоже короткое. '
      'Третье предложение уже длиннее и завершает абзац.',
      minChars: 70,
      maxChars: 220,
    );
    expect(chunks.length, lessThan(3));
    expect(chunks.join(' '), contains('Третье предложение'));
  });

  test('a long message splits into several chunks within the max size', () {
    final text = List.generate(
      8,
      (i) =>
          'Предложение номер $i рассказывает что-то полезное о потоковом '
          'синтезе речи и воспроизведении по частям.',
    ).join(' ');
    final chunks = splitSpeechChunks(text, minChars: 70, maxChars: 160);
    expect(chunks.length, greaterThan(2));
    expect(chunks.every((c) => c.length <= 160), isTrue);
    expect(chunks.join(' '), text);
  });

  test('a single over-long sentence is cut at whitespace boundaries', () {
    final long = List.filled(60, 'слово').join(' ');
    final chunks = splitSpeechChunks(long, minChars: 40, maxChars: 100);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 100), isTrue);
    expect(chunks.join(' '), long);
  });

  test('text without punctuation still chunks by length', () {
    final text = List.filled(80, 'код').join(' ');
    final chunks = splitSpeechChunks(text, maxChars: 120);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 120), isTrue);
  });
}
