import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'voice chat section shows the AIIN voice catalog outside any session control',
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
      // Per-session voice controls live in the session's voice overlay, never
      // in the shared settings page.
      expect(find.text('This voice agent (session)'), findsNothing);
      expect(find.byKey(const ValueKey('voice-session-picker')), findsNothing);
    },
  );
}
