// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

void main() {
  testWidgets('wide FaChatScreen hides header back button when onBack is null', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final service = FakeChatService();
    await tester.pumpWidget(
      MaterialApp(
        home: FaChatScreen(service: service, title: 'Main session'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('faChatHeaderBack')), findsNothing);
  });

  testWidgets('wide FaChatScreen shows header back button when onBack is provided and invokes it on tap', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    var backTapped = 0;
    final service = FakeChatService();
    await tester.pumpWidget(
      MaterialApp(
        home: FaChatScreen(
          service: service,
          title: 'voice-1798226132312000',
          onBack: () => backTapped++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final backFinder = find.byKey(const ValueKey('faChatHeaderBack'));
    expect(backFinder, findsOneWidget);

    await tester.tap(backFinder);
    await tester.pump();
    expect(backTapped, 1);
  });
}
