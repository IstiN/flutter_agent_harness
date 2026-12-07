// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'fa_chat_delta.dart';

/// The optional incremental-delivery capability of a [FaChatService] host
/// (gh-2668): hosts that implement it feed the chat transcript through
/// bounded deltas instead of whole-list notifications.
///
/// The capability is opt-in: services that do not implement it keep the
/// legacy snapshot/diff path with identical rendered output. Implementers
/// must:
///
/// - expose the current snapshot [revision] ([revision] + `messages` must
///   be readable as one consistent snapshot);
/// - broadcast deltas on a MULTI-LISTENER stream so opening a second chat
///   surface never consumes another surface's events;
/// - emit a `reset` delta on session clear/switch and a `batch` for
///   paging/compaction — the recovery paths;
/// - reuse stable message ids across streaming updates, paging, and index
///   shifts; reuse across sessions only across a `reset` boundary.
abstract interface class FaChatDeltaSource {
  /// The revision of the current snapshot: the baseline the chat applies
  /// stream deltas on top of.
  int get revision;

  /// The broadcast delta stream. Events with revision <= [revision] at
  /// subscribe time are already covered by the snapshot read; the chat's
  /// handshake discards them idempotently.
  Stream<FaChatDelta> get deltas;
}
