// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String label(int n) => 'Спикер $n';

  test('single speaker strips every speaker marker and labels', () {
    final raw =
        '<|speaker:0|> Привет, привет. <|speaker:0|> Оля. '
        '<|speaker:0|> Нет.';
    expect(
      formatAsrTranscript(raw, speakerLabel: label),
      'Привет, привет. Оля. Нет.',
    );
  });

  test('untagged transcript is whitespace-normalized and unchanged', () {
    expect(
      formatAsrTranscript(
        '  просто   текст \n без тегов ',
        speakerLabel: label,
      ),
      'просто текст без тегов',
    );
  });

  test('multiple speakers render localized labelled turn blocks', () {
    final raw =
        '<|speaker:0|> Привет, привет. <|speaker:0|> Оля. '
        '<|speaker:1|> Что, э-э, ты знал? <|speaker:0|> Нет.';
    expect(
      formatAsrTranscript(raw, speakerLabel: label),
      '🎙 Спикер 1  \nПривет, привет. Оля.\n\n'
      '🎙 Спикер 2  \nЧто, э-э, ты знал?\n\n'
      '🎙 Спикер 1  \nНет.',
    );
  });

  test('speaker ids are renumbered in first-seen order', () {
    final raw = '<|speaker:4|> A <|speaker:9|> B <|speaker:4|> C';
    expect(
      formatAsrTranscript(raw, speakerLabel: label),
      '🎙 Спикер 1  \nA\n\n🎙 Спикер 2  \nB\n\n🎙 Спикер 1  \nC',
    );
  });

  test('leading untagged text stays as its own block', () {
    final raw = 'Вступление. <|speaker:0|> Первый. <|speaker:1|> Второй.';
    expect(
      formatAsrTranscript(raw, speakerLabel: label),
      'Вступление.\n\n🎙 Спикер 1  \nПервый.\n\n🎙 Спикер 2  \nВторой.',
    );
  });

  test('English locale label comes from FaChatStrings', () {
    expect(const FaChatStringsEn().chatAsrSpeaker(2), 'Speaker 2');
    expect(const FaChatStringsRu().chatAsrSpeaker(2), 'Спикер 2');
  });
}
