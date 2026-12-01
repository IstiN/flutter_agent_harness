/// The settings-hub user-config re-sync hook of [AgentCli] (gh-1572
/// rework). Split out of `settings_flow.dart` for the repo's 2800-line
/// size gate. A facade library importing `agent_cli.dart`, so the
/// extension reaches the class's public/@internal surface with no other
/// change.
library;

import 'package:meta/meta.dart';

import 'agent_cli.dart';

extension SettingsConfigSyncFlow on AgentCli {
  /// Fires [AgentCliConfig.onUserConfigFileChanged] — a sanctioned direct
  /// write to the USER config file just landed, and the executable holds
  /// a boot-time snapshot of that file that its whole-file saves copy
  /// from. Without the re-sync the next `persistConfig()` re-rendered the
  /// stale boot values OVER the flow's write: a cleared context cap
  /// resurrected, an `auto_update: false` re-added, a global compaction
  /// pick overwritten, a ttsr rule toggle and an mcp server edit lost
  /// (gh-1572 rework). Awaited, so the freshest on-disk truth is what the
  /// next save sees. No-op on hosts without the hook (tests, web).
  ///
  /// The complete writer roster (every direct USER-config write in the
  /// settings hub fires this next to its success line):
  /// `upsertConfigYaml` (user-scope wins), `_clearContextCap`,
  /// `_dropAutoUpdateKey`, `_removeCapabilityYaml`, `writeTtsrSection`,
  /// `writeMcpSection`. Project-scope writes touch the project file the
  /// snapshot does not track — they do not fire it. A NEW settings flow
  /// that writes the user config directly MUST fire this next to its
  /// write, or the next persist resurrects the pre-write values.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> notifyUserConfigFileChanged() async {
    final hook = config.onUserConfigFileChanged;
    if (hook != null) await hook();
  }
}
