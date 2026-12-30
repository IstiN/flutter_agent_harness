// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

class _RebrandStrings extends FaUiStringsEn {
  const _RebrandStrings();

  @override
  String get settingsAddProvider => 'Hook up a brain';
}

Future<FaUiStrings> _resolve(
  WidgetTester tester, {
  Locale? locale,
  FaUiStrings? scoped,
}) async {
  late FaUiStrings strings;
  final app = MaterialApp(
    locale: locale,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const [Locale('en'), Locale('ru')],
    home: Builder(
      builder: (context) {
        strings = FaUiStrings.of(context);
        return const SizedBox.shrink();
      },
    ),
  );
  await tester.pumpWidget(
    scoped == null ? app : FaUiStringsScope(strings: scoped, child: app),
  );
  return strings;
}

void main() {
  test('forLocale resolves the built-in defaults', () {
    expect(FaUiStrings.forLocale(const Locale('en')), isA<FaUiStringsEn>());
    expect(FaUiStrings.forLocale(const Locale('ru')), isA<FaUiStringsRu>());
    // Unknown locales fall back to English.
    expect(FaUiStrings.forLocale(const Locale('de')), isA<FaUiStringsEn>());
  });

  testWidgets('of(context) follows the ambient locale', (tester) async {
    final en = await _resolve(tester, locale: const Locale('en'));
    expect(en.settingsAddProvider, 'Add provider');
    final ru = await _resolve(tester, locale: const Locale('ru'));
    expect(ru.settingsAddProvider, 'Добавить провайдера');
  });

  testWidgets('a scope overrides the locale defaults', (tester) async {
    final strings = await _resolve(
      tester,
      locale: const Locale('ru'),
      scoped: const _RebrandStrings(),
    );
    expect(strings.settingsAddProvider, 'Hook up a brain');
  });

  test('parameterized strings interpolate', () {
    const strings = FaUiStringsEn();
    expect(strings.settingsDeleteProviderTitle('Acme'), 'Delete Acme?');
    expect(
      strings.settingsProviderModelSummary('gpt-4o', 'OpenRouter'),
      'gpt-4o · OpenRouter',
    );
    expect(
      strings.mediaModelsOverrideSummary('openai.com', 'gpt-image-1'),
      'gpt-image-1 · openai.com',
    );
  });

  test('voice strings carry the English chrome copy (gh-2865)', () {
    const strings = FaUiStringsEn();
    expect(strings.voiceSettingsSpeed, 'Speed');
    expect(strings.voiceSettingsLanguage, 'Language');
    expect(strings.voiceSettingsAutoDetect, 'Auto-detect');
    expect(strings.voiceSettingsModels, 'Voice models');
    expect(strings.voiceSettingsReset, 'Reset');
    expect(strings.voiceSettingsPreviewTooltip, 'Preview voice');
    expect(strings.voiceSettingsDefaultVoice, 'Default');
    expect(strings.voiceChatSectionDescription, isNotEmpty);
    expect(
      strings.voiceCallDetailSubtitle('02:31'),
      'Voice call · 02:31',
    );
    expect(
      strings.voiceLanguageName('auto'),
      'Auto-detect',
    );
    expect(strings.voiceLanguageName('ru'), 'Русский');
    expect(strings.voiceLanguageName('xx'), 'xx');
  });

  test('voice strings carry the pinned Russian glossary (gh-2865)', () {
    const strings = FaUiStringsRu();
    expect(strings.voiceSettingsSpeed, 'Скорость');
    expect(strings.voiceSettingsLanguage, 'Язык');
    expect(strings.voiceSettingsAutoDetect, 'Автоопределение');
    expect(strings.voiceSettingsModels, 'Модели голоса');
    expect(strings.voiceSettingsReset, 'Сбросить');
    expect(strings.voiceSettingsPreviewTooltip, 'Прослушать голос');
    expect(strings.voiceSettingsDefaultVoice, 'По умолчанию');
    expect(strings.voiceChatSectionDescription, isNotEmpty);
    expect(
      strings.voiceCallDetailSubtitle('02:31'),
      'Голосовой звонок · 02:31',
    );
    expect(
      strings.voiceTransportSameAsRouter,
      'Как у голосовой модели маршрутизации',
    );
    expect(strings.voiceTransportTitle, 'Голосовой транспорт');
    expect(strings.voiceTransportAuto, 'Авто');
    expect(strings.voiceTransportStreaming, 'Потоковый');
    expect(strings.voiceTransportNonStreaming, 'Без потока');
  });

  test('live overlay strings resolve per locale (gh-2865)', () {
    const en = FaUiStringsEn();
    const ru = FaUiStringsRu();
    expect(
      en.voiceLiveStateLabel(VoiceTurnState.listening),
      'Listening…',
    );
    expect(en.voiceLiveStateLabel(VoiceTurnState.speaking), 'Speaking');
    expect(
      ru.voiceLiveStateLabel(VoiceTurnState.listening),
      'Слушаю…',
    );
    expect(ru.voiceLiveStateLabel(VoiceTurnState.speaking), 'Говорю');
    expect(ru.voiceLiveStateLabel(VoiceTurnState.idle), 'Ожидание');
    expect(ru.voiceLiveStateLabel(VoiceTurnState.thinking), 'Думаю…');
    expect(en.voiceLiveSemanticsTitle, 'Voice live session');
    expect(ru.voiceLiveSemanticsTitle, 'Голосовая сессия');
    expect(en.voiceLiveVoiceInputSemantics, 'Voice input');
    expect(ru.voiceLiveVoiceInputSemantics, 'Голосовой ввод');
    expect(en.voiceLiveBadge, 'LIVE');
    expect(ru.voiceLiveBadge, 'LIVE');
    expect(en.voiceLiveSetupTitle, 'Voice needs models');
    expect(ru.voiceLiveSetupTitle, 'Голосу нужны модели');
    expect(en.voiceLiveAsrLabel, 'Speech-to-text (ASR)');
    expect(ru.voiceLiveAsrLabel, 'Распознавание речи (ASR)');
    expect(en.voiceLiveAsrAction, 'Choose ASR model');
    expect(ru.voiceLiveAsrAction, 'Выбрать модель ASR');
    expect(en.voiceLiveTtsLabel, 'Text-to-speech (TTS)');
    expect(ru.voiceLiveTtsLabel, 'Синтез речи (TTS)');
    expect(en.voiceLiveTtsAction, 'Choose TTS model');
    expect(ru.voiceLiveTtsAction, 'Выбрать модель TTS');
    expect(en.voiceLiveSettingsTooltip, 'Voice chat settings');
    expect(ru.voiceLiveSettingsTooltip, 'Настройки голосового чата');
    expect(en.voiceLiveEndTooltip, 'End voice chat');
    expect(ru.voiceLiveEndTooltip, 'Завершить голосовой чат');
    expect(en.voiceLiveMuteTooltip, 'Mute');
    expect(ru.voiceLiveMuteTooltip, 'Выключить микрофон');
    expect(en.voiceLiveUnmuteTooltip, 'Unmute');
    expect(ru.voiceLiveUnmuteTooltip, 'Включить микрофон');
    expect(en.voiceLiveChooseModels, 'Choose voice models');
    expect(ru.voiceLiveChooseModels, 'Выберите модели голоса');
    expect(en.voiceLiveSetupBody, isNotEmpty);
    expect(ru.voiceLiveSetupBody, isNotEmpty);
    expect(en.voiceLiveFooterSetup, isNotEmpty);
    expect(ru.voiceLiveFooterSetup, isNotEmpty);
    expect(en.voiceLiveFooterListening, isNotEmpty);
    expect(ru.voiceLiveFooterListening, isNotEmpty);
    expect(en.voiceChatSectionDescription, isNotEmpty);
    expect(ru.voiceChatSectionDescription, isNotEmpty);
  });

  test('composer voice tooltips carry en/ru copy (gh-2865)', () {
    const en = FaChatStringsEn();
    const ru = FaChatStringsRu();
    expect(en.chatVoiceChatStart, 'Start voice chat');
    expect(en.chatVoiceChatOn, 'Voice chat on');
    expect(ru.chatVoiceChatStart, 'Начать голосовой чат');
    expect(ru.chatVoiceChatOn, 'Голосовой чат включён');
  });

  test('a scope overrides the new voice getters too', () {
    const strings = FaUiStringsEn();
    expect(
      const _VoiceRebrandStrings().voiceSettingsSpeed,
      'Warp',
    );
    expect(strings.voiceSettingsSpeed, 'Speed');
  });
}

class _VoiceRebrandStrings extends FaUiStringsEn {
  const _VoiceRebrandStrings();

  @override
  String get voiceSettingsSpeed => 'Warp';
}
