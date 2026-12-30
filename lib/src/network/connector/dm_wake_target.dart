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
/// cannot be lost). Matching trims and then FOLDS CASE — owners type the
/// name they see, so `Office` resolves `office` (gh-2533). Ambiguity is
/// still judged after folding: rows whose names fold together refuse.
/// Session ids stay case-sensitive — opaque identifiers, not typed names.
SessionCatalogEntry? resolveDmCatalogTarget({
  required List<SessionCatalogEntry> catalog,
  String? sessionId,
  String? agentName,
}) => resolveDmCatalogTargetWithReason(
  catalog: catalog,
  sessionId: sessionId,
  agentName: agentName,
).target;

/// The outcome of one DM target resolution: the resolved catalog row, or
/// [refusal] — WHY the resolver refused (gh-2533: a refusal must be
/// sender-visible, never silent). Exactly one of the two is non-null.
typedef DmCatalogResolution = ({SessionCatalogEntry? target, String? refusal});

/// [resolveDmCatalogTarget] plus the concrete refusal reason: the
/// sender-visible `::warning` text for a name/id that resolved to nobody.
DmCatalogResolution resolveDmCatalogTargetWithReason({
  required List<SessionCatalogEntry> catalog,
  String? sessionId,
  String? agentName,
}) {
  final rows = normalizeSessionCatalog(catalog);
  if (sessionId != null) {
    final byId = rows.where((row) => row.id == sessionId).toList();
    final targets = byId.where((row) => !row.isSubagent).toList();
    if (targets.isNotEmpty) return (target: targets.first, refusal: null);
    if (byId.isNotEmpty) {
      return (
        target: null,
        refusal: "subagent session '$sessionId' is never a DM target",
      );
    }
    return (target: null, refusal: "unknown session id '$sessionId'");
  }
  final name = agentName?.trim();
  if (name == null || name.isEmpty) {
    return (target: null, refusal: 'DM address carries no agent name');
  }
  final folded = name.toLowerCase();
  bool foldMatches(String? field) =>
      field != null && field.toLowerCase() == folded;
  final matches = rows
      .where(
        (row) =>
            foldMatches(row.sessionName) ||
            foldMatches(row.displayName) ||
            foldMatches(row.cwdSlug),
      )
      .toList();
  final targets = matches.where((row) => !row.isSubagent).toList();
  if (targets.length == 1) return (target: targets.single, refusal: null);
  if (targets.length > 1) {
    return (
      target: null,
      refusal: "ambiguous alias: '$name' matches=${targets.length}",
    );
  }
  if (matches.isNotEmpty) {
    return (
      target: null,
      refusal: "subagent row: '$name' resolves only to subagent sessions",
    );
  }
  return (target: null, refusal: "unknown alias: no session matches '$name'");
}
