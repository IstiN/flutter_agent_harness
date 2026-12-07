// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Test double for [ChatController]: records every operation so the
/// synchronizer tests can assert exact per-op work bounds (gh-2668 AC1).
library;

import 'package:flutter_chat_core/flutter_chat_core.dart';

class RecordingChatController implements ChatController {
  final List<Message> _messages = [];

  @override
  List<Message> get messages => _messages;

  int setCalls = 0;
  int insertCalls = 0;
  int updateCalls = 0;
  int removeCalls = 0;

  /// `set:<n>` / `insert:<id>@<index>` / `update:<id>` / `remove:<id>`.
  final List<String> ops = [];

  @override
  Future<void> setMessages(List<Message> messages) async {
    setCalls++;
    _messages
      ..clear()
      ..addAll(messages);
    ops.add('set:${messages.length}');
  }

  @override
  Future<void> insertMessage(Message message, {int? index}) async {
    insertCalls++;
    final at = index ?? _messages.length;
    _messages.insert(at, message);
    ops.add('insert:${message.id}@$at');
  }

  @override
  Future<void> insertAllMessages(List<Message> messages, {int? index}) async {
    final at = index ?? _messages.length;
    insertCalls += messages.length;
    _messages.insertAll(at, messages);
    ops.add('insertAll:${messages.length}@$at');
  }

  @override
  Future<void> updateMessage(Message oldMessage, Message newMessage) async {
    updateCalls++;
    final index = _messages.indexWhere((m) => m.id == oldMessage.id);
    if (index >= 0) _messages[index] = newMessage;
    ops.add('update:${newMessage.id}');
  }

  @override
  Future<void> removeMessage(Message message) async {
    removeCalls++;
    _messages.removeWhere((m) => m.id == message.id);
    ops.add('remove:${message.id}');
  }

  @override
  Stream<ChatOperation> get operationsStream => const Stream.empty();

  @override
  void dispose() {}
}
