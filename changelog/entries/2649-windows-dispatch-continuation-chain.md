---
type: fix
scope: ci
issue: 2649
---

- fix(ci): the `windows-app` release-train leg dispatches `build-windows.yml`
  with its full argument set again (gh-2649). The gh-2638 explanatory
  comment block sat INSIDE the step's backslash-continuation chain, so
  bash joined `\<newline>` through the next line — a `#` comment — which
  terminated the logical line there: the dispatch ran without `--title`
  and without the `-f version` / `-f create_release=false` inputs, and
  the orphaned tail executed as the command `--title` → exit 127
  (v1.0.840, run 47579919622). The child therefore built with
  `build-windows.yml` defaults (`version=auto`, `create_release=true`),
  minted a stray auto-versioned v1.0.841 draft release, and the parent
  never attached the windows installer set — cascading the gh-1832
  required-assets assert (no `fa-setup-windows-x64.exe` → no publish)
  and the vpinned marker gate (`E_PIN_PROVENANCE_MISSING`, no
  SHA256SUMS) red. The comment block now lives above the command, and
  `test/ci_2649_windows_dispatch_continuation_guard_test.dart` pins the
  shape: the whole `dispatch_and_watch` invocation must stay one logical
  line, and NO `run:` block in ci.yml may ever carry a `#` comment line
  inside a continuation chain (the shape `bash -n` cannot catch — the
  broken script was syntactically valid).
