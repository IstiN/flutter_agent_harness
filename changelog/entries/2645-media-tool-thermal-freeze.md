---
type: fix
scope: core
issue: 2645
---

- fix(core): agent media tools no longer overheat the device or freeze the
  host UI (gh-2645). Three harness-side fixes behind one ticket:
  **cancellable tool execution** — the loop's plain-path executor call
  (supervision-excluded tools) now races the run `CancelToken`, so Stop
  settles an in-flight call that ignores its token instead of pinning the
  run forever; the abandoned call reports "tool not started or abandoned
  mid-flight". **Off-isolate media pipeline** — new
  `ImagePipelineExecutor` seam (`ProcessImageJob`/`KeepOriginalImageJob`/
  `StitchTilesJob`; only bytes/strings cross the seam): `read` and
  `inspect_image` consult the boot-published `imagePipelineExecutor`
  instead of calling `package:image` directly, so heavy decode/resize/
  re-encode leaves the UI isolate via `IsolateImagePipelineExecutor`
  (exported from `lib/io.dart`, published at CLI and flutter_app boot;
  web keeps the byte-identical inline default).
  **Back-pressure + re-read cost** — `AgentTool.maxConcurrent` lets a tool
  declare a decode budget the parallel batch executor enforces as a FIFO
  queue (`inspect_image` declares 2); queued calls abort promptly on Stop.
  The isolate executor caps concurrent decodes at 2 (the yoclip fix's
  budget), and the read tool caches the processed inline image keyed
  path+mtime+size (`ProcessedImageCache`, LRU 8) — a re-read of an
  unchanged photo costs a stat, not a full read + decode.
  Pinned by `test/agent/gh2645_stop_unblocks_tool_test.dart`,
  `test/agent/gh2645_max_concurrent_test.dart`,
  `test/tools/image_pipeline_executor_test.dart`, and
  `test/tools/read_image_cache_test.dart`.
