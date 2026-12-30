// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
/// Goldens for the voice surface components: the YoLoIT-style listening
/// waveform arms and the Grok-style per-session settings popover.
library;

import 'package:fa/ui/app_theme.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/material.dart' show Center, Locale, SizedBox, ValueKey;
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

void main() {
  setUpAll(ensureGoldenFonts);

  testWidgets('listening waveform arms — mic level drives the waves', (
    tester,
  ) async {
    await pumpGolden(
      tester,
      Center(
        child: SizedBox(
          width: 560,
          child: fa_ui.FaVoiceLiveOverlay(
            state: VoiceTurnState.listening,
            meterLevel: 0.65,
            wavePhase: 0.3,
            voicePresets: const [
              fa_ui.FaVoicePreset(id: 'auto', label: 'Auto'),
              fa_ui.FaVoicePreset(id: 'maya', label: 'Maya'),
            ],
            voice: 'maya',
            voiceSpeed: 1.2,
            onVoiceChanged: (_) {},
            onVoiceSpeedChanged: (_) {},
            onResetVoiceSettings: () {},
          ),
        ),
      ),
      size: goldenSizeWide,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await expectGolden(tester, 'voice_live_wave_arms');
  });

  testWidgets('voice settings popover — Grok-style session controls', (
    tester,
  ) async {
    await pumpGolden(
      tester,
      Center(
        child: SizedBox(
          width: 560,
          child: fa_ui.FaVoiceLiveOverlay(
            state: VoiceTurnState.listening,
            meterLevel: 0.65,
            wavePhase: 0.3,
            voicePresets: const [
              fa_ui.FaVoicePreset(
                id: 'maya',
                label: 'Maya',
                trait: 'Warm & friendly',
              ),
              fa_ui.FaVoicePreset(
                id: 'atlas',
                label: 'Atlas',
                trait: 'Firm & reassuring',
              ),
              fa_ui.FaVoicePreset(
                id: 'aurora',
                label: 'Aurora',
                trait: 'Serene & steady',
              ),
              fa_ui.FaVoicePreset(
                id: 'castor',
                label: 'Castor',
                trait: 'Easygoing & real',
              ),
            ],
            voice: 'atlas',
            voiceSpeed: 1.6,
            voiceLanguage: 'auto',
            onChooseModels: () {},
            onVoiceChanged: (_) {},
            onVoiceSpeedChanged: (_) {},
            onVoiceLanguageChanged: (_) {},
            onResetVoiceSettings: () {},
          ),
        ),
      ),
      size: goldenSizeDesktop,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await tester.tap(find.byKey(const ValueKey('voice-live-models')));
    await tester.pumpAndSettle();
    await expectGolden(tester, 'voice_live_voice_settings_popover');
  });

  testWidgets('ru locale — настройки голоса по-русски (gh-2865)', (
    tester,
  ) async {
    await pumpGolden(
      tester,
      Center(
        child: SizedBox(
          width: 560,
          child: fa_ui.FaVoiceLiveOverlay(
            state: VoiceTurnState.listening,
            meterLevel: 0.65,
            wavePhase: 0.3,
            voicePresets: const [
              fa_ui.FaVoicePreset(id: 'maya', label: 'Maya'),
              fa_ui.FaVoicePreset(id: 'atlas', label: 'Atlas'),
            ],
            voice: 'atlas',
            voiceSpeed: 1.6,
            voiceLanguage: 'auto',
            onChooseModels: () {},
            onVoiceChanged: (_) {},
            onVoiceSpeedChanged: (_) {},
            onVoiceLanguageChanged: (_) {},
            onResetVoiceSettings: () {},
          ),
        ),
      ),
      size: goldenSizeDesktop,
      theme: buildFahTheme(),
      locale: const Locale('ru'),
      wrap: (child) => child,
    );
    await tester.tap(find.byKey(const ValueKey('voice-live-models')));
    await tester.pumpAndSettle();
    await expectGolden(tester, 'voice_live_voice_settings_popover_ru');
  });
}
