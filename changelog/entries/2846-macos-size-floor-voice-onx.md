---
type: fix
scope: ci
issue: 2846
---

- fix(ci): reseed the macOS size floors for the voice-onx shape — the
  `onnxruntime_v2` Flutter plugin (voice2voice Silero VAD, gh-2813
  lineage) bundles its native runtime as
  `Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib` into the
  macOS app (arm64 31,679,008 / x64 35,866,048 bytes, NEW rows) next to
  the `silero_vad.onnx` VAD model asset (2,327,524 bytes, NEW row below
  the 5% share), so the #1096 size-manifest ratchet (+5% per line /
  first-party TOTAL) failed the "Size manifest + budget gate (mac zip)"
  step of the v1.0.917 build-macos legs on BOTH arches (run
  52239103490: TOTAL-1P +43.8% arm64 / +47.4% x64, 80017015 ->
  115035663 / 82733285 -> 121980767); the macOS app set never landed on
  the already-published release and the gh-2718 gate red'd
  (gh-2042: never hand-attach — the next tag train re-ships the set).
  The gate had not run since v1.0.907 (last green, TOTAL 80,082,680) —
  every train after it died earlier at the gh-2827/gh-2838/gh-2843 DMG
  failures before reaching the gate. Applied the ratchet's documented
  intentional-growth escape hatch — a `size_manifest.py check --reseed`
  equivalent against the observed v1.0.917 manifests — rewriting
  `scripts/size_budget/fa-macos-arm64.tsv` and `fa-macos-x64.tsv`; the
  #1096 size diet stays pinned (no wasm/interpreter rows in the floor,
  regrowth still fails as a NEW line) and the +5% ratchet stays fully
  armed for future unintended growth. New `MacosFaVoiceOnxRatchetTest`
  in `scripts/test_size_manifest.py` pins the ack end-to-end through the
  exact build-macos invocation for BOTH arches (gh-2826/gh-2073
  precedent).
