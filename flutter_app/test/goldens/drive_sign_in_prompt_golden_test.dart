// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Golden (screenshot) tests for the Files-surface «Sign in to sync»
/// affordance (gh-2657): `lib/ui/widgets/drive_sign_in_prompt.dart` — the
/// drive area's truthful rendering while the sync wiring awaits an
/// account identity.
library;

import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/drive_sign_in_prompt.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

void main() {
  setUpAll(ensureGoldenFonts);

  testWidgets('sign-in prompt — dark, with action', (tester) async {
    await pumpGolden(
      tester,
      DriveSignInPrompt(onSignIn: () {}),
      size: goldenSizeWide,
    );
    await expectGolden(tester, 'drive_sign_in_prompt');
  });

  testWidgets('sign-in prompt — light theme variant', (tester) async {
    await pumpGolden(
      tester,
      DriveSignInPrompt(onSignIn: () {}),
      size: goldenSizeWide,
      theme: buildFahThemeLight(),
    );
    await expectGolden(tester, 'drive_sign_in_prompt_light');
  });
}
