// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2865 AC3: the fa_ui voice surfaces — settings popover, voice-chat
/// settings section, media-slot voice transport, recorded-call detail page
/// and the chat composer's voice-chat tooltips — resolve their copy through
/// `FaUiStrings`/`FaChatStrings`: Russian under `Locale('ru')`, English
/// under `Locale('en')`.
library;

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

Widget _app(Locale locale, Widget home) => MaterialApp(
  locale: locale,
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  supportedLocales: const [Locale('en'), Locale('ru')],
  home: Scaffold(body: home),
);

MediaModelsStore _store({String? voice}) {
  final store = MediaModelsStore.inMemory();
  store.setOverride(
    MediaSlot.audioTts,
    MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://speech.example/v1',
      // No local catalog for this id → the section shows the Default card.
      modelId: 'unknown-tts',
      voice: voice,
    ),
  );
  return store;
}

void main() {
  group('FaVoiceSettingsPopover (gh-2865)', () {
    Future<void> pumpPopover(WidgetTester tester, Locale locale) async {
      await tester.pumpWidget(
        _app(
          locale,
          SizedBox(
            width: 420,
            child: FaVoiceSettingsPopover(
              presets: const [
                FaVoicePreset(id: 'maya', label: 'Maya', sampleUrl: 'x.mp3'),
              ],
              voice: 'maya',
              voiceSpeed: 1.2,
              voiceLanguage: 'auto',
              onVoiceChanged: (_) {},
              onVoiceSpeedChanged: (_) {},
              onVoiceLanguageChanged: (_) {},
              onReset: () {},
              onOpenModels: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('ru renders the Russian labels', (tester) async {
      await pumpPopover(tester, const Locale('ru'));
      expect(find.text('Скорость'), findsOneWidget);
      expect(find.text('Язык'), findsOneWidget);
      expect(find.text('Автоопределение'), findsOneWidget);
      expect(find.text('Модели голоса'), findsOneWidget);
      expect(find.text('Сбросить'), findsOneWidget);
      expect(find.text('Speed'), findsNothing);
      expect(find.text('Reset'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Прослушать голос',
        ),
        findsOneWidget,
      );
    });

    testWidgets('en keeps the English labels', (tester) async {
      await pumpPopover(tester, const Locale('en'));
      expect(find.text('Speed'), findsOneWidget);
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Auto-detect'), findsOneWidget);
      expect(find.text('Voice models'), findsOneWidget);
      expect(find.text('Reset'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Preview voice',
        ),
        findsOneWidget,
      );
    });
  });

  group('VoiceChatSection (gh-2865)', () {
    Future<void> pumpSection(WidgetTester tester, Locale locale) async {
      final store = _store();
      await tester.pumpWidget(
        _app(
          locale,
          SingleChildScrollView(
            child: MediaModelsScope(
              store: store,
              child: const VoiceChatSection(mediaStore: null),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('ru renders the Russian section copy', (tester) async {
      await pumpSection(tester, const Locale('ru'));
      expect(find.text('Голосовой чат'), findsOneWidget);
      expect(find.textContaining('Живой сабагент'), findsOneWidget);
      expect(find.text('Скорость'), findsOneWidget);
      expect(find.text('Язык'), findsOneWidget);
      expect(find.text('Автоопределение'), findsOneWidget);
      expect(find.text('Speed'), findsNothing);
    });

    testWidgets('en keeps the English section copy', (tester) async {
      await pumpSection(tester, const Locale('en'));
      expect(find.text('Voice chat'), findsOneWidget);
      expect(find.textContaining('live voice-chat subagent'), findsOneWidget);
      expect(find.text('Speed'), findsOneWidget);
      expect(find.text('Language'), findsOneWidget);
      expect(find.text('Auto-detect'), findsOneWidget);
    });
  });

  group('media slot voice transport (gh-2865)', () {
    Future<void> pumpTransport(WidgetTester tester, Locale locale) async {
      await tester.pumpWidget(
        _app(
          locale,
          const MediaSlotModelPage(
            slot: MediaSlot.audioTts,
            provider: ProviderPreset.openrouter,
            modelsFetcher: _someModels,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('ru renders the Russian transport copy', (tester) async {
      await pumpTransport(tester, const Locale('ru'));
      expect(find.text('Голосовой транспорт'), findsOneWidget);
      expect(find.text('Авто'), findsOneWidget);
      expect(find.text('Потоковый'), findsOneWidget);
      expect(find.text('Без потока'), findsOneWidget);
      expect(find.textContaining('«Авто» выбирает'), findsOneWidget);
      expect(find.text('Voice transport'), findsNothing);
    });

    testWidgets('en keeps the English transport copy', (tester) async {
      await pumpTransport(tester, const Locale('en'));
      expect(find.text('Voice transport'), findsOneWidget);
      expect(find.text('Auto'), findsOneWidget);
      expect(find.text('Streaming'), findsOneWidget);
      expect(find.text('Non-streaming'), findsOneWidget);
      expect(
        find.textContaining('Auto picks the AIIN WebSocket'),
        findsOneWidget,
      );
    });
  });

  group('FaVoiceCallDetailPage (gh-2865)', () {
    Future<void> pumpDetail(WidgetTester tester, Locale locale) async {
      await tester.pumpWidget(
        _app(
          locale,
          FaVoiceCallDetailPage(
            card: const FaVoiceCallCard(
              title: 'Demo call',
              duration: Duration(seconds: 76),
              transcript: [
                FaVoiceCallTurn(role: 'user', text: 'привет'),
                FaVoiceCallTurn(role: 'assistant', text: 'привет!'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('ru renders the Russian subtitle', (tester) async {
      await pumpDetail(tester, const Locale('ru'));
      expect(find.text('Голосовой звонок · 01:16'), findsOneWidget);
      expect(find.text('Voice call · 01:16'), findsNothing);
    });

    testWidgets('en keeps the English subtitle', (tester) async {
      await pumpDetail(tester, const Locale('en'));
      expect(find.text('Voice call · 01:16'), findsOneWidget);
    });
  });

  group('ChatComposer voice tooltips (gh-2865)', () {
    Future<void> pumpComposer(
      WidgetTester tester,
      Locale locale, {
      required bool active,
    }) async {
      await tester.pumpWidget(
        _app(
          locale,
          Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposer(
              service: _RecordingChatService(),
              autofocus: false,
              onVoiceChat: () {},
              voiceChatActive: active,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('ru renders the Russian tooltips', (tester) async {
      await pumpComposer(tester, const Locale('ru'), active: false);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Начать голосовой чат',
        ),
        findsAtLeastNWidgets(1),
      );
      await pumpComposer(tester, const Locale('ru'), active: true);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Голосовой чат включён',
        ),
        findsOneWidget,
      );
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Start voice chat',
        ),
        findsNothing,
      );
    });

    testWidgets('en keeps the English tooltips', (tester) async {
      await pumpComposer(tester, const Locale('en'), active: false);
      expect(
        find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Start voice chat',
        ),
        findsAtLeastNWidgets(1),
      );
    });
  });
}

Future<
  (List<String>, Map<String, int>, Map<String, int>, Map<String, List<String>>)
>
_someModels(String baseUrl, {required String apiKey}) async => (
  ['m-1'],
  const <String, int>{},
  const <String, int>{},
  const <String, List<String>>{},
);

final class _RecordingChatService extends FakeChatService {}
