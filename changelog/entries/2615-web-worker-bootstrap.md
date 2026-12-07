---
type: fix
scope: js-ext
issue: 2615
---

- fix(js-ext): gh-2615 web product extensions never committed —
  `AppExtensionService` fed EVERY engine the flutter_js send-message
  bootstrap, and `WebWorkerExtRuntime` (which needs the post-message
  transport) threw
  `ext: send-message transport requires the flutter_js sendMessage global`
  during worker script evaluation, so no product extension could ever
  register on web and the drive pane stayed blank forever. The host now
  prefers a runtime-owned bootstrap: engines implementing the new
  `ExtRuntimeBootstrap` seam (`jsr_runtime.dart`) supply their own
  transport + core composition — the web worker declares the new
  `kExtBootstrapWebWorkerJs` (`kExtTransportPostMessageJs` + core) — while
  every other engine (flutter_js, qjs-process, fakes) keeps evaluating the
  host-configured default, so CLI/parity compositions are unchanged. The
  drive-capability prefix (`globalThis.__extCaps = {drive: true}`) composes
  over either source. A chrome reproduction test drives the production
  `AppExtensionService` wiring through a real `WebWorkerExtRuntime` and
  asserts `__extCommit` resolves and `jsr.ext.drives.registerProvider`
  lands (quota round-trips the worker).
