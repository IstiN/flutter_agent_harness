// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/ui/widgets/drive_sign_in_prompt.dart';
import 'package:fa_ui/fa_ui.dart' show buildFaTheme, FaVisualDirection;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// gh-2657 — the Files-surface «Sign in to sync» affordance: renders the
/// truthful hint and wires the action.
void main() {
  Future<void> pump(WidgetTester tester, {VoidCallback? onSignIn}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.dark,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: DriveSignInPrompt(onSignIn: onSignIn)),
      ),
    );
    await tester.pump();
  }

  testWidgets('renders the hint and the sign-in action; tap fires it', (
    tester,
  ) async {
    var tapped = 0;
    await pump(tester, onSignIn: () => tapped++);
    expect(find.byKey(const ValueKey('driveSignInPrompt')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('driveSignInPromptAction')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('driveSignInPromptAction')));
    await tester.pump();
    expect(tapped, 1);
  });

  testWidgets('a null action hides the button but keeps the hint', (
    tester,
  ) async {
    await pump(tester);
    expect(find.byKey(const ValueKey('driveSignInPrompt')), findsOneWidget);
    expect(find.byKey(const ValueKey('driveSignInPromptAction')), findsNothing);
  });
}
