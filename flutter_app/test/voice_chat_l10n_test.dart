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

  group('G1 — generic ru translation gate (gh-2865 AC8)', () {
    // Keys whose Russian value is byte-identical to the English value by
    // design. ONLY invariant brand/technical/format strings qualify; a
    // translatable sentence must never be added here. Voice Chat keys are
    // forbidden in this allowlist (ticket AC8 / G1 item 4).
    const identicalAllowlist = <String>[
      // Brand / product names.
      'appTitle', // Fa
      'approvalModeYolo', // YOLO
      'settingsPresetOllama', // provider brand
      'settingsPresetOpenrouter', // provider brand
      'sidebarProviderAnthropic', // provider brand
      'sidebarProviderGoogle', // provider brand
      'appsPermissionHomekit', // HomeKit
      'appsPermissionLlm', // LLM
      'networkAddAgentFormatDap', // DAP
      'networkAddAgentFormatEnv', // Env (CI)
      // Technical tokens / hints.
      'chatSearchShortcut', // ⌘F
      'keysAddNameHint', // GITHUB_TOKEN example
      'settingsDapNameHint', // example id
      // Placeholder-only format strings (structure identical by design).
      'mediaModelsOverrideSummary', // {modelId} · {host}
      'settingsProviderModelSummary', // {model} · {provider}
      'unpackedLoadIdLine', // id: {id}
    ];

    Set<String> placeholdersOf(String value) =>
        RegExp(r'\{(\w+)\}').allMatches(value).map((m) => m.group(1)!).toSet();

    test('every template key has a real Russian translation', () {
      final templateKeys = en.keys.where((key) => !key.startsWith('@')).toList()
        ..sort();
      final missing = <String>[];
      final empty = <String>[];
      final placeholderDrift = <String>[];
      final untranslated = <String>[];
      for (final key in templateKeys) {
        final enValue = en[key];
        final ruValue = ru[key];
        if (ruValue is! String) {
          missing.add(key);
          continue;
        }
        if (enValue is! String) continue;
        if (ruValue.trim().isEmpty) empty.add(key);
        // Dart Set equality is identity-based — compare by content.
        final enPlaceholders = placeholdersOf(enValue);
        final ruPlaceholders = placeholdersOf(ruValue);
        final samePlaceholders =
            enPlaceholders.length == ruPlaceholders.length &&
            enPlaceholders.containsAll(ruPlaceholders);
        if (!samePlaceholders) {
          placeholderDrift.add(key);
        }
        if (ruValue == enValue &&
            !identicalAllowlist.contains(key) &&
            ruValue.trim().isNotEmpty) {
          untranslated.add(key);
        }
      }
      expect(
        missing,
        isEmpty,
        reason:
            'template keys with NO Russian value in app_ru.arb — add a '
            'real translation (ticket AC8/G1 rule 1)',
      );
      expect(
        empty,
        isEmpty,
        reason:
            'template keys whose Russian value is empty/whitespace — '
            'add a real translation (ticket AC8/G1 rule 2)',
      );
      expect(
        placeholderDrift,
        isEmpty,
        reason:
            'template keys whose {placeholders} differ between en and '
            'ru — keep the argument set identical (ticket AC8/G1 rule 3)',
      );
      expect(
        untranslated,
        isEmpty,
        reason:
            'template keys whose Russian value is byte-identical to the '
            'English copy — translate it or, for invariant brand/technical '
            'strings only, add the key to identicalAllowlist above '
            '(ticket AC8/G1 rule 4)',
      );
    });

    test('no orphan ru keys (exact en/ru key parity)', () {
      final templateKeys = en.keys.where((key) => !key.startsWith('@')).toSet();
      final orphans =
          ru.keys
              .where((key) => !key.startsWith('@'))
              .where((key) => !templateKeys.contains(key))
              .toList()
            ..sort();
      expect(
        orphans,
        isEmpty,
        reason:
            'app_ru.arb keys missing from the en template — remove them '
            'or add the en key (ticket AC8/G1 parity rule)',
      );
    });

    test('generated localizations are in sync with the ARBs (gen-l10n)', () {
      String l10nTreeHash() {
        final dir = Directory('lib/l10n');
        final entries = <String>[];
        for (final entity in dir.listSync(recursive: true)) {
          if (entity is! File) continue;
          final bytes = entity.readAsBytesSync();
          entries.add('${entity.path}:${Object.hashAll(bytes)}');
        }
        entries.sort();
        return entries.join('\n');
      }

      final before = l10nTreeHash();
      final result = Process.runSync(
        'flutter',
        const ['gen-l10n'],
        workingDirectory: Directory.current.path,
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(
        result.exitCode,
        0,
        reason:
            '`flutter gen-l10n` must run inside the gate: '
            '${result.stderr}',
      );
      expect(
        l10nTreeHash(),
        before,
        reason:
            'generated lib/l10n output drifted from the ARBs — run `flutter '
            'gen-l10n` and commit the regenerated files (ticket AC8/G1)',
      );
    });
  });
}
