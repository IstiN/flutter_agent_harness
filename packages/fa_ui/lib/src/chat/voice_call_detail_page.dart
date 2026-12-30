// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show MemoryExecutionEnv;

import '../strings/fa_ui_strings.dart';
import 'chat_message_tile.dart';
import 'fa_chat_service.dart';
import 'markdown_style.dart';

/// The full-screen conversation view of a recorded voice call, rendered as
/// an ordinary chat session: one standard [ChatMessageTile] per spoken turn
/// (user right / assistant left), with the stock copy / speak action buttons.
class FaVoiceCallDetailPage extends StatelessWidget {
  const FaVoiceCallDetailPage({super.key, required this.card});

  /// The call payload carried by the `voiceCall` chat row.
  final FaVoiceCallCard card;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final minutes = card.duration.inMinutes;
    final seconds = card.duration.inSeconds.remainder(60);
    final duration =
        '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
    final images = SandboxImageResolver(MemoryExecutionEnv());
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(card.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              FaUiStrings.of(context).voiceCallDetailSubtitle(duration),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      body: ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        itemCount: card.transcript.length,
        itemBuilder: (context, index) {
          final turn = card.transcript[index];
          return ChatMessageTile(
            message: FaChatMessage(
              role: turn.role == 'user' ? 'user' : 'assistant',
              content: turn.text,
            ),
            images: images,
          );
        },
      ),
    );
  }
}
