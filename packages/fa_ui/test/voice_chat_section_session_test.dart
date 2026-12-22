import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'voice chat section loads AIIN voices and stores per-session pick',
    (tester) async {
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain/ain_tts',
          voice: 'auto',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VoiceChatSection(
              mediaStore: store,
              sessionId: 'sess-1',
              voicePresetsFetcher:
                  ({required baseUrl, required modelId}) async => const [
                    FaVoicePreset(id: 'auto', label: 'Auto'),
                    FaVoicePreset(id: 'maya', label: 'Maya'),
                  ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-card-maya')), findsOneWidget);
      expect(find.text('This voice agent (session)'), findsOneWidget);
      expect(store.voiceSessionSettings('sess-1'), isNull);

      final picker = tester.widget<FaVoicePresetPicker>(
        find.byKey(const ValueKey('voice-session-picker')),
      );
      picker.onChanged('maya');
      await tester.pumpAndSettle();
      expect(store.voiceSessionSettings('sess-1')!.voice, 'maya');
      expect(find.text('Use global defaults'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('voice-session-reset')));
      await tester.pumpAndSettle();
      expect(store.voiceSessionSettings('sess-1'), isNull);
    },
  );
}
