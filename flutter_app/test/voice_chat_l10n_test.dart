// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// gh-2865 AC4/AC1: every Voice Chat chrome key the panel/chrome need exists
/// in BOTH arb files, carries the pinned Russian glossary, and every
/// placeholder in en matches ru (the l10n_guard parity test covers en↔ru
/// key-set equality in general; this file pins the Voice Chat surface
/// specifically so a dropped or emptied key fails loudly).
void main() {
  final en =
      json.decode(File('lib/l10n/app_en.arb').readAsStringSync())
          as Map<String, dynamic>;
  final ru =
      json.decode(File('lib/l10n/app_ru.arb').readAsStringSync())
          as Map<String, dynamic>;

  /// Key → pinned Russian value (ticket glossary).
  const ruGlossary = <String, String>{
    'voiceChatAgentsHeading': 'ГОЛОСОВЫЕ АГЕНТЫ',
    'voiceChatAgentsTitle': 'Голосовые агенты',
    'voiceChatEmptyBody':
        'Начните голосовой звонок из любого чата — он откроется здесь как '
            'отдельный голосовой агент, привязанный к этой сессии.',
    'voiceChatStatusNeedsModels': 'Нужны модели',
    'voiceChatStatusIdle': 'Ожидание',
    'voiceChatStatusPaused': 'Пауза',
    'voiceChatStatusRunningTool': 'Выполняется {tool}…',
    'voiceChatStatusInCall': 'В звонке',
    'voiceChatStatusStarting': 'Запуск…',
    'voiceChatStatusListening': 'Слушаю…',
    'voiceChatStatusThinking': 'Думаю…',
    'voiceChatStatusSpeaking': 'Говорю',
    'voiceChatYou': 'Вы',
    'voiceChatYouToAgent': 'Вы → {agent}',
    'voiceChatTranscriptEmpty':
        'Здесь появится транскрипт звонка — общий диалог всех голосовых '
            'агентов.',
    'voiceChatSharedTranscript': 'Общий транскрипт',
    'voiceChatSharedTranscriptSubtitle': 'Все голосовые агенты в этом звонке',
    'voiceChatRecentSessionsHeading': 'НЕДАВНИЕ ГОЛОСОВЫЕ СЕССИИ',
    'voiceChatToolLabel': 'Инструмент',
    'voiceChatToolRunningLabel': 'Выполняется инструмент',
    'voiceChatToolFailedLabel': 'Ошибка инструмента',
    'voiceChatVoiceModelsMenu': 'Модели голоса',
  };

  /// Key → English value (identical to today's hardcoded literals, UC-5).
  const enValues = <String, String>{
    'voiceChatAgentsHeading': 'VOICE AGENTS',
    'voiceChatAgentsTitle': 'Voice agents',
    'voiceChatStatusNeedsModels': 'Needs models',
    'voiceChatStatusIdle': 'Idle',
    'voiceChatStatusPaused': 'Paused',
    'voiceChatStatusRunningTool': 'Running {tool}…',
    'voiceChatStatusInCall': 'In call',
    'voiceChatStatusStarting': 'Starting…',
    'voiceChatStatusListening': 'Listening…',
    'voiceChatStatusThinking': 'Thinking…',
    'voiceChatStatusSpeaking': 'Speaking',
    'voiceChatYou': 'You',
    'voiceChatYouToAgent': 'You → {agent}',
    'voiceChatSharedTranscript': 'Shared transcript',
    'voiceChatSharedTranscriptSubtitle': 'All voice agents in this call',
    'voiceChatRecentSessionsHeading': 'RECENT VOICE SESSIONS',
    'voiceChatToolLabel': 'Tool',
    'voiceChatToolRunningLabel': 'Running tool',
    'voiceChatToolFailedLabel': 'Tool failed',
    'voiceChatVoiceModelsMenu': 'Voice models',
  };

  group('voice chat arb keys (gh-2865)', () {
    test('every key exists in en and ru with a non-empty value', () {
      final missing = <String>[];
      final empty = <String>[];
      for (final key in ruGlossary.keys) {
        if (!en.containsKey(key) || !ru.containsKey(key)) missing.add(key);
        final enValue = en[key];
        final ruValue = ru[key];
        if (enValue is! String || enValue.isEmpty) empty.add('en/$key');
        if (ruValue is! String || ruValue.isEmpty) empty.add('ru/$key');
      }
      expect(missing, isEmpty, reason: 'keys missing from an arb file');
      expect(empty, isEmpty, reason: 'empty arb values');
    });

    test('ru values carry the pinned glossary', () {
      final drifted = <String>[];
      for (final entry in ruGlossary.entries) {
        if (ru[entry.key] != entry.value) {
          drifted.add('${entry.key}: ${ru[entry.key]}');
        }
      }
      expect(drifted, isEmpty, reason: 'ru values drifted from the glossary');
    });

    test('en values match the previously hardcoded literals', () {
      final drifted = <String>[];
      for (final entry in enValues.entries) {
        if (en[entry.key] != entry.value) {
          drifted.add('${entry.key}: ${en[entry.key]}');
        }
      }
      expect(drifted, isEmpty, reason: 'en values drifted from UC-5 literals');
    });

    test('placeholder keys declare typed placeholders in the template', () {
      for (final key in ['voiceChatStatusRunningTool', 'voiceChatYouToAgent']) {
        final meta = en['@$key'];
        expect(meta, isA<Map>(), reason: 'missing @$key metadata');
        final placeholders = (meta! as Map)['placeholders'];
        expect(placeholders, isA<Map>(), reason: 'missing placeholders @$key');
      }
    });
  });
}
