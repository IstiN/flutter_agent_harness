import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

Map<String, Object?> _profile(Object transcription) => {
  'productId': 'aiin',
  'displayName': 'AIIN',
  'description': 'test',
  'brandAssets': const {'icon192': 'icon.png'},
  'themePackId': 'aiin',
  'authEndpoint': 'https://auth.aiin.by',
  'apiEndpoint': 'https://api.aiin.by',
  'driveEndpoint': 'https://api.aiin.by',
  'sessionEndpoint': 'https://api.aiin.by',
  'oauthCallback': 'https://www.aiin.by/oauth',
  'legalLinks': const <String, String>{},
  'featureFlags': const <String>[],
  'hostConnection': {
    'name': 'AIIN',
    'baseUrl': 'https://api.aiin.by/v1',
    'sessionBridge': const {'storage': 'localStorage', 'key': 'session'},
    'defaultModel': 'aiin/aiin_flash',
    'mediaSlots': {'transcription': transcription},
  },
};

void main() {
  test('product accepts transcription wire and defaults legacy slots', () {
    final config = FaProductConfig.fromJson(
      _profile(const {
        'model': 'aiin/aiin_transcribe',
        'wire': 'chatCompletionsAudio',
      }),
    );
    expect(
      config.hostConnection!.mediaSlots['transcription']!.wire,
      TranscriptionWire.chatCompletionsAudio,
    );
    final legacy = FaProductConfig.fromJson(
      _profile(const {'model': 'whisper-1'}),
    );
    expect(
      legacy.hostConnection!.mediaSlots['transcription']!.wire,
      TranscriptionWire.whisperMultipart,
    );
  });

  test('product rejects unknown wire and wire on non-transcription slots', () {
    for (final wire in ['websocket', null]) {
      expect(
        () => FaProductConfig.fromJson(_profile({'model': 'x', 'wire': wire})),
        throwsFormatException,
      );
    }
    final json = _profile(const {'model': 'x'});
    ((json['hostConnection'] as Map)['mediaSlots'] as Map)['vision'] = {
      'model': 'x',
      'wire': 'chatCompletionsAudio',
    };
    expect(() => FaProductConfig.fromJson(json), throwsFormatException);
  });

  test('models slot YAML propagates and round-trips the wire', () {
    final config = MediaSlotModelConfig.fromYaml(
      loadYaml('''
providerKind: openai-completions
baseUrl: https://api.aiin.by/v1
modelId: aiin/aiin_transcribe
wire: chatCompletionsAudio
'''),
      slot: 'transcription',
    );
    expect(config.wire, TranscriptionWire.chatCompletionsAudio);
    final yaml = StringBuffer();
    config.writeYaml(yaml, '  ');
    expect(yaml.toString(), contains('wire: "chatCompletionsAudio"'));
  });
}
