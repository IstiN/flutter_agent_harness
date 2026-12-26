import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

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

AgentCli _cli(
  FakeCliIO io,
  StreamFunction fn, {
  VoiceCliAudioEdgeFactory? voiceAudioFactory,
  MemoryExecutionEnv? env,
}) => AgentCli(
  config: AgentCliConfig(
    model: testModel,
    apiKey: '[REDACTED:Sensitive-Value]',
    env: env ?? MemoryExecutionEnv(cwd: '/work'),
    sessionRoot: '/sessions',
    voiceAudioFactory: voiceAudioFactory,
  ),
  io: io,
  streamFunction: fn,
);

void main() {
  late FakeCliIO io;
  setUp(() => io = FakeCliIO());
  tearDown(() => io.close());

  test('/voice reports a missing audio backend', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final run = _cli(io, fake.call).run();
    io.sendLine('/voice');
    await io.out.waitUntilContains('[voice] audio backend unavailable');
    io.sendLine('/exit');
    await run;
  });

  test('/voice starts and stops a live session with a fake edge', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final source = _FakeSource();
    final sink = _FakeSink();
    final run = _cli(
      io,
      fake.call,
      voiceAudioFactory: () async =>
          VoiceCliAudioEdge(source: source, sink: sink),
    ).run();
    io.sendLine('/voice');
    await io.out.waitUntilContains('[voice] live');
    expect(source.started, 1);
    io.sendLine('/voice stop');
    await io.out.waitUntilContains('[voice] stopped');
    expect(source.stopped, 1);
    expect(sink.cleared, greaterThanOrEqualTo(1));
    io.sendLine('/exit');
    await run;
  });

  test('/voice stop when inactive is explicit', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final run = _cli(io, fake.call).run();
    io.sendLine('/voice stop');
    await io.out.waitUntilContains('[voice] no active voice session');
    io.sendLine('/exit');
    await run;
  });

  test('/voice on/off and bare toggle switch the active agent', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final source = _FakeSource();
    final sink = _FakeSink();
    final env = MemoryExecutionEnv(cwd: '/work');
    await env.writeFile('/work/VOICE.md', 'Always call me Captain.');
    final cli = _cli(
      io,
      fake.call,
      env: env,
      voiceAudioFactory: () async =>
          VoiceCliAudioEdge(source: source, sink: sink),
    );
    final run = cli.run();
    io.sendLine('/voice on');
    await io.out.waitUntilContains('[voice] live');
    expect(cli.voiceLiveActive, isTrue);
    expect(cli.agent.state.systemPrompt, contains('Always call me Captain.'));
    expect(cli.agent.state.systemPrompt, contains('live voice agent'));

    io.sendLine('/voice off');
    await io.out.waitUntilContains('[voice] stopped');
    expect(cli.voiceLiveActive, isFalse);
    expect(
      cli.agent.state.systemPrompt,
      isNot(contains('live voice agent')),
    );
    expect(
      cli.agent.state.systemPrompt,
      contains('Always call me Captain.'),
    );

    io.sendLine('/voice');
    await io.out.waitUntilContains('[voice] listening');
    expect(cli.voiceLiveActive, isTrue);
    io.sendLine('/voice');
    await io.out.waitUntilContains('[voice] stopped');
    expect(cli.voiceLiveActive, isFalse);

    io.sendLine('/voice on');
    await io.out.waitUntilContains('[voice] listening');
    io.sendLine('/voice on');
    await io.out.waitUntilContains('already active');
    io.sendLine('/voice off');
    await io.out.waitUntilContains('[voice] stopped');
    io.sendLine('/voice bogus');
    await io.out.waitUntilContains('[voice] usage');
    io.sendLine('/exit');
    await run;
  });

  test('event formatter maps every voice event to its CLI line', () {
    expect(
      voiceCliEventLine(const VoiceLiveStateEvent(VoiceTurnState.listening)),
      '[voice] listening',
    );
    expect(
      voiceCliEventLine(const VoiceLiveSpeechStartedEvent()),
      '[voice] speech detected',
    );
    expect(
      voiceCliEventLine(const VoiceLiveTranscriptEvent('hi')),
      '[voice] you: hi',
    );
    expect(voiceCliEventLine(const VoiceLiveAssistantDeltaEvent('x')), isNull);
    expect(
      voiceCliEventLine(const VoiceLiveBargeInEvent()),
      contains('barge-in'),
    );
    expect(
      voiceCliEventLine(const VoiceLiveErrorEvent('boom')),
      '[voice] error: boom',
    );
  });
}
