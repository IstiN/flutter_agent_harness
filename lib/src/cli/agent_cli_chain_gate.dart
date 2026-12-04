/// Chain-gate members of [AgentCli] (issue #2226): the smart wake gate's
/// construction and its persisted chain state (budget spend + loop
/// windows). A facade library importing `agent_cli.dart`, so the
/// extension reaches the class's public/@internal surface.
library;

import 'dart:async';
import '../messaging/chain_loop_guard.dart';
import '../messaging/chain_state_store.dart';
import '../messaging/inbox_wake_policy.dart';
import '../messaging/messaging_config.dart';

import 'agent_cli.dart';

extension AgentCliChainGate on AgentCli {
  /// Builds the policy + its persistence. The constructor forces the
  /// `late final` policy before starting the restore, so `config` and the
  /// late [messagesRoot] are safe and the guard exists at boot. The store's
  /// path closure dereferences the root only at load/save time (both
  /// post-wiring). Absent `messaging:` section = the defaults, not a bypass.
  InboxWakePolicy buildInboxWakePolicy() {
    final messaging = config.messaging ?? const MessagingConfig();
    final store = ChainStateStore(
      env: env,
      path: () => '$messagesRoot/_chain/state.json',
      onError: logDiagnostic,
    );
    final guard = ChainLoopGuard(
      similarityThreshold: messaging.loopDetection.similarityThreshold,
      stuckRounds: messaging.loopDetection.stuckRounds,
      budgetTokens: messaging.chainBudgetTokens,
      enabled: messaging.loopDetection.enabled,
    );
    chainState = (store, guard);
    return InboxWakePolicy.forConfig(messaging, guard);
  }

  /// Kicks the one-shot chain-state restore; called after the fabric
  /// wiring names [messagesRoot].
  void startChainStateRestore() {
    // Force the lazy policy NOW: buildInboxWakePolicy is the one place
    // that assigns chainState. Reading chainState before this access made
    // boot restore a permanent no-op and the next save overwrite the old
    // snapshot with a fresh budget.
    inboxWakePolicy;
    final chain = chainState;
    if (chain == null) return;
    final (chainStore, chainGuard) = chain;
    chainStateRestored = chainStore.load().then((snapshot) {
      if (snapshot != null) chainGuard.restore(snapshot);
    });
  }

  /// Persists the chain state after a spend/pause/reset (best-effort).
  Future<void> persistChainState() async {
    final chain = chainState;
    if (chain == null) return;
    final (chainStore, chainGuard) = chain;
    await chainStore.save(chainGuard.snapshot());
  }
}
