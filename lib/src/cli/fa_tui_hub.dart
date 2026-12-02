// The agents-hub overlay's model machinery (issue #277), split out of
// fa_tui.dart to keep it under the repo's 2800-line gate (standalone
// library; members shared across the facade files are @internal).


import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'agent_hub_tui.dart';

import 'fa_tui.dart';

extension FaTuiModelHub on FaTuiModel {
  /// Host push of fresh hub content (open or refresh): carries the local
  /// interactive bits over so a re-push never resets the user's selection
  /// or scroll anchor.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleHubStateMsg(HubStateMsg msg) {
    // Refresh-only pushes never open a closed overlay (issue #382). The
    // guard reads the live state at handling time, so a close that raced
    // the in-flight push still wins.
    if (msg.refreshOnly && hub == null) return (this, null);
    return (copyWith(hub: msg.state.carryingFrom(hub)), null);
  }

  /// The open hub overlay owns every key; wheel scrolling moves its tree
  /// selection instead of the chat history.
  /// Internal: shared across the fa_tui facade files.
  @internal
  UiUpdate handleHubKey(KeyMsg msg) {
    // ctrl+c outranks the modal: the same double-press contract as on the
    // main path (issue #830) — press 1 aborts + hints and stays, press 2
    // exits with SIGINT parity.
    if (msg.key == 'ctrl+c') return handleCtrlCPress();
    final current = hub!;
    final (next, action) = current.handleKey(
      msg.key,
      viewport: viewportHeight - 3,
    );
    switch (action) {
      case FaHubAction.none:
        return (copyWith(hub: next), null);
      case FaHubAction.enter:
      case FaHubAction.back:
      case FaHubAction.close:
        final cleared = action == FaHubAction.close;
        return (
          // clearHub: a plain hub: null keeps the old state (no close).
          copyWith(hub: next, clearHub: cleared),
          () async {
            await callbacks.onHubAction?.call(action.name, current.selectedKey);
            return null;
          },
        );
    }
  }
}
