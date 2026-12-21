// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_ui/fa_ui.dart';
import 'package:fa_ui/src/chat/chat_message_projection.dart';
import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeSpeech implements FaChatSpeech {
  final calls = <String>[];

  @override
  Future<Uint8List> synthesize(String text) async {
    calls.add(text);
    return Uint8List.fromList([1, 2, 3]);
  }
}

void main() {
  testWidgets(
    'voice call row renders a Grok-style conversation and opens its detail page',
    (tester) async {
      tester.view.physicalSize = const Size(900, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final speech = _FakeSpeech();
      FaChatHost.speech = speech;
      FaChatHost.speechPlayer = (bytes, {owner}) async {};
      addTearDown(() {
        FaChatHost.speech = null;
        FaChatHost.speechPlayer = null;
      });
      final row = FaChatMessage(
        role: 'voiceCall',
        content: 'Привет, как дела?',
        data: const FaVoiceCallCard(
          title: 'Привет, как дела?',
          duration: Duration(seconds: 76),
          transcript: [
            FaVoiceCallTurn(role: 'user', text: 'Привет, как дела?'),
            FaVoiceCallTurn(role: 'assistant', text: 'Всё хорошо.'),
          ],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          home: Scaffold(
            body: ChatMessageTile(
              message: row,
              images: SandboxImageResolver(MemoryExecutionEnv()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Привет, как дела? · 01:16'), findsOneWidget);
      expect(find.text('Всё хорошо.'), findsOneWidget);

      await tester.tap(find.textContaining('Привет, как дела? · 01:16'));
      await tester.pumpAndSettle();
      expect(find.byType(FaVoiceCallDetailPage), findsOneWidget);
      expect(find.text('Voice call · 01:16'), findsOneWidget);
      expect(find.byTooltip('Replay message'), findsNWidgets(2));
      await tester.tap(find.byTooltip('Replay message').last);
      await tester.pumpAndSettle();
      expect(speech.calls, ['Всё хорошо.']);
    },
  );
}
