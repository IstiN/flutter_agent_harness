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

  test('strips a leading echo from a mixed interruption transcript', () {
    const spoken = 'Сейчас поздороваюсь с обоими — гляну адреса и напишу.';
    expect(
      stripLeadingVoiceEcho('Сейчас поздороваюсь с обоими подожди стоп', [
        spoken,
      ]),
      'подожди стоп',
    );
    expect(stripLeadingVoiceEcho('Сейчас поздороваюсь с обоими', [spoken]), '');
    expect(stripLeadingVoiceEcho('Продолжай', [spoken]), 'Продолжай');
  });

  test('never chops a user prefix that is not an echo', () {
    const spoken =
        'Не совсем понял — кто будет слышать? Ты про то, что наш разговор '
        'кто-то ещё слышит, или про то, что услышат что-то из того, что я сказал?';
    const transcript = 'Да, нам не розказують про слухать мікрофон';
    expect(stripLeadingVoiceEcho(transcript, [spoken]), transcript);
  });

  test('strips only the contiguous leading echo, keeping the rest', () {
    const spoken = 'Сейчас пойдём от микропуском, тогда они будут слышать';
    expect(
      stripLeadingVoiceEcho(
        'Сейчас пойдём от микропуском, тогда они будут слышать подожди',
        [spoken],
      ),
      'подожди',
    );
    expect(
      stripLeadingVoiceEcho('Сейчас пойдём от микропуском я передумал', [
        spoken,
      ]),
      'я передумал',
    );
  });

  test('classifies filler tails vs real user barge-in', () {
    expect(looksLikeUserBargeIn('стоп'), isTrue);
    expect(looksLikeUserBargeIn('подожди'), isTrue);
    expect(looksLikeUserBargeIn('эту'), isFalse);
    expect(looksLikeUserBargeIn('Динтурз адженс'), isFalse);
    expect(
      looksLikeUserBargeIn('Динтурз адженс', pending: 'динтурзадженс'),
      isTrue,
    );
    expect(looksLikeUserBargeIn('я хочу сказать'), isFalse);
    expect(looksLikeUserBargeIn('я хочу сказать', pending: 'яхочу'), isTrue);
  });

  test('ignores a long self-echo partial with an ASR typo', () {
    const spoken =
        'Ага, понял. Классическая картина: гигабит держится до первого '
        'AX55, а на участке до второго — ровно сотня. Такое «падение до '
        'сотни» почти всегда означает, что линк поднялся как Fast Ethernet.';
    const partial =
        'Ага понял Классическая картина Гигабит держится до первого AX5, '
        'а на участке до второго, ровно сотня. Такое падение до сотни';
    expect(looksLikeSpokenEcho(partial, spoken), isTrue);
    expect(stripLeadingVoiceEcho(partial, [spoken]), '');
    expect(
      stripLeadingVoiceEcho('$partial стоп подожди', [spoken]),
      'стоп подожди',
    );
  });
}
