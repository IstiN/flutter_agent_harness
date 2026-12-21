// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/material.dart';

import 'fa_chat_host.dart';
import 'fa_chat_service.dart';
import 'speech_text.dart';

/// The full-screen conversation view of a recorded voice call: every spoken
/// turn as a chat bubble, with a per-turn replay button that synthesizes
/// the text through the host's configured speech backend.
class FaVoiceCallDetailPage extends StatefulWidget {
  const FaVoiceCallDetailPage({super.key, required this.card});

  /// The call payload carried by the `voiceCall` chat row.
  final FaVoiceCallCard card;

  @override
  State<FaVoiceCallDetailPage> createState() => _FaVoiceCallDetailPageState();
}

class _FaVoiceCallDetailPageState extends State<FaVoiceCallDetailPage> {
  int? _playingIndex;
  bool _busy = false;

  Future<void> _play(int index, String text) async {
    final speech = FaChatHost.speech;
    final spoken = _spokenText(text);
    if (speech == null || spoken.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _playingIndex = index;
    });
    try {
      final bytes = await speech.synthesize(spoken);
      if (!mounted) return;
      await FaChatHost.playSpeech(bytes, owner: this);
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not play the voice message: $error')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _playingIndex = null;
        });
      }
    }
  }

  static String _spokenText(String text) =>
      plainSpeechText(text).replaceAll(RegExp(r'\.{3,}|…'), ', ');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final card = widget.card;
    final minutes = card.duration.inMinutes;
    final seconds = card.duration.inSeconds.remainder(60);
    final duration =
        '${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(card.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              'Voice call · $duration',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      body: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: card.transcript.length,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (context, index) {
          final turn = card.transcript[index];
          final isUser = turn.role == 'user';
          return _VoiceTurnBubble(
            turn: turn,
            isUser: isUser,
            playing: _playingIndex == index,
            canPlay: FaChatHost.speech != null,
            onPlay: () => _play(index, turn.text),
          );
        },
      ),
    );
  }
}

class _VoiceTurnBubble extends StatelessWidget {
  const _VoiceTurnBubble({
    required this.turn,
    required this.isUser,
    required this.playing,
    required this.canPlay,
    required this.onPlay,
  });

  final FaVoiceCallTurn turn;
  final bool isUser;
  final bool playing;
  final bool canPlay;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bubble = Container(
      constraints: BoxConstraints(
        maxWidth: MediaQuery.sizeOf(context).width * 0.78,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: isUser
            ? theme.colorScheme.surfaceContainerHighest
            : theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: SelectableText(
        turn.text,
        style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
      ),
    );
    return Row(
      mainAxisAlignment: isUser
          ? MainAxisAlignment.end
          : MainAxisAlignment.start,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!isUser)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: IconButton(
              tooltip: 'Replay message',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                playing
                    ? Icons.stop_circle_outlined
                    : Icons.play_circle_outline_rounded,
                size: 20,
              ),
              onPressed: canPlay ? onPlay : null,
            ),
          ),
        Flexible(child: bubble),
        if (isUser)
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: IconButton(
              tooltip: 'Replay message',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                playing
                    ? Icons.stop_circle_outlined
                    : Icons.play_circle_outline_rounded,
                size: 20,
              ),
              onPressed: canPlay ? onPlay : null,
            ),
          ),
      ],
    );
  }
}
