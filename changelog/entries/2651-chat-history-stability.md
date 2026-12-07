---
type: fix
scope: app
issue: 2651
---

- fix(app): the chat message list keeps the full visible history during
  streaming (gh-2651). Investigation verdict: the fa_ui list layer holds —
  the rendered list was proven stable across full streaming runs at the
  ticket's scales (30-message history, and the AC4 100+-message scale,
  both pinned in `packages/fa_ui/test/fa_chat_history_stability_test.dart`:
  mixed in-place assistant-bubble edits + tool-tile appends in one
  debounce window, frame-by-frame counts never dropping below the
  pre-stream count), so the reported yoclip_player drop lives in its
  out-of-tree adapter, not here. Two in-repo fixes behind the same
  contract: **AgentService live rows survive mid-run transcript
  rebuilds** — `rebuildTranscriptFromSession` (the over-window relief
  path runs while the agent is mid-task) cleared the transcript to
  records only, stranding the streaming assistant/thinking bubbles and
  the in-flight tool tiles; it now re-appends `liveTranscriptRows()`
  (the capture `_applyJumpedTailView` already had, hoisted onto the
  transcript facade extension — off the God class per the 2800-line
  loc ceiling). **fa_ui sync self-heal** — a diff pass that throws
  halfway used to leave `_lastSynced` diverged from the rendered
  controller list forever; the failure path now rebases the mirror on
  the controller's actual list so the next sync reconstructs instead of
  re-diffing from a stale baseline. Plus the gh-2651 diagnostic: one
  `fa_chat: stream start/end` line with the host transcript count vs
  the synced window count per stream transition. Pinned by
  `packages/fa_ui/test/fa_chat_history_stability_test.dart`
  (AC1/AC2/AC4 at both scales + E2/E3) and
  `flutter_app/test/agent_service_history_stability_test.dart`.
