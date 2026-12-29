import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import '../support/scripted_stream_harness.dart';

final class _FakeSource implements VoiceAudioSource {
  final controller = StreamController<VoiceAudioFrame>.broadcast();
  var started = 0;
  var stopped = 0;

  @override
  Stream<VoiceAudioFrame> get frames => controller.stream;

  @override
  Future<void> start() async => started++;

  @override
  Future<void> stop() async => stopped++;
}

final class _FakeSink implements VoiceAudioSink {
  var cleared = 0;

  @override
  Future<void> play(Uint8List pcm16) async {}

  @override
  Future<void> clear() async => cleared++;
}

final class _FakeStt implements VoiceSttClient {
  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async => '';
}

final class _FakeTts implements VoiceTtsClient {
  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) =>
      const Stream<Uint8List>.empty();
}

void main() {
  late _FakeSource source;
  late _FakeSink sink;
  late String instructions;
  late Agent agent;
  late VoiceAgentMode mode;

  setUp(() {
    source = _FakeSource();
    sink = _FakeSink();
    instructions = '';
    agent = Agent(
      model: testModel,
      systemPrompt: 'base prompt',
      toolRegistry: ToolRegistry(const []),
      streamFunction: FakeStreamFunction([textTurn('ok')]).call,
    );
    mode = VoiceAgentMode(
      agent: agent,
      source: source,
      sink: sink,
      stt: _FakeStt(),
      tts: _FakeTts(),
      steer: (_) {},
      voiceInstructionsLoader: () async => instructions,
    );
  });

  tearDown(() async {
    await mode.dispose();
    await source.controller.close();
  });

  test(
    'start injects the voice prompt + VOICE.md; stop restores base',
    () async {
      instructions = 'Always speak in short sentences.';
      await mode.start();
      expect(mode.active, isTrue);
      expect(source.started, 1);
      expect(agent.state.systemPrompt, contains('live voice agent'));
      for (final tag in const [
        '[neutral]',
        '[excited]',
        '[warm]',
        '[sad]',
        '[serious]',
        '[laugh]',
        '[sigh]',
        '[cry]',
      ]) {
        expect(agent.state.systemPrompt, contains(tag));
      }
      expect(
        agent.state.systemPrompt,
        contains('Always speak in short sentences.'),
      );
      expect(agent.state.systemPrompt, contains('зам+ок'));
      expect(agent.state.systemPrompt, contains('мук+а'));
      expect(agent.state.systemPrompt, contains('Дж+онатан'));
      expect(agent.state.systemPrompt, startsWith('base prompt'));

      await mode.stop();
      expect(mode.active, isFalse);
      expect(agent.state.systemPrompt, 'base prompt');
      expect(source.stopped, 1);
      expect(sink.cleared, greaterThanOrEqualTo(1));
    },
  );

  test('refreshVoiceInstructions picks up newly written VOICE.md', () async {
    await mode.start();
    expect(agent.state.systemPrompt, isNot(contains('new rule')));
    instructions = 'new rule';
    await mode.refreshVoiceInstructions();
    expect(agent.state.systemPrompt, contains('new rule'));
  });

  test('toggle switches voice mode off and back on', () async {
    await mode.toggle();
    expect(mode.active, isTrue);
    await mode.toggle();
    expect(mode.active, isFalse);
    await mode.toggle();
    expect(mode.active, isTrue);
  });

  test('start failure restores the agent prompt', () async {
    final failing = VoiceAgentMode(
      agent: agent,
      source: _FailSource(),
      sink: sink,
      stt: _FakeStt(),
      tts: _FakeTts(),
      steer: (_) {},
      voiceInstructionsLoader: () async => 'rule',
    );
    await expectLater(failing.start(), throwsA(isA<StateError>()));
    expect(failing.active, isFalse);
    expect(agent.state.systemPrompt, 'base prompt');
  });
}

final class _FailSource implements VoiceAudioSource {
  @override
  Stream<VoiceAudioFrame> get frames => const Stream<VoiceAudioFrame>.empty();

  @override
  Future<void> start() async => throw StateError('mic denied');

  @override
  Future<void> stop() async {}
}
