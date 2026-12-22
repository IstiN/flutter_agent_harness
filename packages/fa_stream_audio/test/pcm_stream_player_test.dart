// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_stream_audio/fa_stream_audio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('fah/stream_audio');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'push') {
            expect(call.arguments, isA<Uint8List>());
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('start, push, drain, setSpeed reach the native channel', () async {
    final player = PcmStreamPlayer(channel: channel);
    await player.start(sampleRate: 24000, channels: 1, speed: 1.25);
    await player.push(Uint8List.fromList([1, 2, 3, 4]));
    await player.setSpeed(2.0);
    await player.drain();
    await player.stop();
    expect(calls.map((c) => c.method).toList(), [
      'start',
      'push',
      'setSpeed',
      'drain',
      'stop',
    ]);
    expect((calls.first.arguments as Map)['speed'], 1.25);
    expect((calls[2].arguments as Map)['speed'], 2.0);
  });

  test(
    'missing native channel maps to StreamAudioUnavailableException',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      final player = PcmStreamPlayer(channel: channel);
      await expectLater(
        player.start(),
        throwsA(isA<StreamAudioUnavailableException>()),
      );
    },
  );
}
