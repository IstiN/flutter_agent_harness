import 'dart:io';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  group('VoicePcmFramer', () {
    test('emits complete frames and carries a partial remainder', () {
      final framer = VoicePcmFramer(frameBytes: 4);
      expect(framer.add([1, 2, 3]), isEmpty);
      final first = framer.add([4, 5, 6, 7, 8, 9, 10]);
      expect(first, hasLength(2));
      expect(first[0], [1, 2, 3, 4]);
      expect(first[1], [5, 6, 7, 8]);
      final second = framer.add([11, 12]);
      expect(second, hasLength(1));
      expect(second.single, [9, 10, 11, 12]);
    });

    test('clear drops a partial frame', () {
      final framer = VoicePcmFramer(frameBytes: 4);
      expect(framer.add([1, 2]), isEmpty);
      framer.clear();
      expect(framer.add([3, 4]), isEmpty);
      expect(framer.add([5, 6]).single, [3, 4, 5, 6]);
    });
  });

  group('createCliVoiceAudioEdge', () {
    test('returns null off macOS without probing tools', () async {
      expect(await createCliVoiceAudioEdge(isMacOS: false), isNull);
    });

    test('returns null when ffmpeg or ffplay is missing', () async {
      expect(
        await createCliVoiceAudioEdge(
          isMacOS: true,
          hasTool: (_) async => false,
        ),
        isNull,
      );
      expect(
        await createCliVoiceAudioEdge(
          isMacOS: true,
          hasTool: (tool) async => tool == 'ffmpeg',
        ),
        isNull,
      );
      expect(
        await createCliVoiceAudioEdge(
          isMacOS: true,
          hasTool: (tool) async => tool == 'ffplay',
        ),
        isNull,
      );
    });

    test('creates an edge when both tools are present', () async {
      final edge = await createCliVoiceAudioEdge(
        isMacOS: true,
        hasTool: (_) async => true,
      );
      expect(edge, isNotNull);
      expect(edge!.source, isNotNull);
      expect(edge.sink, isNotNull);
      await edge.source.stop();
    });
  });

  test('platform default follows Platform.isMacOS', () async {
    if (!Platform.isMacOS) {
      expect(await createCliVoiceAudioEdge(), isNull);
    }
  });
}
