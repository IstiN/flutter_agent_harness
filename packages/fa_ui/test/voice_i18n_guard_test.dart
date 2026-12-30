// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2865 AC8 / G2 — the fa_ui voice-string discovery gate.
///
/// Scans the [FaUiStrings] / [FaChatStrings] abstract sources for voice
/// members (`voice*`, `chatVoice*`), then asserts — per DISCOVERED member,
/// not a hand-maintained list — that the Russian override is non-empty,
/// actually uses interpolated arguments, and differs from English unless
/// the member is in the commented `identicalAllowlist` below.
///
/// Negative controls (ticket AC8):
/// - a new voice getter/method added to an abstract class but missing from
///   `_uiRegistry` / `_chatRegistry` fails with an identifying message;
/// - an empty or English `FaUiStringsRu`/`FaChatStringsRu` override fails
///   naming the member;
/// - an abstract member without a Ru override cannot compile at all.
library;

import 'dart:io';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;
import 'package:flutter_test/flutter_test.dart';

/// Abstract-class source regions scanned for voice members.
const _sources = <String, (String, String)>{
  'FaUiStrings': (
    'lib/src/strings/fa_ui_strings.dart',
    'abstract class FaUiStrings',
  ),
  'FaChatStrings': (
    'lib/src/chat/chat_strings.dart',
    'abstract class FaChatStrings',
  ),
};

/// Members whose Russian value is byte-identical to English by design.
/// ONLY invariant technical tokens and locale-independent output qualify;
/// translatable copy must never be listed here (ticket AC8 / G2).
const _identicalAllowlist = <String, String>{
  // The LIVE badge: an international on-air token (glossary-pinned).
  'voiceLiveBadge': 'LIVE',
  // Language ENDONYMS: 'en' → 'English' in both locales by design.
  'voiceLanguageName': 'endonym map',
};

/// Sentinel passed for String/Object parameters so the guard can verify
/// the Russian override actually interpolates the argument instead of
/// dropping it.
const _sentinel = 'ZzSentinelArg';

String _uiSentinelFor(String parameter) => switch (parameter) {
  'VoiceTurnState state' => 'state',
  'String duration' => _sentinel,
  'String code' => 'en',
  'Object tool' => _sentinel,
  'String agent' => _sentinel,
  _ => _sentinel,
};

void main() {
  // Registry of DISCOVERED member → invoker. A new voice member on an
  // abstract class without an entry here fails the coverage test below —
  // that is the ticket's required "future member cannot bypass the gate"
  // control. Add the member here AND give FaUiStringsRu/FaChatStringsRu a
  // real Russian override.
  final uiRegistry = <String, String Function(FaUiStrings)>{
    'voiceChatSectionTitle': (s) => s.voiceChatSectionTitle,
    'voiceChatSectionDescription': (s) => s.voiceChatSectionDescription,
    'voiceSettingsSpeed': (s) => s.voiceSettingsSpeed,
    'voiceSettingsLanguage': (s) => s.voiceSettingsLanguage,
    'voiceSettingsAutoDetect': (s) => s.voiceSettingsAutoDetect,
    'voiceSettingsModels': (s) => s.voiceSettingsModels,
    'voiceSettingsReset': (s) => s.voiceSettingsReset,
    'voiceSettingsPreviewTooltip': (s) => s.voiceSettingsPreviewTooltip,
    'voiceSettingsDefaultVoice': (s) => s.voiceSettingsDefaultVoice,
    'voiceLanguageName': (s) => s.voiceLanguageName('en'),
    'voiceLiveStateLabel': (s) => s.voiceLiveStateLabel(VoiceTurnState.idle),
    'voiceLiveSemanticsTitle': (s) => s.voiceLiveSemanticsTitle,
    'voiceLiveVoiceInputSemantics': (s) => s.voiceLiveVoiceInputSemantics,
    'voiceLiveChooseModels': (s) => s.voiceLiveChooseModels,
    'voiceLiveSettingsTooltip': (s) => s.voiceLiveSettingsTooltip,
    'voiceLiveMuteTooltip': (s) => s.voiceLiveMuteTooltip,
    'voiceLiveUnmuteTooltip': (s) => s.voiceLiveUnmuteTooltip,
    'voiceLiveEndTooltip': (s) => s.voiceLiveEndTooltip,
    'voiceLiveBadge': (s) => s.voiceLiveBadge,
    'voiceLiveSetupTitle': (s) => s.voiceLiveSetupTitle,
    'voiceLiveSetupBody': (s) => s.voiceLiveSetupBody,
    'voiceLiveAsrLabel': (s) => s.voiceLiveAsrLabel,
    'voiceLiveAsrAction': (s) => s.voiceLiveAsrAction,
    'voiceLiveTtsLabel': (s) => s.voiceLiveTtsLabel,
    'voiceLiveTtsAction': (s) => s.voiceLiveTtsAction,
    'voiceLiveFooterSetup': (s) => s.voiceLiveFooterSetup,
    'voiceLiveFooterListening': (s) => s.voiceLiveFooterListening,
    'voiceTransportTitle': (s) => s.voiceTransportTitle,
    'voiceTransportAuto': (s) => s.voiceTransportAuto,
    'voiceTransportStreaming': (s) => s.voiceTransportStreaming,
    'voiceTransportNonStreaming': (s) => s.voiceTransportNonStreaming,
    'voiceTransportHelp': (s) => s.voiceTransportHelp,
    'voiceTransportSameAsRouter': (s) => s.voiceTransportSameAsRouter,
    'voiceCallDetailSubtitle': (s) => s.voiceCallDetailSubtitle(_sentinel),
  };
  final chatRegistry = <String, String Function(FaChatStrings)>{
    'chatVoiceChatStart': (s) => s.chatVoiceChatStart,
    'chatVoiceChatOn': (s) => s.chatVoiceChatOn,
  };

  /// Discovers `String get <name>;` / `String <name>(<params>);` members
  /// whose name starts with the voice prefixes, from the ABSTRACT class
  /// region only.
  Set<String> discoverVoiceMembers(String className) {
    final (path, marker) = _sources[className]!;
    final source = File(path).readAsStringSync();
    final start = source.indexOf(marker);
    final nextClass = RegExp(
      r'\n(abstract )?class ',
    ).allMatches(source, start + marker.length).first.start;
    final body = source.substring(start, start + nextClass);
    final names = <String>{};
    for (final match in RegExp(
      r'String (\w+)\(([^)]*)\)\s*;',
    ).allMatches(body)) {
      names.add(match.group(1)!);
    }
    for (final match in RegExp(r'String get (\w+);').allMatches(body)) {
      names.add(match.group(1)!);
    }
    return names
        .where(
          (name) => name.startsWith('voice') || name.startsWith('chatVoice'),
        )
        .toSet();
  }

  test('every discovered FaUiStrings voice member is covered and Russian', () {
    final discovered = discoverVoiceMembers('FaUiStrings');
    expect(discovered, isNotEmpty, reason: 'scanner found no voice members');
    final uncovered = discovered.difference(uiRegistry.keys.toSet());
    expect(
      uncovered,
      isEmpty,
      reason:
          'voice members on FaUiStrings missing from the G2 guard '
          'registry — add them to voice_i18n_guard_test.dart AND give '
          'FaUiStringsRu a real Russian override (ticket AC8/G2)',
    );
    final stale = uiRegistry.keys.toSet().difference(discovered);
    expect(
      stale,
      isEmpty,
      reason:
          'guard registry entries that no longer exist on '
          'FaUiStrings — remove them',
    );
    final en = const FaUiStringsEn();
    final ru = const FaUiStringsRu();
    final empty = <String>[];
    final untranslated = <String>[];
    final argDropped = <String>[];
    for (final name in discovered) {
      final enValue = uiRegistry[name]!(en);
      final ruValue = uiRegistry[name]!(ru);
      if (ruValue.trim().isEmpty) empty.add(name);
      if (ruValue == enValue && !_identicalAllowlist.containsKey(name)) {
        untranslated.add(name);
      }
      if (enValue.contains(_sentinel) && !ruValue.contains(_sentinel)) {
        argDropped.add(name);
      }
    }
    expect(
      empty,
      isEmpty,
      reason:
          'FaUiStringsRu voice members with empty/whitespace values — '
          'give them a real Russian override (ticket AC8/G2)',
    );
    expect(
      untranslated,
      isEmpty,
      reason:
          'FaUiStringsRu voice members whose value is byte-identical to '
          'the English override — translate them or, for invariant tokens '
          'only, add them to _identicalAllowlist (ticket AC8/G2)',
    );
    expect(
      argDropped,
      isEmpty,
      reason:
          'FaUiStringsRu voice members that DROP an interpolated '
          'argument the English override uses (ticket AC8/G2)',
    );
  });

  test(
    'every discovered FaChatStrings voice member is covered and Russian',
    () {
      final discovered = discoverVoiceMembers('FaChatStrings');
      final uncovered = discovered.difference(chatRegistry.keys.toSet());
      expect(
        uncovered,
        isEmpty,
        reason:
            'voice members on FaChatStrings missing from the G2 guard '
            'registry — add them to voice_i18n_guard_test.dart AND give '
            'FaChatStringsRu a real Russian override (ticket AC8/G2)',
      );
      final en = const FaChatStringsEn();
      final ru = const FaChatStringsRu();
      final problems = <String>[];
      for (final name in discovered) {
        final enValue = chatRegistry[name]!(en);
        final ruValue = chatRegistry[name]!(ru);
        if (ruValue.trim().isEmpty || ruValue == enValue) problems.add(name);
      }
      expect(
        problems,
        isEmpty,
        reason:
            'FaChatStringsRu voice members that are empty or '
            'byte-identical to English (ticket AC8/G2)',
      );
    },
  );
}
