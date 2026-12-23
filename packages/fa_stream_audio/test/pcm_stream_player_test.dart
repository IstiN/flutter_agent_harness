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
            final args = call.arguments as Map;
            expect(args['pcm'], isA<Uint8List>());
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
    await player.pause();
    await player.resume();
    await player.setSpeed(2.0);
    await player.drain();
    await player.stop();
    expect(calls.map((c) => c.method).toList(), [
      'start',
      'push',
      'pause',
      'resume',
      'setSpeed',
      'drain',
      'stop',
    ]);
    expect((calls.first.arguments as Map)['speed'], 1.25);
    expect((calls.first.arguments as Map)['streamId'], 'default');
    expect((calls[1].arguments as Map)['streamId'], 'default');
    expect((calls[2].arguments as Map)['streamId'], 'default');
    expect((calls[3].arguments as Map)['streamId'], 'default');
    expect((calls[4].arguments as Map)['speed'], 2.0);
    expect((calls[5].arguments as Map)['streamId'], 'default');
    expect((calls[6].arguments as Map)['streamId'], 'default');
  });

  test('setVolume reaches the native channel with the stream id', () async {
    final player = PcmStreamPlayer(channel: channel, streamId: 'voice-v');
    await player.start();
    await player.setVolume(0.35);
    expect(calls.map((c) => c.method).toList(), ['start', 'setVolume']);
    final args = calls.last.arguments as Map;
    expect(args['streamId'], 'voice-v');
    expect(args['volume'], 0.35);
  });

  test('separate players send independent stream ids', () async {
    final a = PcmStreamPlayer(channel: channel, streamId: 'voice-a');
    final b = PcmStreamPlayer(channel: channel, streamId: 'voice-b');
    await a.start();
    await b.start();
    await a.push(Uint8List.fromList([1, 2]));
    await b.push(Uint8List.fromList([3, 4]));
    await a.stop();
    await b.stop();
    final streamIds = [
      for (final call in calls) (call.arguments as Map)['streamId'],
    ];
    expect(streamIds, [
      'voice-a',
      'voice-b',
      'voice-a',
      'voice-b',
      'voice-a',
      'voice-b',
    ]);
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

  test('pcmPayloadFromChunk strips the WAV header from streamed chunks', () {
    final raw = Uint8List.fromList(List<int>.generate(64, (i) => i));
    final wav = BytesBuilder()
      ..add([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0])
      ..add([0x57, 0x41, 0x56, 0x45])
      ..add([0x66, 0x6D, 0x74, 0x20, 16, 0, 0, 0])
      ..add(List<int>.filled(16, 0))
      ..add([0x64, 0x61, 0x74, 0x61, 64, 0, 0, 0])
      ..add(raw);
    expect(pcmPayloadFromChunk(wav.takeBytes()), raw);
    expect(pcmPayloadFromChunk(raw), raw);
  });
}
