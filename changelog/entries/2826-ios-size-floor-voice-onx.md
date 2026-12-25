---
type: fix
scope: ci
issue: 2826
---

- fix(ci): reseed the fa-ios size floor for the voice2voice shape —
  commit 26946bb (gh-2813) deliberately added real ONNX Runtime on iOS
  (`onnxruntime-c`/`onnxruntime-objc` 1.23.0 static pods link into the
  Runner executable: 10,178,400 -> 28,815,088 bytes, +183.1%) plus the
  `silero_vad.onnx` VAD model asset (2,327,524 bytes, NEW row), so the
  #1331 size-manifest ratchet (+5% per line / first-party TOTAL) failed
  the "Size manifest ratchet + wasm keep-set" step of every daily-publish
  testflight leg (gh-2826). Applied the ratchet's documented
  intentional-growth escape hatch — a `size_manifest.py check --reseed`
  equivalent — rewriting `scripts/size_budget/fa-ios.tsv` from the
  failing run's manifest (TOTAL 127,304,572 -> 149,863,062); the owner
  wasm keep-set (python/qjs/coreutils/lua) stays pinned and the +5%
  ratchet stays fully armed for future unintended growth. New
  `IosFaVoiceOnxRatchetTest` in `scripts/test_size_manifest.py` pins the
  ack end-to-end through the exact build-mobile invocation (gh-2073
  precedent).
