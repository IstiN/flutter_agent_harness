// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2865 AC6: no hardcoded English UI literals remain on the localized
/// Voice Chat surfaces. Every label flows through `context.l10n` (app
/// layer) or `FaUiStrings`/`FaChatStrings` (fa_ui layer). Remaining
/// English-looking strings are documented data/keys:
/// - voice preset traits and proper names (`voice_presets.dart`) — second
///   tier, owner decision pending (kept English deliberately);
/// - tool names, model ids, session titles — runtime data;
/// - ValueKey/route strings — stable test/routing keys;
/// - `'Voice call'` metadata sentinel — logic value (see
///   `voice_call_sentinel_test.dart`).
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Widget files on the localized surfaces — the English strings live ONLY
/// in the fa_ui strings classes (`fa_ui_strings.dart`, `chat_strings.dart`)
/// and the app ARB files.
const _auditedFiles = <String>[
  'lib/voice/voice_chat_panel.dart',
  'lib/ui/screens/app_launcher_screen.dart',
  'lib/ui/widgets/wide_layout_shell.dart',
  // The shell's presentation part file (gh-2863 route layer) — the Voice
  // models menu label lives here since the presentVoiceChatApp move.
  'lib/ui/widgets/wide_layout_shell_voice_route.dart',
  '../packages/fa_ui/lib/src/voice/fa_voice_live_overlay.dart',
  '../packages/fa_ui/lib/src/voice/fa_voice_settings_popover.dart',
  '../packages/fa_ui/lib/src/providers/voice_chat_section.dart',
  '../packages/fa_ui/lib/src/providers/media_slot_picker_page.dart',
  '../packages/fa_ui/lib/src/chat/voice_call_detail_page.dart',
  '../packages/fa_ui/lib/src/chat/chat_composer.dart',
];

/// English chrome copy that used to be hardcoded on the audited surfaces;
/// after gh-2865 each literal must be gone from the widget files (it lives
/// in the strings/ARB sources only).
const _chromeLiterals = <String>[
  // Voice Chat panel chrome.
  'VOICE AGENTS',
  'Needs models',
  'Running tool',
  'Tool failed',
  'RECENT VOICE SESSIONS',
  'Shared transcript',
  'All voice agents in this call',
  'Call transcript will appear here',
  'Start a voice call from any chat session',
  // App chrome / launcher.
  'Voice agents for every main session',
  // Live overlay.
  'Voice live session',
  'Voice input',
  'Choose voice models',
  'Voice chat settings',
  'End voice chat',
  'Voice needs models',
  'Pick a speech-to-text model',
  'Speech-to-text (ASR)',
  'Text-to-speech (TTS)',
  'Choose ASR model',
  'Choose TTS model',
  'Voice chat subagent is listening',
  'Choose ASR and TTS models to go live',
  // Settings popover + section.
  'Auto-detect',
  'Preview voice',
  'The live voice-chat subagent uses these models',
  // Composer.
  'Start voice chat',
  'Voice chat on',
  // Media-slot voice transport.
  'Same as voice router model',
  'Voice transport',
  'Auto picks the AIIN WebSocket',
  // Call detail subtitle.
  'Voice call · ',
];

void main() {
  test('no English chrome literals remain on the audited voice surfaces', () {
    final violations = <String>[];
    for (final path in _auditedFiles) {
      final file = File(path);
      if (!file.existsSync()) {
        violations.add('$path: file missing');
        continue;
      }
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        for (final literal in _chromeLiterals) {
          if (line.contains(literal)) {
            violations.add('$path:${i + 1}: "$literal"');
          }
        }
      }
    }
    expect(
      violations,
      isEmpty,
      reason:
          'hardcoded English chrome leaked back into the voice UI — route '
          'it through context.l10n / FaUiStrings / FaChatStrings:\n'
          '${violations.join('\n')}',
    );
  });

  test('the shell mounts the localized Voice models menu label', () {
    // The label lives in the shell library or its presentation part file
    // (gh-2863 moved presentVoiceChatApp into the route-layer part).
    final shell = File(
      'lib/ui/widgets/wide_layout_shell.dart',
    ).readAsStringSync();
    final shellPart = File(
      'lib/ui/widgets/wide_layout_shell_voice_route.dart',
    ).readAsStringSync();
    final localized =
        'panelSecondaryMenuLabel: processL10n()'
        '.voiceChatVoiceModelsMenu';
    expect(
      shell.contains(localized) || shellPart.contains(localized),
      isTrue,
      reason:
          'the Voice models secondary-menu label must flow through '
          'processL10n().voiceChatVoiceModelsMenu (ru parity, gh-2865)',
    );
  });

  test('the launcher resolves the Voice Chat app info from l10n', () {
    final launcher = File(
      'lib/ui/screens/app_launcher_screen.dart',
    ).readAsStringSync();
    expect(launcher.contains('processL10n().voiceChatAppName'), isTrue);
    expect(launcher.contains('processL10n().voiceChatAppDescription'), isTrue);
  });
}
