// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show stripRecordTags;

import 'fa_chat_service.dart';

/// The rendered flutter_chat row id of the message at [index]: the host's
/// stable id when it supplies one (gh-2668), the legacy positional
/// `msg-<index>` otherwise.
String faChatRowId(FaChatMessage message, int index) =>
    message.id ?? 'msg-$index';

/// Projects the single backend message at [index] into its flutter_chat
/// row, using [source] for the notice-run neighborhood. The whole-list
/// [projectFaChatMessages] is exactly this per row — the incremental
/// synchronizer reprojects single rows and single notice runs with the
/// SAME code, so both paths render identically.
Message projectFaChatMessage(List<FaChatMessage> source, int index) =>
    _projectDisplayMessage(source, index, source[index], faChatRowId);

/// Projects backend messages into flutter_chat rows, collapsing consecutive
/// visible system notices for display only. Empty aborted assistant turns
/// between notices are transparent: they have no visual payload and must not
/// split an otherwise continuous heartbeat run.
///
/// Message ids keep their original `msg-<backend-index>` positions — or the
/// host's stable id (gh-2668). A notice run is represented by one visible
/// group at its first position and zero-height rows at every other position,
/// so history paging, record jumps and incremental id-based diffing keep
/// their existing contract.
List<Message> projectFaChatMessages(List<FaChatMessage> source) => [
  for (final (index, chat) in source.indexed)
    _projectDisplayMessage(source, index, chat, faChatRowId),
];

bool _isEmptyAssistant(FaChatMessage chat) =>
    chat.role == 'assistant' &&
    chat.content.trim().isEmpty &&
    chat.attachments.isEmpty;

Message _projectDisplayMessage(
  List<FaChatMessage> source,
  int index,
  FaChatMessage chat,
  String Function(FaChatMessage, int) rowId,
) {
  final now = DateTime.now();
  final id = rowId(chat, index);
  if (isFaSystemNoticeContent(chat.content)) {
    var previous = index - 1;
    while (previous >= 0 && _isEmptyAssistant(source[previous])) {
      previous--;
    }
    final continuesGroup =
        previous >= 0 && isFaSystemNoticeContent(source[previous].content);
    if (continuesGroup) {
      return Message.custom(
        id: id,
        authorId: 'system',
        createdAt: now,
        metadata: const {'role': 'systemNoticeHidden', 'content': ''},
      );
    }
    final notices = <String>[];
    for (var i = index; i < source.length; i++) {
      final candidate = source[i];
      if (_isEmptyAssistant(candidate)) continue;
      if (!isFaSystemNoticeContent(candidate.content)) break;
      notices.add(candidate.content);
    }
    return Message.custom(
      id: id,
      authorId: 'system',
      createdAt: now,
      metadata: {
        'role': 'systemNoticeGroup',
        'content': chat.content,
        'data': {'systemNotices': notices},
      },
    );
  }

  switch (chat.role) {
    case 'user':
      // Attachments and delivery metadata render through the shared
      // ChatMessageTile inside the bubble; plain text keeps the stock row.
      if (chat.attachments.isNotEmpty || chat.deliveryStatus != null) {
        return Message.custom(
          id: id,
          authorId: 'user',
          createdAt: now,
          metadata: <String, dynamic>{
            'role': 'user',
            'content': chat.content,
            'attachments': chat.attachments,
            'deliveryStatus': chat.deliveryStatus,
          },
        );
      }
      return Message.text(
        id: id,
        authorId: 'user',
        text: chat.content,
        createdAt: now,
        metadata: chat.preparedMarkdown != null
            ? <String, dynamic>{'preparedMarkdown': chat.preparedMarkdown}
            : null,
      );
    case 'assistant':
      // gh-2472: the rendered assistant text strips the model-facing
      // `m<N> ` record-tag echoes — history rows (sessions recorded
      // before the persist-side echo hygiene still carry them on disk)
      // and the live tile feed both project through here. User rows
      // render verbatim: a user-typed `m2 …` quote is not the model's
      // echo and stays untouched.
      return Message.text(
        id: id,
        authorId: 'assistant',
        text: stripRecordTags(chat.content),
        createdAt: now,
        metadata: chat.preparedMarkdown != null
            ? <String, dynamic>{'preparedMarkdown': chat.preparedMarkdown}
            : null,
      );
    case 'system':
    case 'systemNotice':
    case 'tool':
    case 'thinking':
    case 'widget':
    case 'compaction':
    case 'compactionExpand':
    case 'voiceCall':
      return Message.custom(
        id: id,
        authorId: chat.role == 'tool' ? 'tool' : 'system',
        createdAt: now,
        metadata: <String, dynamic>{
          'role': chat.role,
          'toolName': chat.toolName,
          'content': chat.content,
          'isError': chat.isError,
          'data': chat.data,
          // The thinking tile's live gate identifies the streaming block by
          // its original transcript position, not a rebuilt message identity.
          'transcriptIndex': index,
        },
      );
    default:
      return Message.text(
        id: id,
        authorId: 'system',
        text: chat.content,
        createdAt: now,
      );
  }
}
