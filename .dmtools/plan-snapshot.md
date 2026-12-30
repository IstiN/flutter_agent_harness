# gh-2863 plan — narrow Voice Chat must cover the active chat route

## Root cause (short)

On narrow, `pushNarrowChat` pushes a `MaterialPageRoute` ON TOP of the shell
route, but `_presentVoiceChatApp` renders the presented Voice Chat app inside
the shell's own `Stack` (`buildNarrowBody`), which is BELOW that route. The
presentation state is set correctly (call starts), yet the user still sees the
chat — Voice Chat is hidden underneath.

## Fix approach

When the Voice Chat app is presented on narrow while a root route covers the
shell (`Navigator.canPop()`), surface the SAME presentation (same
`MessengerAppPresentation`, same `JsAppView` GlobalKey → one live mount) on a
dedicated full-screen route pushed above the covering route. The shell's
`Stack` stops composing the surface while the route owns it (no GlobalKey
duplication). `presentationReveal` drives the route layer's fade in/out exactly
as it drives the shell-Stack surface today. Minimize/close/system-back remove
the route layer and reveal the covering route (the chat) underneath; the
minimized app stays alive offstage in the shell `Stack` exactly like wide does.
Wide (`isNarrow == false`) never pushes the layer.

## Tasks

- [x] T1 (RED): reproducing widget test — narrow 390x844 shell, listed
      session, chat route pushed, tap the composer Voice button → expect the
      voice presentation route layer on top (route key present, voice panel
      hit-testable, chat composer NOT hit-testable). Predicted RED failure:
      no route layer exists — `narrowVoicePresentationRoute` key findsNothing
      because the surface is composed in the shell Stack below the chat route.
  - verify: `flutter test test/wide_layout_shell_voice_route_test.dart` —
    RED exactly at the route-layer assertion.
- [x] T2: state fields + refresh funnel — `narrowPresentationRoute`,
      `narrowPresentationRefresh`, `setState` override in
      `WideLayoutShellState` (wide_layout_shell.dart); keep the file under the
      2800-line gate by moving `_voiceChatAppInfo`, `voiceAgentTitle`,
      `voiceAgentFolder` into the new facade file.
  - verify: `dart analyze flutter_app/lib/ui/widgets` clean; line count < 2800.
- [x] T3: new facade file `wide_layout_shell_voice_route.dart` —
      `presentNarrowPresentationAboveRoute()` (push above covering route;
      buried-route swap), `minimizePresentedAppOverNarrowRoute()` /
      `dismissPresentedSurfaceOverNarrowRoute()` (reveal reverse →
      removeRoute → clear state same frame), `teardownNarrowPresentationRoute`,
      `foldNarrowPresentationIntoWide` (resize), route builder (fade driven by
      `presentationReveal`, PopScope back = minimize), `_NarrowPresentationHost`
      refresh widget.
  - verify: T1 test GREEN; no GlobalKey duplication.
- [x] T4: wire-in — `_presentVoiceChatApp` calls
      `presentNarrowPresentationAboveRoute()` after `presentSurface()`;
      `minimizePresentedApp`/`dismissPresentedSurface` delegate to the
      narrow-route branches; `didChangeDependencies` narrow→wide folds the
      route layer; `buildNarrowBody` guard skips composing the surface (and
      dock) while the route owns it.
  - verify: all voice-route tests green.
- [x] T5: edge-case tests — minimize returns to the same chat with the call
      alive offstage; system back = minimize; close stops into the existing
      close lifecycle; re-open restores on top with exactly ONE
      VoiceChatPanelView; resize narrow→wide folds the layer; launcher open
      with no covering route keeps the shell-Stack surface (no route layer).
  - verify: `flutter test test/wide_layout_shell_voice_route_test.dart` green.
- [x] T6: existing coverage — wide shell suite + voice panel tests
      unaffected.
  - verify: `flutter test test/wide_layout_shell_actions_test.dart
      test/wide_layout_shell_sidebar_resize_test.dart test/voice_chat_panel_test.dart`
      green.
- [x] T7: golden `voice_chat_narrow_overlay` — 390x844 real fonts, eyes on
      pixels, `scripts/check_goldens.py` green.
  - verify: `flutter test test/goldens` + `python3 scripts/check_goldens.py`.
- [x] T8: full suite — final revision run.
  - verify: `flutter test` (flutter_app) green, no new failures.

## Decisions

- Back button on the presentation layer = MINIMIZE (keep the live call,
  return to the chat) — the ticket's OQ-1 proposal, pinned by test.
- The covering route (chat) stays mounted underneath; the layer pops above
  it; the minimized voice app stays alive offstage in the shell Stack (same
  keep-alive model as wide).
- The layer hosts the presented surface generically (whatever
  `appPresentation` is), but only the Voice Chat presentation path pushes it
  — JS apps keep their existing root-route fallback (`_presentJsApp`).
- Route removal uses `Navigator.removeRoute` (no pop disposition entanglement
  with PopScope; instant, same-frame GlobalKey reparent).
- Resizing narrow→wide folds the layer (`fullScreen=false`, reveal=0) so wide
  shows the standard docked/presented surface (AC5/E5).

## Open questions

- Launcher return target (OQ-3): launcher Voice Chat tile with NO covering
  route uses today's shell-Stack surface (no layer) → close returns to the
  launcher section as today. Unchanged by this fix.
- Panel UI widget state across minimize on the route layer: the view element
  remounts into the shell's offstage copy; the call itself (`VoiceLiveService`)
  survives — same "recreates cleanly per existing policy" allowance as E5.
