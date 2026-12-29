// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

final class _RecordingChatService extends FakeChatService {
  final List<String> sentTexts = [];
  int abortCalls = 0;
  bool streaming = false;
  @override
  bool get isStreaming => streaming;
  @override
  Future<void> sendText(String text) async {
    sentTexts.add(text);
  }

  @override
  void abort() {
    abortCalls++;
  }
}

/// The primary composer button doubles as the voice-mode entry while the
/// composer is empty, and morphs into Send once there is something to send.
void main() {
  final primary = find.byKey(const ValueKey('faChatComposerSendButton'));
  final separateVoice = find.byKey(const ValueKey('voice-live-toggle'));

  Finder inPrimary(Finder matching) =>
      find.descendant(of: primary, matching: matching);

  Future<void> pump(
    WidgetTester tester,
    _RecordingChatService service, {
    VoidCallback? onVoiceChat,
    bool voiceChatActive = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposer(
              service: service,
              autofocus: false,
              onVoiceChat: onVoiceChat,
              voiceChatActive: voiceChatActive,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('empty input with voice mode available shows the waveform in '
      'the primary button and no duplicate voice button', (tester) async {
    var voiceTaps = 0;
    await pump(tester, _RecordingChatService(), onVoiceChat: () => voiceTaps++);

    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsNothing);
    // Exactly one voice-mode control: the primary button itself.
    expect(separateVoice, findsOneWidget);
    expect(inPrimary(separateVoice), findsOneWidget);

    await tester.tap(primary);
    await tester.pump();
    expect(voiceTaps, 1);
  });

  testWidgets('typing switches the primary button to Send and tapping sends; '
      'clearing switches back to voice mode', (tester) async {
    var voiceTaps = 0;
    final service = _RecordingChatService();
    await pump(tester, service, onVoiceChat: () => voiceTaps++);

    await tester.enterText(find.byType(TextField), 'hello');
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsNothing);
    // Voice mode stays reachable through the separate button while typing.
    expect(separateVoice, findsOneWidget);
    expect(inPrimary(separateVoice), findsNothing);

    await tester.tap(primary);
    await tester.pumpAndSettle();
    expect(service.sentTexts, ['hello']);
    expect(voiceTaps, 0);

    // Sending cleared the field: back to the voice-mode icon.
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'draft');
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);

    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsNothing);
    expect(separateVoice, findsOneWidget);
    await tester.tap(primary);
    await tester.pump();
    expect(voiceTaps, 1);
  });

  testWidgets('a staged attachment alone switches the primary to Send', (
    tester,
  ) async {
    await pump(tester, _RecordingChatService(), onVoiceChat: () {});
    await tester
        .state<ChatComposerState>(find.byType(ChatComposer))
        .stageDroppedFiles([
          (
            name: 'note.txt',
            bytes: Uint8List.fromList([1, 2, 3]),
            mimeType: 'text/plain',
          ),
        ]);
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsNothing);
  });

  testWidgets('streaming with an empty field keeps the Stop button', (
    tester,
  ) async {
    final service = _RecordingChatService()..streaming = true;
    await pump(tester, service, onVoiceChat: () {});
    expect(inPrimary(find.byIcon(Icons.stop)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsNothing);
    await tester.tap(primary);
    await tester.pump();
    expect(service.abortCalls, 1);
  });

  testWidgets('without live voice the primary stays the Send button', (
    tester,
  ) async {
    await pump(tester, _RecordingChatService());
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    expect(find.byIcon(Icons.graphic_eq_rounded), findsNothing);
    expect(separateVoice, findsNothing);
  });

  testWidgets('during an active voice call the separate button ends the call '
      'and the primary stays Send', (tester) async {
    var voiceTaps = 0;
    await pump(
      tester,
      _RecordingChatService(),
      onVoiceChat: () => voiceTaps++,
      voiceChatActive: true,
    );
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    expect(separateVoice, findsOneWidget);
    expect(inPrimary(separateVoice), findsNothing);
    await tester.tap(separateVoice);
    await tester.pump();
    expect(voiceTaps, 1);
  });

  testWidgets('the voice ↔ send swap animates through an AnimatedSwitcher', (
    tester,
  ) async {
    await pump(tester, _RecordingChatService(), onVoiceChat: () {});
    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsNothing);
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsOneWidget);
    await tester.pumpAndSettle();
    expect(inPrimary(find.byIcon(Icons.send_rounded)), findsNothing);
    expect(inPrimary(find.byIcon(Icons.graphic_eq_rounded)), findsOneWidget);
  });
}
