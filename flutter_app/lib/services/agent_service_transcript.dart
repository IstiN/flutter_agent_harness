// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:fa_ui/fa_ui.dart'
    show
        FaChatAttachment,
        FaChatAudioAttachment,
        FaChatExpandControl,
        FaChatMessage,
        isFaSystemNoticeContent;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'chat_compaction_rows.dart';

import 'package:fa/services/upload.dart';
import 'agent_service.dart';

typedef StringListPair = (String, List<FaChatAttachment>);

/// Matches the agent-facing `[attached file: `<path>` — read it with your
/// tools]` reference every send path prepends per attachment.
final RegExp _attachedFilePattern = RegExp(
  r'\[attached file: (\S+?)(?: — read it with your tools)?\]\s*\n?',
);

/// Splits a user text into the visible content and the attachment parts
/// encoded by its `[attached file: …]` references (issue #461): every
/// reference becomes a record entry — a file chip, or the
/// `[image unavailable]` placeholder when the path is a raster image no
/// longer carrying bytes (text-only backends never inline them).
StringListPair _projectAttachmentText(String text) {
  final attachments = <FaChatAttachment>[
    for (final match in _attachedFilePattern.allMatches(text))
      (bytes: null, path: match.group(1)),
  ];
  if (attachments.isEmpty) return (text, const []);
  return (text.replaceAll(_attachedFilePattern, '').trim(), attachments);
}

String _stripVoiceLiveControl(String text) => text
    .replaceAll(voiceLiveControlInstruction, '')
    .replaceAll(voiceEndCallTag, '')
    .replaceAll(voiceIgnoreTag, '')
    .trim();

/// Projects a persisted context [Message] back into the UI transcript.
FahChatMessage toChatMessage(Message message) {
  switch (message) {
    case UserMessage(:final content):
      if (content is String) {
        final (visible, attachments) = _projectAttachmentText(content);
        return FahChatMessage(
          role: isFaSystemNoticeContent(visible) ? 'systemNotice' : 'user',
          content: visible,
          attachments: attachments,
        );
      }
      return _userBlocksMessage(content as List<ContentBlock>);
    case AssistantMessage(:final content):
      return FahChatMessage(
        role: 'assistant',
        content: _stripVoiceLiveControl(
          content.whereType<TextContent>().map((b) => b.text).join(),
        ),
      );
    case ToolResultMessage(:final content, :final toolName, :final isError):
      return FahChatMessage(
        role: 'tool',
        content: content.whereType<TextContent>().map((b) => b.text).join('\n'),
        toolName: toolName,
        isError: isError,
      );
    default:
      return FahChatMessage(role: 'system', content: message.toString());
  }
}

FahChatMessage _userBlocksMessage(List<ContentBlock> blocks) {
  final imageBytes = [
    for (final block in blocks.whereType<ImageContent>())
      base64Decode(block.data),
  ];
  final audioAttachments = _audioAttachments(blocks);
  final text = blocks
      .whereType<TextContent>()
      .map((b) => b.text)
      .join('\n');
  var consumed = 0;
  final attachments = <FaChatAttachment>[
    for (final match in _attachedFilePattern.allMatches(text))
      if (isInlineImageMimeType(mimeTypeForUploadName(match.group(1)!)))
        (
          bytes: consumed < imageBytes.length ? imageBytes[consumed++] : null,
          path: match.group(1),
        )
      else
        (bytes: null, path: match.group(1)),
    for (var i = consumed; i < imageBytes.length; i++)
      (bytes: imageBytes[i], path: null),
  ];
  var visible = _stripVoiceLiveControl(
    text.replaceAll(_attachedFilePattern, ''),
  );
  if (audioAttachments.isNotEmpty && visible == '[voice message]') {
    visible = '';
  }
  return FahChatMessage(
    role: isFaSystemNoticeContent(visible) ? 'systemNotice' : 'user',
    content: visible,
    attachments: attachments,
    audioAttachments: audioAttachments,
  );
}

List<FaChatAudioAttachment> _audioAttachments(List<ContentBlock> blocks) {
  final out = <FaChatAudioAttachment>[];
  for (final block in blocks.whereType<AudioContent>()) {
    try {
      out.add(
        FaChatAudioAttachment(
          bytes: base64Decode(block.data),
          mimeType: block.mimeType,
        ),
      );
    } on FormatException {
      // A corrupted record degrades to its caption, never a crash.
    }
  }
  return out;
}

/// Resolves every auth-expired card in the live transcript (issue #623).
///
/// A failed provider run lands its `[[auth-expired:<id>]]` error in the
/// transcript as an actionable "Session expired — Authorize" card (see
/// `finalizeAssistant`). Once a sign-in completes — from that card's own
/// button, the extension cookie flow, or Settings — the card no longer
/// reflects reality, and leaving it up invites a pointless second
/// authorize for a session that is already READY. All stale cards are
/// removed and a single system note lands where the newest one was, so
/// the transcript reads as resolved instead of stuck.
extension AgentServiceTranscript on AgentService {
  /// The visible transcript as Markdown (`## You` / `## Fa` / `## tool`
  /// sections) — backs [AgentService.transcriptMarkdown].
  String visibleTranscriptMarkdown() {
    final buffer = StringBuffer();
    for (final m in messages) {
      final header = switch (m.role) {
        'user' => '## You',
        'assistant' => '## Fa',
        'tool' => '## tool (${m.toolName ?? 'call'})',
        _ => '## ${m.role}',
      };
      buffer.writeln(header);
      final images = m.attachments.where((a) => a.bytes != null).length;
      if (images > 0) buffer.writeln('[image attached ×$images]');
      for (final attachment in m.attachments) {
        if (attachment.path != null && attachment.bytes == null) {
          buffer.writeln('[attached file: ${attachment.path}]');
        }
      }
      if (m.content.isNotEmpty) buffer.writeln(m.content);
      buffer.writeln();
    }
    return buffer.toString();
  }

  /// Live rows a records-only transcript rebuild cannot know: the
  /// in-flight tool activity tiles and the streaming
  /// assistant/thinking bubbles, minus rows already visible. The
  /// empty-bubble guard mirrors finalizeAssistant's own invariant.
  /// View-rebuild paths MUST re-append these after they clear
  /// [messages] (gh-2651: the over-window relief runs mid-run — a
  /// rebuild that drops them would strand the streamed reply; the user
  /// watches the rest of the turn render nowhere). Lives on the
  /// transcript facade next to its caller, not on the God class
  /// (2800-line loc ceiling, gh-2651 review).
  Iterable<FahChatMessage> liveTranscriptRows() {
    return [
      ...inFlightToolRows.map((e) => e.row),
      if (currentThinkingMessage case final t?) t,
      if (currentAssistantMessage case final a?
          when a.content.trim().isNotEmpty)
        a,
    ].where((row) => !messages.contains(row));
  }

  void resolveAuthExpiredCards() {
    final staleIndexes = <int>[
      for (var i = 0; i < messages.length; i++)
        if (authExpiredProvider(messages[i].content) != null) i,
    ];
    if (staleIndexes.isEmpty) return;
    final providerId =
        authExpiredProvider(messages[staleIndexes.last].content) ?? 'codemie';
    // Tail-first removal keeps the pending indexes valid.
    for (final index in staleIndexes.reversed) {
      messages.removeAt(index);
    }
    // The newest card's slot, shifted by the cards removed ahead of it.
    final noteAt = staleIndexes.last - (staleIndexes.length - 1);
    messages.insert(
      noteAt.clamp(0, messages.length),
      FaChatMessage(
        role: 'system',
        content:
            'Authorization successful — the $providerId session was '
            'refreshed. Try sending your message again.',
      ),
    );
    notify();
  }

  /// Rebuilds the visible transcript from the session records via the
  /// presentation-aware projection (gh-2554): compaction cards, expand
  /// controls and dim marker lines replace the raw marker user bubbles,
  /// ordinary rows project exactly as before. The provider context is
  /// never touched — this is a VIEW rebuild. Without a session
  /// (lightweight test services) the live context maps as before.
  Future<void> rebuildTranscriptFromSession({Session? session}) async {
    session ??= this.session;
    if (session == null) {
      messages
        ..clear()
        ..addAll(agent.state.messages.map(toChatMessage));
      return;
    }
    final rows = await session.buildChatTranscriptRows();
    final rebuilt = spliceRevealedHistory(
      chatRowsToFaChatMessages(rows, ordinaryRow: toChatMessage),
    );
    messages
      ..clear()
      ..addAll(await appendVoiceCallRows(session, rebuilt))
      // gh-2651: the relief path runs MID-RUN — the live rows (streaming
      // assistant/thinking bubbles, in-flight tool tiles) are not records
      // yet; a records-only rebuild drops them and the rest of the turn
      // renders nowhere. Same contract as `_applyJumpedTailView`.
      ..addAll(liveTranscriptRows());
  }

  /// Re-inserts the previously revealed history rows (gh-2554 AC3) above
  /// their controls after a transcript rebuild, so paging or a
  /// compaction never silently un-reveals what the user opened.
  List<FahChatMessage> spliceRevealedHistory(List<FahChatMessage> rebuilt) {
    if (revealedHistoryRows.isEmpty) return rebuilt;
    final result = <FahChatMessage>[];
    for (final message in rebuilt) {
      if (message.role == 'compactionExpand' &&
          message.data is FaChatExpandControl) {
        final revealed =
            revealedHistoryRows[controlKey(
              message.data as FaChatExpandControl,
            )];
        if (revealed != null) result.addAll(revealed);
      }
      result.add(message);
    }
    return result;
  }
}
