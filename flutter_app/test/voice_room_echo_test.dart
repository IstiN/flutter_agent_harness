// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

import 'package:fa/services/voice_room_echo.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recognizes garbled acoustic echo of a speaking agent', () {
    const spoken = 'Сейчас поздороваюсь с обоими — гляну адреса и напишу.';
    expect(looksLikeSpokenEcho('Сейчас по здоро', spoken), isTrue);
    expect(looksLikeSpokenEcho('Сейчас по здоровой собоями', spoken), isTrue);
    expect(
      looksLikeSpokenEcho('Сейчас по здоровой собоями для', spoken),
      isTrue,
    );
  });

  test('distinguishes real user barge-in from speaker echo', () {
    const spoken = 'Сейчас поздороваюсь с обоими — гляну адреса и напишу.';
    expect(looksLikeSpokenEcho('Подожди, стоп', spoken), isFalse);
    expect(
      looksLikeSpokenEcho(
        'Как-то странно работаются, вы сейчас друг друга не слышите',
        spoken,
      ),
      isFalse,
    );
  });

  test('recognizes partial-word echo without spaces', () {
    const spoken = 'Вот именно, всё по местам. Тогда на этом и держимся.';
    expect(looksLikeSpokenEcho('Вот именно', spoken), isTrue);
    expect(looksLikeSpokenEcho('вот именна всё по местам', spoken), isTrue);
  });
}
