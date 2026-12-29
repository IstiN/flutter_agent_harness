// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/aiin_voice_stream.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa_voice/fa_voice.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeWs implements AiinWsConnection {
  _FakeWs(this.onMessage);

  final void Function(_FakeWs ws, String message) onMessage;
  final controller = StreamController<dynamic>();
  final added = <String>[];
  var closed = false;

  @override
  Stream<dynamic> get stream => controller.stream;

  @override
  void add(String message) {
    added.add(message);
    onMessage(this, message);
  }

  void emit(Object frame) {
    if (!controller.isClosed) controller.add(frame);
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!controller.isClosed) await controller.close();
  }
}

void main() {
  test('settings aliases route to AIN streaming protocol', () {
    expect(
      isAiinTranscriptionStreamConfig(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'ain/aiin_transcribe',
      ),
      isTrue,
    );
    expect(
      isAiinTranscriptionStreamConfig(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_transcribe',
      ),
      isTrue,
    );
    expect(
      isAiinTranscriptionStreamConfig(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'ain/ain_transcribe_stream',
      ),
      isTrue,
    );
    expect(
      isAiinTtsStreamEndpoint(
        const MediaEndpoint(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain/aiin_speech',
          apiKey: 'test-key',
          fromOverride: true,
        ),
      ),
      isTrue,
    );
    expect(
      isAiinTtsStreamEndpoint(
        const MediaEndpoint(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain/ain_tts',
          apiKey: 'test-key',
          fromOverride: true,
        ),
      ),
      isTrue,
    );
    expect(aiinTtsModelFor('ain/aiin_speech'), 'ain/ain_tts');
    expect(aiinVoiceName('adam'), 'adam');
    expect(aiinVoiceName('Ariel'), 'ariel');
    expect(aiinVoiceName('auto'), 'auto');
    expect(aiinVoiceName('ru'), 'ru');
    expect(aiinVoiceName('en'), 'en');
    expect(aiinVoiceName('ru-RU'), 'ru');
    expect(aiinVoiceName('custom'), 'custom');
    expect(aiinVoiceName(null), 'auto');

    expect(aiinTtsModelFor('aiin/aiin_speech'), 'ain/ain_tts');
    expect(aiinTtsModelFor('ain/ain_tts'), 'ain/ain_tts');
  });

  test('voice transport override forces streaming or non-streaming', () {
    const autoEndpoint = MediaEndpoint(
      providerKind: 'openai-completions',
      baseUrl: 'https://api.aiin.by/v1',
      modelId: 'aiin/aiin_speech',
      apiKey: 'k',
      fromOverride: true,
    );
    expect(useAiinTtsStreamEndpoint(autoEndpoint), isTrue);
    expect(
      useAiinTtsStreamEndpoint(
        const MediaEndpoint(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'aiin/aiin_speech',
          apiKey: 'k',
          fromOverride: true,
          streaming: false,
        ),
      ),
      isFalse,
    );
    expect(
      useAiinTtsStreamEndpoint(
        const MediaEndpoint(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'aiin/aiin_speech',
          apiKey: 'k',
          fromOverride: true,
          streaming: true,
        ),
      ),
      isTrue,
    );
    expect(
      useAiinTranscriptionStreamConfig(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_transcribe',
        streaming: false,
      ),
      isFalse,
    );
    expect(
      useAiinTranscriptionStreamConfig(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_transcribe',
        streaming: true,
      ),
      isTrue,
    );
    const saved = MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://api.aiin.by/v1',
      modelId: 'aiin/aiin_speech',
      streaming: true,
    );
    expect(MediaSlotOverride.fromJson(saved.toJson()).streaming, isTrue);
    const savedOff = MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://api.aiin.by/v1',
      modelId: 'aiin/aiin_speech',
      streaming: false,
    );
    expect(MediaSlotOverride.fromJson(savedOff.toJson()).streaming, isFalse);
  });

  test(
    'AIIN STT streams PCM chunks and returns committed transcript',
    () async {
      Uri? seenUri;
      Map<String, String>? seenHeaders;
      late _FakeWs socket;
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        seenUri = uri;
        seenHeaders = headers;
        socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if ((json['message_type'] ?? json['type']) == 'input_audio_chunk' &&
              json['commit'] == true) {
            ws.emit(jsonEncode({'type': 'partial_transcript', 'text': 'при'}));
            ws.emit(
              jsonEncode({'type': 'committed_transcript', 'text': 'привет'}),
            );
          }
        });
        return socket;
      };
      final pcm = Uint8List.fromList(List<int>.generate(320, (i) => i % 256));
      final wav = encodeWavPcm16(pcm);
      final text = await aiinTranscribeStream(
        wav: wav,
        baseUrl: 'https://api.aiin.by/v1',
        apiKey: 'test-key',
        modelId: 'ain/ain_transcribe_stream',
        language: 'ru',
        connector: connector,
      );
      expect(text, 'привет');
      expect(seenUri!.scheme, 'wss');
      expect(seenUri!.path, '/v1/speech-to-text/realtime');
      expect(seenUri!.queryParameters['audio_format'], 'pcm_16000');
      expect(seenUri!.queryParameters['language_code'], 'ru');
      expect(seenUri!.queryParameters['commit_strategy'], 'manual');
      expect(seenUri!.queryParameters['token'], 'test-key');
      expect(seenHeaders!['xi-api-key'], 'test-key');
      expect(socket.added, isNotEmpty);
      final chunks = socket.added
          .map((m) => jsonDecode(m) as Map<String, dynamic>)
          .where((m) => (m['message_type'] ?? m['type']) == 'input_audio_chunk')
          .toList();
      expect(chunks.last['commit'], isTrue);
      final binary = BytesBuilder();
      for (final chunk in chunks) {
        binary.add(base64Decode(chunk['audio_base_64'] as String));
      }
      expect(binary.takeBytes(), pcm);
      expect(socket.closed, isTrue);
    },
  );

  test(
    'WhisperTranscriber routes AIIN stream model through WebSocket',
    () async {
      late _FakeWs socket;
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if ((json['message_type'] ?? json['type']) == 'input_audio_chunk' &&
              json['commit'] == true) {
            ws.emit(
              jsonEncode({'type': 'committed_transcript', 'text': 'стрим ок'}),
            );
          }
        });
        return socket;
      };
      final transcriber = WhisperTranscriber(
        config: const TranscribeAudioConfig(
          modelId: 'ain/ain_transcribe_stream',
          apiKey: 'test-key',
          baseUrl: 'https://api.aiin.by/v1',
        ),
        ainWsConnector: connector,
      );
      final text = await transcriber.transcribe(
        bytes: encodeWavPcm16(Uint8List(32)),
        filename: 'u.wav',
        language: 'ru',
      );
      expect(text, 'стрим ок');
    },
  );

  test('AIIN TTS streams PCM frames and completes on audio.done', () async {
    Uri? seenUri;
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      seenUri = uri;
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList([1, 2, 3, 4]));
          ws.emit(Uint8List.fromList([5, 6]));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final chunks = await aiinSynthesizeStream(
      text: 'Привет',
      baseUrl: 'https://api.aiin.by/v1',
      apiKey: 'test-key',
      modelId: 'ain/ain_tts',
      voice: 'ru_RU-irina-medium',
      connector: connector,
    ).toList();
    expect(chunks.expand((c) => c).toList(), [1, 2, 3, 4, 5, 6]);
    expect(seenUri!.path, '/v1/text-to-speech/stream');
    expect(seenUri!.queryParameters['token'], 'test-key');
    final types = socket.added
        .map((m) => (jsonDecode(m) as Map<String, dynamic>)['type'])
        .toList();
    expect(types, ['session.update', 'text.delta', 'text.done']);
    final session = jsonDecode(socket.added.first) as Map<String, dynamic>;
    expect((session['session'] as Map)['voice'], 'ru');
    expect((session['session'] as Map)['response_format'], 'pcm');
    expect((session['session'] as Map)['stress_mode'], 'mix');
    expect(session['stress_mode'], 'mix');
    expect(socket.closed, isTrue);
  });

  test('AiinTtsSession reuses one WebSocket across phrases', () async {
    var connects = 0;
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      connects++;
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList([1, 2]));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final session = AiinTtsSession(
      baseUrl: 'https://api.aiin.by/v1',
      apiKey: '[REDACTED:Sensitive-Value]',
      modelId: 'ain/ain_tts',
      connector: connector,
    );
    final first = await session.synthesize('Первая', voice: 'adam').toList();
    final second = await session.synthesize('Вторая', voice: 'adam').toList();
    expect(connects, 1);
    expect(first.expand((chunk) => chunk), [1, 2]);
    expect(second.expand((chunk) => chunk), [1, 2]);
    expect(socket.closed, isFalse);
    final added = socket.added
        .map((message) => jsonDecode(message) as Map<String, dynamic>)
        .toList();
    expect(added.map((json) => json['type']).toList(), [
      'session.update',
      'text.delta',
      'text.done',
      'text.delta',
      'text.done',
    ]);
    expect((added.first['session'] as Map)['voice'], 'adam');
    expect(added[1]['text'], 'Первая');
    expect(added[3]['text'], 'Вторая');
    await session.close();
    expect(socket.closed, isTrue);
  });

  test('AiinTtsSession prewarms the socket and voice before a call', () async {
    var connects = 0;
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      connects++;
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList([1, 2]));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final session = AiinTtsSession(
      baseUrl: 'https://api.aiin.by/v1',
      apiKey: 'test-key',
      modelId: 'ain/ain_tts',
      connector: connector,
    );
    await session.prewarm(voice: 'adam');
    expect(connects, 1);
    expect(socket.closed, isFalse);
    final first = await session.synthesize('Привет', voice: 'adam').toList();
    expect(connects, 1);
    expect(first.expand((chunk) => chunk), [1, 2]);
    final added = socket.added
        .map((message) => jsonDecode(message) as Map<String, dynamic>)
        .toList();
    // Prewarm already sent session.update for this voice; the phrase only
    // sends text.delta/text.done on the warm socket.
    expect(added.map((json) => json['type']).toList(), [
      'session.update',
      'text.delta',
      'text.done',
    ]);
    await session.close();
  });

  test('AiinTtsSession streams live text deltas before text.done', () async {
    var connects = 0;
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      connects++;
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.delta') {
          ws.emit(Uint8List.fromList([1, 2]));
        }
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList([3]));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final session = AiinTtsSession(
      baseUrl: 'https://api.aiin.by/v1',
      apiKey: 'test-key',
      modelId: 'ain/ain_tts',
      connector: connector,
    );
    final turn = session.startLive(voice: 'adam');
    final audio = <int>[];
    final done = turn.audio
        .listen((chunk) => audio.addAll(chunk))
        .asFuture<void>();
    // Deltas arrive before the connection is ready -> buffered, then sent.
    turn.addText('Привет, ');
    turn.addText('мир');
    await Future<void>.delayed(Duration.zero);
    turn.finish();
    await done;
    expect(connects, 1);
    expect(audio, [1, 2, 1, 2, 3]);
    final added = socket.added
        .map((message) => jsonDecode(message) as Map<String, dynamic>)
        .toList();
    expect(added.map((json) => json['type']).toList(), [
      'session.update',
      'text.delta',
      'text.delta',
      'text.done',
    ]);
    expect(added[1]['text'], 'Привет, ');
    expect(added[2]['text'], 'мир');
    expect(session.isIdle, isTrue);
    await session.close();
  });

  test(
    'AiinTtsSession live turn treats timeout as idle: frames keep it alive',
    () async {
      late _FakeWs socket;
      Timer? ticker;
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if (json['type'] == 'text.done') {
            var sent = 0;
            ticker = Timer.periodic(const Duration(milliseconds: 15), (timer) {
              ws.emit(Uint8List.fromList([7]));
              sent++;
              if (sent >= 5) {
                timer.cancel();
                ws.emit(jsonEncode({'type': 'audio.done'}));
              }
            });
          }
        });
        return socket;
      };
      final session = AiinTtsSession(
        baseUrl: 'https://api.aiin.by/v1',
        apiKey: '[REDACTED:Sensitive-Value]',
        modelId: 'ain/ain_tts',
        timeout: const Duration(milliseconds: 40),
        connector: connector,
      );
      final turn = session.startLive(voice: 'adam');
      final chunks = <int>[];
      final done = turn.audio
          .listen((chunk) => chunks.addAll(chunk))
          .asFuture<void>();
      turn.addText('A long five-point answer.');
      turn.finish();
      // Total synthesis is ~75ms — longer than the 40ms watchdog — but
      // audio frames arrive every 15ms, so the watchdog must not fire.
      await done;
      ticker?.cancel();
      expect(chunks, [7, 7, 7, 7, 7]);
      await session.close();
    },
  );

  test(
    'AiinTtsSession reconnects an idle reused socket before next phrase',
    () async {
      var connects = 0;
      final sockets = <_FakeWs>[];
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        connects++;
        final socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if (json['type'] == 'text.done') {
            ws.emit(Uint8List.fromList([5]));
            ws.emit(jsonEncode({'type': 'audio.done'}));
          }
        });
        sockets.add(socket);
        return socket;
      };
      final session = AiinTtsSession(
        baseUrl: 'https://api.aiin.by/v1',
        apiKey: '[REDACTED:Sensitive-Value]',
        modelId: 'ain/ain_tts',
        connector: connector,
        idleReconnectAfter: const Duration(milliseconds: 20),
      );
      expect(await session.synthesize('one').toList(), [
        [5],
      ]);
      expect(connects, 1);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(await session.synthesize('two').toList(), [
        [5],
      ]);
      // The first socket is stale after the idle window: the next phrase uses
      // a fresh connection instead of writing into a server-closed socket.
      expect(connects, 2);
      expect(sockets.first.closed, isTrue);
      expect(sockets.last.closed, isFalse);
      await session.close();
    },
  );

  test('MediaGateway reuses AIIN TTS session across live replies', () async {
    var connects = 0;
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      connects++;
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList(List<int>.filled(48, 3)));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final env = MemoryExecutionEnv();
    final store = MediaModelsStore.inMemory();
    await store.setOverride(
      MediaSlot.audioTts,
      const MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'ain/ain_tts',
        keyless: true,
      ),
    );
    final gateway = MediaGateway(
      env: env,
      fallback: () => const MediaFallback(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'gpt-5',
        apiKey: '',
      ),
      store: store,
      resolveKey: (_) async => 'test-key',
      ainWsConnector: connector,
    );
    await gateway.speakStream(text: 'Раз', liveChunks: true).toList();
    await gateway.speakStream(text: 'Два', liveChunks: true).toList();
    expect(connects, 1);
    expect(socket.closed, isFalse);
    await gateway.closeAiinTtsSession();
    expect(socket.closed, isTrue);
  });

  test(
    'MediaGateway speaks AIIN ain/ain_tts through the stream protocol',
    () async {
      late _FakeWs socket;
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if (json['type'] == 'text.done') {
            ws.emit(Uint8List.fromList(List<int>.filled(480, 7)));
            ws.emit(jsonEncode({'type': 'audio.done'}));
          }
        });
        return socket;
      };
      final env = MemoryExecutionEnv();
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain/ain_tts',
          apiKeyName: 'AIIN_API_KEY',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        resolveKey: (_) async => 'test-key',
        ainWsConnector: connector,
      );
      final chunks = await gateway.speakStream(text: 'Привет').toList();
      expect(chunks, hasLength(1));
      final wav = chunks.single;
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(wav.length, greaterThan(44));
      expect(socket.added, isNotEmpty);
    },
  );

  test(
    'liveChunks buffers a first jitter batch, then yields each AIIN frame',
    () async {
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        return _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if (json['type'] == 'text.done') {
            ws.emit(Uint8List.fromList(List<int>.filled(10000, 1)));
            ws.emit(Uint8List.fromList(List<int>.filled(10000, 2)));
            ws.emit(Uint8List.fromList(List<int>.filled(10000, 3)));
            ws.emit(Uint8List.fromList(List<int>.filled(4000, 4)));
            ws.emit(Uint8List.fromList(List<int>.filled(4000, 5)));
            ws.emit(jsonEncode({'type': 'audio.done'}));
          }
        });
      };
      final env = MemoryExecutionEnv();
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'aiin/aiin_speech',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        resolveKey: (_) async => 'test-key',
        ainWsConnector: connector,
      );
      final chunks = await gateway
          .speakStream(text: 'Привет', liveChunks: true)
          .toList();
      // First three frames (30 000 bytes) clear the 24 KB jitter batch;
      // the remaining frames are yielded immediately as their own WAVs.
      expect(chunks, hasLength(3));
      for (final wav in chunks) {
        expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      }
      expect(chunks[0].length, 44 + 30000);
      expect(chunks[1].length, 44 + 4000);
      expect(chunks[2].length, 44 + 4000);
    },
  );

  test(
    'AIIN live ST session streams PCM while recording and commits',
    () async {
      Uri? seenUri;
      late _FakeWs socket;
      final connector = (Uri uri, {Map<String, String>? headers}) async {
        seenUri = uri;
        socket = _FakeWs((ws, message) {
          final json = jsonDecode(message) as Map<String, dynamic>;
          if (json['message_type'] == 'input_audio_chunk' &&
              json['commit'] == true) {
            ws.emit(
              jsonEncode({
                'message_type': 'partial_transcript',
                'text': 'гото',
              }),
            );
            ws.emit(
              jsonEncode({
                'message_type': 'committed_transcript',
                'text': 'готово',
              }),
            );
          }
        });
        return socket;
      };
      final partials = <String>[];
      final session = await AiinRealtimeStSession.connect(
        baseUrl: 'https://api.aiin.by/v1',
        apiKey: 'test-key',
        language: 'ru',
        modelId: 'aiin/aiin_transcribe',
        connector: connector,
        onPartial: partials.add,
      );
      session.addPcm(Uint8List.fromList(List<int>.filled(4096, 3)));
      session.addPcm(Uint8List.fromList(List<int>.filled(100, 4)));
      final text = await session.finish();
      expect(text, 'готово');
      expect(partials, ['гото']);
      expect(seenUri!.queryParameters['audio_format'], 'pcm_16000');
      expect(seenUri!.queryParameters['language_code'], 'ru');
      final messages = socket.added
          .map((m) => jsonDecode(m) as Map<String, dynamic>)
          .toList();
      expect(messages, hasLength(5));
      expect(messages.take(4).every((m) => m['commit'] == false), isTrue);
      expect(messages.first['message_type'], 'input_audio_chunk');
      expect(
        base64Decode(messages.first['audio_base_64'] as String).length,
        AiinRealtimeStSession.chunkBytes,
      );
      expect(messages.last['commit'], isTrue);
      expect(
        base64Decode(messages.last['audio_base_64'] as String).length,
        100,
      );
      expect(socket.closed, isTrue);
    },
  );

  test(
    'live STT finish times out and closes when server never commits',
    () async {
      late _FakeWs socket;
      final session = await AiinRealtimeStSession.connect(
        baseUrl: 'https://api.aiin.by/v1',
        apiKey: 'test-key',
        modelId: 'ain/ain_transcribe_stream',
        timeout: const Duration(milliseconds: 20),
        connector: (uri, {headers}) async {
          socket = _FakeWs((_, __) {});
          return socket;
        },
      );
      session.addPcm(Uint8List.fromList(List<int>.filled(1024, 1)));
      await expectLater(session.finish(), throwsA(isA<TimeoutException>()));
      expect(socket.closed, isTrue);
    },
  );

  test('batch transcription maps the streaming alias to the batch model', () {
    expect(
      aiinBatchTranscriptionModelId('ain/ain_transcribe_stream'),
      'aiin/aiin_transcribe',
    );
    expect(
      aiinBatchTranscriptionModelId('aiin/aiin_transcribe_stream'),
      'aiin/aiin_transcribe',
    );
    expect(
      aiinBatchTranscriptionModelId('aiin/aiin_transcribe'),
      'aiin/aiin_transcribe',
    );
  });
}
