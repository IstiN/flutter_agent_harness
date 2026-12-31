---
type: feat
scope: deps
---

- feat(deps): fork sync phase 2 — every patched/pinned dependency now
  resolves from an IstiN-owned fork with an exact, recorded ref
  (gh-2878). `vendor/quickjs_runtime` syncs to
  `IstiN/quickjs_runtime@56187df` (0.4.10: Android bionic `-lpthread` link
  fix + bridge-level `QJS_ATOMIC_*` MSVC lowering; the three CodeQL
  widening casts are reapplied on top and the vendor pin guard moved to
  0.4.10). `vendor/dart_tui` carries the fork release metadata 2.0.1
  (`IstiN/dart_tui@c70dadf`, content already identical) with a new pin
  guard. `vendor/pty2` syncs to `IstiN/pty2@c90f42e` (0.5.8) and
  flutter_app consumes the same fork via a `../vendor/pty2` path override.
  `vendor/wasm_run*` and the inappwebview vendor/stub dirs are
  byte-identical to `IstiN/wasm_run@345b8db` /
  `IstiN/flutter_inappwebview@bfb19e45` and now carry VENDORED.md
  attribution. flutter_app git pins refresh: `fa_widgets_tool`
  `3aa82cfd`→`IstiN/fa_widgets@07c8e1e` (additive tool delta),
  `dart_git` `GitJournal@7e1b0547`→`IstiN/dart-git@e8ebb5b` (same tree +
  ownership marker), `flutter_js@74a11bf` confirmed as fork `master` HEAD.
  Tier 2 drop: `flutter_agent_memory` `^0.3.1`→`^0.4.0` root + app
  (additive embeddings/server/capability flags; capability-version guard
  moved to 0.4.). Dated deferrals recorded in `docs/vendor.md` +
  `docs/dependency-refresh.md`: dart_tui 3.7.1 / pty2 0.10.3 / wasm_run
  0.2.x rebase (fork-repo push), yoxterm 4.1.0 adoption (package rename +
  golden migration), publishing quickjs 0.4.10 / dart_tui 2.0.1 / pty2
  0.5.8 (manual first publish).
