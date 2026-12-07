// Host session-record seam for plugins (issue #1825) and the composer
// DAP-invite shortcut (AC7). Split out of `agent_cli.dart` to keep the
// facade under the repo's line gate.
//
// A facade library importing `agent_cli.dart`, so the extension reaches
// the class's public/@internal surface with no other change.
library;

import 'package:meta/meta.dart';

import '../session/session_record.dart';

import 'agent_cli.dart';

extension AgentCliPluginRecords on AgentCli {
  /// Publishes session readiness after boot/resume or an in-process reset.
  /// Listeners are synchronous invalidation hooks; async work stays in the
  /// plugin's inbox/probe paths so it cannot delay session startup.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void notifyPluginSessionReady() {
    for (final listener in pluginSessionReadyListeners) {
      listener();
    }
  }

  /// Backs [PluginContext.appendSessionRecord]: persists a plugin's
  /// session-scoped state as a custom record on the session JSONL tree.
  /// Lazy [session] lookup — plugins register in the constructor, the
  /// session arrives later.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> appendPluginSessionRecord(
    String customType,
    Map<String, Object?> data,
  ) async {
    final activeSession = session;
    if (activeSession == null) return;
    await activeSession.appendCustomEntry(customType: customType, data: data);
  }

  /// Backs [PluginContext.readSessionRecords]: the current branch's
  /// records of [customType], oldest first — so session-scoped state
  /// follows the branch it was recorded on (E5).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<Map<String, Object?>>> readPluginSessionRecords(
    String customType,
  ) async {
    final activeSession = session;
    if (activeSession == null) return const [];
    final branch = await activeSession.getBranch();
    return [
      for (final record in branch)
        if (record is CustomRecord &&
            record.customType == customType &&
            record.data is Map)
          (record.data! as Map).cast<String, Object?>(),
    ];
  }

  /// Conservative invite detector for the composer shortcut (AC7): only
  /// UNAMBIGUOUS invite forms intercept — a full `ws(s)://…?channel=`
  /// invite or a pasted `fa dap import …` command. A bare channel id (or
  /// any other prose) never does: the word "team" must stay a message.
  bool _looksLikeDapInvite(String trimmed) {
    if (trimmed.startsWith('fa dap import ')) return true;
    if (!trimmed.startsWith('wss://') && !trimmed.startsWith('ws://')) {
      return false;
    }
    return trimmed.contains('channel=') && !trimmed.contains(RegExp(r'\s'));
  }

  /// AC7: a pasted DAP invite opens the SAME `/network` join wizard
  /// (prefilled) instead of becoming an agent message. Returns false
  /// when the input is not an invite or no `/network` handler is
  /// registered (hub plugin off) — the normal message path then applies.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> tryDapInviteIntercept(String trimmed) async {
    if (!_looksLikeDapInvite(trimmed)) return false;
    final network = pluginSlashCommands['/network'];
    if (network == null) return false;
    await network(['join', trimmed]);
    return true;
  }
}
