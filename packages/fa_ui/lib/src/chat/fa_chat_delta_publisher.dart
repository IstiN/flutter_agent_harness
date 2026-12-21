// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'fa_chat_delta.dart';
import 'fa_chat_service.dart';

/// Adapts an existing mutable transcript to the [FaChatDeltaSource] wire.
///
/// Hosts call [publish] immediately before their ordinary change notification.
/// The common streaming path passes `tailUpdate: true` only when the host has
/// changed the live tail row and no earlier row: that path binds, compares and
/// snapshots exactly one message. Every other publish performs a full diff so
/// non-tail edits, paging, removals and projection rebuilds stay correct.
///
/// Missing ids are bound to the EXISTING row objects (never replaced), which
/// keeps a host's current-assistant/current-thinking references live. Ids are
/// monotonic per publisher; a session reset need not reuse them.
final class FaChatDeltaPublisher {
  final _controller = StreamController<FaChatDelta>.broadcast(sync: true);
  final _rows = <_ChatRowSnapshot>[];
  var _initialized = false;
  var _closed = false;
  var _nextId = 0;
  var _revision = 0;
  var _lastPublishRowReads = 0;
  var _lastPublishRowCopies = 0;

  /// Current snapshot revision; increments exactly once per emitted delta.
  int get revision => _revision;

  /// Multi-listener delta stream shared by every open chat surface.
  Stream<FaChatDelta> get deltas => _controller.stream;

  /// Number of rows inspected by the last publish. Test seam for the O(1)
  /// streaming contract; initialization and structural diffs may read all.
  int get debugLastPublishRowReads => _lastPublishRowReads;

  /// Snapshot entries copied into a new list by the last publish. The
  /// streaming fast path must stay at zero in addition to reading one row.
  int get debugLastPublishRowCopies => _lastPublishRowCopies;

  /// Captures the initial snapshot without emitting a synthetic change.
  void initialize(List<FaChatMessage> messages) {
    if (_closed || _initialized) return;
    _lastPublishRowReads = 0;
    _lastPublishRowCopies = 0;
    _rows
      ..clear()
      ..addAll(_captureAll(messages));
    _initialized = true;
  }

  /// Publishes the current transcript if it changed.
  ///
  /// [reset] marks a session clear/switch generation. [tailUpdate] is the
  /// host's guarantee that only the existing last row may have changed; if its
  /// length or id differs, the publisher safely falls back to a full diff.
  void publish(
    List<FaChatMessage> messages, {
    bool reset = false,
    bool tailUpdate = false,
  }) {
    if (_closed) return;
    if (!_initialized) {
      initialize(messages);
      return;
    }
    _lastPublishRowReads = 0;
    _lastPublishRowCopies = 0;
    if (reset) {
      final next = _captureAll(messages);
      _emit(
        FaChatDelta.reset(_copyMessages(messages), revision: _revision + 1),
        next,
      );
      return;
    }
    if (tailUpdate && messages.length == _rows.length && messages.isNotEmpty) {
      final nextTail = _captureOne(messages.last);
      if (nextTail.id == _rows.last.id) {
        if (!nextTail.contentEquals(_rows.last)) {
          _rows[_rows.length - 1] = nextTail;
          _emit(
            FaChatDelta.update(
              _copyMessage(messages.last),
              revision: _revision + 1,
            ),
          );
        }
        return;
      }
    }
    _publishFull(messages);
  }

  void _publishFull(List<FaChatMessage> messages) {
    final next = _captureAll(messages);
    if (_sameRows(next, _rows)) return;
    if (_trySingleUpdate(messages, next)) return;
    if (_tryAppend(messages, next)) return;
    if (_tryRemove(next)) return;
    _emit(
      FaChatDelta.batch(_copyMessages(messages), revision: _revision + 1),
      next,
    );
  }

  bool _trySingleUpdate(
    List<FaChatMessage> messages,
    List<_ChatRowSnapshot> next,
  ) {
    if (next.length != _rows.length) return false;
    final changed = <int>[
      for (var i = 0; i < next.length; i++)
        if (!_rows[i].contentEquals(next[i])) i,
    ];
    if (changed.length != 1 || !_sameIds(next, _rows)) return false;
    final index = changed.single;
    _emit(
      FaChatDelta.update(
        _copyMessage(messages[index]),
        revision: _revision + 1,
      ),
      next,
    );
    return true;
  }

  bool _tryAppend(List<FaChatMessage> messages, List<_ChatRowSnapshot> next) {
    if (next.length != _rows.length + 1) return false;
    for (var i = 0; i < _rows.length; i++) {
      if (!_rows[i].contentEquals(next[i])) return false;
    }
    _emit(
      FaChatDelta.append(_copyMessage(messages.last), revision: _revision + 1),
      next,
    );
    return true;
  }

  bool _tryRemove(List<_ChatRowSnapshot> next) {
    if (next.length + 1 != _rows.length) return false;
    var removedAt = -1;
    var oldIndex = 0;
    for (var newIndex = 0; newIndex < next.length; newIndex++) {
      if (_rows[oldIndex].contentEquals(next[newIndex])) {
        oldIndex++;
        continue;
      }
      if (removedAt >= 0) return false;
      removedAt = oldIndex++;
      if (!_rows[oldIndex].contentEquals(next[newIndex])) return false;
      oldIndex++;
    }
    removedAt = removedAt < 0 ? _rows.length - 1 : removedAt;
    _emit(
      FaChatDelta.remove(_rows[removedAt].id, revision: _revision + 1),
      next,
    );
    return true;
  }

  List<FaChatMessage> _copyMessages(List<FaChatMessage> messages) =>
      List.unmodifiable(messages.map(_copyMessage));

  FaChatMessage _copyMessage(FaChatMessage message) => FaChatMessage(
    id: message.id,
    role: message.role,
    content: message.content,
    attachments: message.attachments,
    audioAttachments: message.audioAttachments,
    toolName: message.toolName,
    isError: message.isError,
    data: message.data,
    deliveryStatus: message.deliveryStatus,
  );

  List<_ChatRowSnapshot> _captureAll(List<FaChatMessage> messages) => [
    for (final message in messages) _captureOne(message),
  ];

  _ChatRowSnapshot _captureOne(FaChatMessage message) {
    _lastPublishRowReads++;
    final id = message.id;
    if (id == null) {
      final generated = 'chat-${_nextId++}';
      message.bindStableId(generated);
    }
    return _ChatRowSnapshot(message);
  }

  bool _sameIds(List<_ChatRowSnapshot> a, List<_ChatRowSnapshot> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id) return false;
    }
    return true;
  }

  bool _sameRows(List<_ChatRowSnapshot> a, List<_ChatRowSnapshot> b) {
    if (!_sameIds(a, b)) return false;
    for (var i = 0; i < a.length; i++) {
      if (!a[i].contentEquals(b[i])) return false;
    }
    return true;
  }

  void _emit(FaChatDelta delta, [List<_ChatRowSnapshot>? next]) {
    _revision = delta.revision;
    if (next != null) {
      _lastPublishRowCopies = next.length;
      _rows
        ..clear()
        ..addAll(next);
    }
    _controller.add(delta);
  }

  /// Closes the broadcast stream; late host notifications become no-ops.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _controller.close();
  }
}

final class _ChatRowSnapshot {
  _ChatRowSnapshot(FaChatMessage message)
    : id = message.id ?? (throw StateError('delta row id was not bound')),
      role = message.role,
      content = message.content,
      toolName = message.toolName,
      isError = message.isError,
      deliveryStatus = message.deliveryStatus,
      data = message.data,
      attachments = message.attachments.isEmpty
          ? const []
          : [
              for (final attachment in message.attachments)
                (
                  path: attachment.path,
                  bytesIdentity: identityHashCode(attachment.bytes),
                  byteLength: attachment.bytes?.length,
                ),
            ],
      audioAttachments = message.audioAttachments.isEmpty
          ? const []
          : [
              for (final audio in message.audioAttachments)
                (
                  bytesIdentity: identityHashCode(audio.bytes),
                  byteLength: audio.bytes.length,
                ),
            ];

  final String id;
  final String role;
  final String content;
  final String? toolName;
  final bool isError;
  final FaChatDeliveryStatus? deliveryStatus;
  final Object? data;
  final List<({String? path, int bytesIdentity, int? byteLength})> attachments;
  final List<({int bytesIdentity, int byteLength})> audioAttachments;

  bool contentEquals(_ChatRowSnapshot other) =>
      _sameText(other) &&
      _sameFlags(other) &&
      _sameAttachments(other) &&
      _sameAudioAttachments(other);

  bool _sameText(_ChatRowSnapshot other) =>
      id == other.id &&
      role == other.role &&
      content == other.content &&
      toolName == other.toolName;

  bool _sameFlags(_ChatRowSnapshot other) =>
      isError == other.isError &&
      deliveryStatus == other.deliveryStatus &&
      _sameData(data, other.data);

  bool _sameAttachments(_ChatRowSnapshot other) {
    if (attachments.length != other.attachments.length) return false;
    for (var i = 0; i < attachments.length; i++) {
      if (attachments[i] != other.attachments[i]) return false;
    }
    return true;
  }

  bool _sameAudioAttachments(_ChatRowSnapshot other) {
    if (audioAttachments.length != other.audioAttachments.length) return false;
    for (var i = 0; i < audioAttachments.length; i++) {
      if (audioAttachments[i] != other.audioAttachments[i]) return false;
    }
    return true;
  }

  bool _sameData(Object? a, Object? b) => identical(a, b) || a == b;
}
