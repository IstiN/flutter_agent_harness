import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData.dark(useMaterial3: true),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('renders states, transcript, answer, error and callbacks', (
    tester,
  ) async {
    var closed = 0;
    var mic = 0;
    var muted = 0;
    await tester.pumpWidget(
      _host(
        FaVoiceLiveOverlay(
          state: VoiceTurnState.listening,
          transcript: 'hello agent',
          assistantText: 'working on it',
          error: 'microphone denied',
          meterLevel: 0.6,
          onClose: () => closed++,
          onMicTap: () => mic++,
          onMute: () => muted++,
        ),
      ),
    );
    expect(find.text('Listening…'), findsOneWidget);
    expect(find.text('LIVE'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-live-transcript')), findsOneWidget);
    expect(find.text('“hello agent”'), findsOneWidget);
    expect(find.text('working on it'), findsOneWidget);
    expect(find.text('microphone denied'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('voice-live-close')));
    await tester.tap(find.byKey(const ValueKey('voice-live-mic')));
    await tester.tap(find.byKey(const ValueKey('voice-live-mute')));
    expect(closed, 1);
    expect(mic, 1);
    expect(muted, 1);
    await tester.pumpWidget(
      _host(
        FaVoiceLiveOverlay(
          state: VoiceTurnState.speaking,
          muted: true,
          compact: true,
          onMute: () {},
        ),
      ),
    );
    expect(find.text('Speaking'), findsOneWidget);
    expect(find.text('LIVE'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-live-waveform')), findsNothing);
    await tester.pumpWidget(
      _host(const FaVoiceLiveOverlay(state: VoiceTurnState.thinking)),
    );
    expect(find.text('Thinking…'), findsOneWidget);
    await tester.pumpWidget(
      _host(const FaVoiceLiveOverlay(state: VoiceTurnState.idle)),
    );
    expect(find.text('Idle'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-live-error')), findsNothing);
  });

  testWidgets('waveform painter repaints only when inputs change', (
    tester,
  ) async {
    const a = FaVoiceWaveformPainter(level: 0.2, color: Colors.teal);
    const b = FaVoiceWaveformPainter(level: 0.2, color: Colors.teal);
    const c = FaVoiceWaveformPainter(level: 0.9, color: Colors.teal);
    const d = FaVoiceWaveformPainter(
      level: 0.2,
      color: Colors.teal,
      phase: 0.4,
    );
    expect(a.shouldRepaint(b), isFalse);
    expect(a.shouldRepaint(c), isTrue);
    expect(a.shouldRepaint(d), isTrue);
    await tester.pumpWidget(_host(const CustomPaint(painter: a)));
  });
  testWidgets('setup state offers ASR/TTS model pickers', (tester) async {
    var asr = 0;
    var tts = 0;
    var models = 0;    await tester.pumpWidget(
      _host(
        FaVoiceLiveOverlay(
          state: VoiceTurnState.idle,
          needsAsrModel: true,
          needsTtsModel: true,
          onChooseAsrModel: () => asr++,
          onChooseTtsModel: () => tts++,
          onChooseModels: () => models++,
          onMicTap: () {},
        ),
      ),
    );
    expect(find.text('Choose voice models'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-live-setup')), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-live-waveform')), findsNothing);
    expect(find.byKey(const ValueKey('voice-live-mic')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('voice-live-choose-asr')));
    await tester.tap(find.byKey(const ValueKey('voice-live-choose-tts')));
    await tester.tap(find.byKey(const ValueKey('voice-live-models')));
    expect(asr, 1);
    expect(tts, 1);
    expect(models, 1);
  });

  testWidgets('per-session voice and speed controls live in the gear popover', (
    tester,
  ) async {
    var pickedVoice = '';
    var pickedSpeed = 0.0;
    var pickedLanguage = '';
    var reset = 0;
    await tester.pumpWidget(
      _host(
        FaVoiceLiveOverlay(
          state: VoiceTurnState.listening,
          voicePresets: const [
            FaVoicePreset(id: 'auto', label: 'Auto', trait: 'Automatic'),
            FaVoicePreset(id: 'maya', label: 'Maya', trait: 'Warm & friendly'),
          ],
          voice: 'auto',
          voiceSpeed: 1.0,
          voiceLanguage: 'auto',
          onChooseModels: () {},
          onVoiceChanged: (voice) => pickedVoice = voice,
          onVoiceSpeedChanged: (speed) => pickedSpeed = speed,
          onVoiceLanguageChanged: (language) => pickedLanguage = language,
          onResetVoiceSettings: () => reset++,
        ),
      ),
    );
    // Nothing inline: the bar stays lean until the gear opens the popover.
    expect(find.byKey(const ValueKey('voice-live-voice-speed')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('voice-live-models')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('voice-live-voice-settings')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('voice-live-voice-maya')));
    expect(pickedVoice, 'maya');
    final slider = tester.widget<Slider>(
      find.byKey(const ValueKey('voice-live-voice-speed')),
    );
    slider.onChanged!(1.5);
    expect(pickedSpeed, 1.5);
    expect(find.text('1.0x'), findsOneWidget);
    final language = tester.widget<DropdownButton<String>>(
      find.byKey(const ValueKey('voice-live-voice-language')),
    );
    language.onChanged!('ru');
    expect(pickedLanguage, 'ru');
    await tester.tap(find.byKey(const ValueKey('voice-live-voice-reset')));
    expect(reset, 1);
  });

  testWidgets('ru locale renders Russian labels and semantics (gh-2865)', (
    tester,
  ) async {
    Future<void> pumpRu(Widget child) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ru'),
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          supportedLocales: const [Locale('en'), Locale('ru')],
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(body: Center(child: child)),
        ),
      );
    }

    await pumpRu(
      FaVoiceLiveOverlay(
        state: VoiceTurnState.listening,
        onMicTap: () {},
        onMute: () {},
        onClose: () {},
        onChooseModels: () {},
      ),
    );
    expect(find.text('Слушаю…'), findsOneWidget);
    expect(find.text('LIVE'), findsOneWidget);
    expect(find.text('Выберите модели голоса'), findsNothing);
    // English leak audit: none of today's English chrome labels remain.
    expect(find.text('Listening…'), findsNothing);
    expect(find.text('Voice live session'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Semantics &&
            w.properties.label == 'Голосовая сессия',
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Голосовой ввод',
      ),
      findsOneWidget,
    );

    await pumpRu(
      FaVoiceLiveOverlay(
        state: VoiceTurnState.idle,
        needsAsrModel: true,
        needsTtsModel: true,
        onChooseAsrModel: () {},
        onChooseTtsModel: () {},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Выберите модели голоса'), findsOneWidget);
    expect(find.text('Голосу нужны модели'), findsOneWidget);
    expect(find.text('Распознавание речи (ASR)'), findsOneWidget);
    expect(find.text('Выбрать модель ASR'), findsOneWidget);
    expect(find.text('Синтез речи (TTS)'), findsOneWidget);
    expect(find.text('Выбрать модель TTS'), findsOneWidget);
    expect(find.text('Choose ASR model'), findsNothing);
    expect(find.text('Voice needs models'), findsNothing);
  });

  testWidgets('en locale keeps the existing chrome labels (gh-2865)', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('en'), Locale('ru')],
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: Center(
            child: FaVoiceLiveOverlay(
              state: VoiceTurnState.listening,
              onMicTap: () {},
              onMute: () {},
              onClose: () {},
              onChooseModels: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('Listening…'), findsOneWidget);
    expect(find.text('Слушаю…'), findsNothing);
  });
}
