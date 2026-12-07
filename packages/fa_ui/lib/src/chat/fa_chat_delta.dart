// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'fa_chat_service.dart';

/// One typed transcript change in the incremental fa_ui chat protocol
/// (gh-2668).
///
/// A delta carries a monotonically increasing host [revision] and exactly
/// one change shape:
///
/// - [FaChatDeltaAppend] / [FaChatDeltaUpdate] carry the target
///   [FaChatMessage] (identified by its stable host id) — the bounded
///   single-row shapes a streaming session mostly produces.
/// - [FaChatDeltaRemove] drops one row by id.
/// - [FaChatDeltaBatch] replaces the whole transcript with the host's
///   projection — history paging, compaction, or any non-tail edit.
/// - [FaChatDeltaReset] replaces the snapshot and establishes a new
///   revision baseline — initial load, session clear/switch, recovery.
///
/// Deltas are data: they never authorize tools, approvals, or settings
/// changes, and a malformed structural delta takes the snapshot-recovery
/// path in [FaChatTranscriptSynchronizer].
sealed class FaChatDelta {
  FaChatDelta._({required this.revision});

  /// Creates a tail-insert delta for [message] (host id required).
  static FaChatDeltaAppend append(
    FaChatMessage message, {
    required int revision,
  }) => FaChatDeltaAppend(message, revision: revision);

  /// Creates an in-place update of the row [message] names by its id.
  static FaChatDeltaUpdate update(
    FaChatMessage message, {
    required int revision,
  }) => FaChatDeltaUpdate(message, revision: revision);

  /// Creates a single-row removal by stable host id.
  static FaChatDeltaRemove remove(String id, {required int revision}) =>
      FaChatDeltaRemove(id, revision: revision);

  /// Creates a full-transcript replacement (paging / compaction).
  static FaChatDeltaBatch batch(
    List<FaChatMessage> messages, {
    required int revision,
  }) => FaChatDeltaBatch(messages, revision: revision);

  /// Creates a snapshot reset that establishes a new revision baseline.
  static FaChatDeltaReset reset(
    List<FaChatMessage> messages, {
    required int revision,
  }) => FaChatDeltaReset(messages, revision: revision);

  /// The host's monotonically increasing revision this change belongs to.
  /// Applying is idempotent by revision: replaying an already applied
  /// revision never duplicates a row.
  final int revision;
}

/// Tail insertion of one message.
final class FaChatDeltaAppend extends FaChatDelta {
  FaChatDeltaAppend(this.message, {required super.revision}) : super._();

  /// The appended message. Its stable host id must be non-null; a null id
  /// from a delta source is malformed input and triggers snapshot
  /// recovery instead of a guessed positional id.
  final FaChatMessage message;
}

/// In-place update of one existing row (streaming text growth, a tool
/// result replacing its pending card, a failed/cancelled terminal state).
final class FaChatDeltaUpdate extends FaChatDelta {
  FaChatDeltaUpdate(this.message, {required super.revision}) : super._();

  /// The replacement message; its stable host id names the row.
  final FaChatMessage message;
}

/// Removal of one row by stable host id.
final class FaChatDeltaRemove extends FaChatDelta {
  FaChatDeltaRemove(this.id, {required super.revision}) : super._();

  /// The removed row's stable host id.
  final String id;
}

/// Full-transcript replacement: history paging, context compaction, or
/// any other non-tail edit the host projects explicitly. The one shape
/// (besides reset) allowed to run the whole-list projection.
final class FaChatDeltaBatch extends FaChatDelta {
  FaChatDeltaBatch(this.messages, {required super.revision}) : super._();

  /// The complete replacement transcript, oldest first, stable ids.
  final List<FaChatMessage> messages;
}

/// Snapshot reset: initial load, session clear/switch, or recovery. A
/// reset applies at any revision and establishes its own baseline.
final class FaChatDeltaReset extends FaChatDelta {
  FaChatDeltaReset(this.messages, {required super.revision}) : super._();

  /// The complete new-session transcript, oldest first.
  final List<FaChatMessage> messages;
}
