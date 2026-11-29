// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import '../../session/session_catalog.dart';
import 'device_dm.dart';
import 'envelope.dart';

/// The agent name a device DM is addressed to, from its channel id
/// (`dm:user:<uid>:<agentName>@<deviceId>`); null for non-DM channels.
String? dmAddressedAgentName(NetworkEnvelope envelope) =>
    parseDeviceDmChannelId(envelope.channel ?? '')?.agentName;

/// Resolves the session a device DM is addressed to against the persisted
/// session catalog.
///
/// A DM that carries an explicit `sessionId` resolves by id only. A
/// NAME-ONLY DM (`sessionId == null`) is what a sender produces when it
/// addresses `office@mymac`: the name is the agent prefix, but owners type
/// the name they SEE — the `--session` name, the session title or the
/// folder. Those aliases resolve through the catalog's `sessionName`,
/// `displayName` and `cwdSlug`.
///
/// Ambiguity is refused: when two rows match the alias, null is returned
/// rather than waking or delivering to a stranger's session. Without this
/// resolution a name-only DM to a session that was not live simply sat
/// unacked on the relay and the owner saw nothing (2026-11-29 incident).
///
/// Subagent rows are never DM targets (callers filter them out of the
/// roster too; the resolver enforces it on its own so the precondition
/// cannot be lost). Matching is case-SENSITIVE after trimming: `Office`
/// and `office` are different names, and a mismatch conservatively
/// resolves to nobody.
SessionCatalogEntry? resolveDmCatalogTarget({
  required List<SessionCatalogEntry> catalog,
  String? sessionId,
  String? agentName,
}) {
  final rows = normalizeSessionCatalog(
    catalog,
  ).where((row) => !row.isSubagent).toList();
  if (sessionId != null) {
    for (final row in rows) {
      if (row.id == sessionId) return row;
    }
    return null;
  }
  final name = agentName?.trim();
  if (name == null || name.isEmpty) return null;
  final matches = rows
      .where(
        (row) =>
            row.sessionName == name ||
            row.displayName == name ||
            row.cwdSlug == name,
      )
      .toList();
  return matches.length == 1 ? matches.single : null;
}
