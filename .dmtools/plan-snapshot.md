# gh-2645 plan — harness-side fixes for mobile media-tool overheating/freeze

Ticket asks (harness side): (1) Stop must abort in-flight tool calls; (2) heavy
tool handlers run off the UI isolate by default in the dispatcher; (3) media
tool back-pressure (small concurrency budget); (4) avoid repeated decode/full
reads (cache per path+mtime).

- [x] T1 — Stop unblocks an in-flight tool call that ignores its token.
  what: in `_executePreparedToolCall`'s plain path, race the executor future
        against `cancelToken.onCancel`; on cancel return the aborted error
        result immediately instead of awaiting the un-killable tool future.
        Supervised path already unblocks via graceGate — leave it.
  verify: `dart test test/agent/gh2645_stop_unblocks_tool_test.dart` — a tool
        that never completes + mid-tool abort ends the run promptly with an
        aborted error tool result.
- [x] T2 — Isolate-backed media pipeline with injectable executor seam.
  what: `ImagePipelineExecutor` interface + sealed `ImagePipelineJob`s
        (process / keep / stitch) in `lib/src/tools/image_pipeline_executor.dart`;
        const inline default keeps today's behavior (web-safe);
        `IsolateImagePipelineExecutor` (Isolate.run) exported from lib/io.dart;
        thread through readFileTool / inspectImageTool / builtinTools /
        wireAgentCore HostServices; flutter_app conditional factory
        (session_parse_factory pattern) wired into agent_service.
  verify: `dart test test/tools/image_pipeline_executor_test.dart` (inline
        parity + isolate impl produces identical results on the VM) and
        read/inspect wiring tests still green.
- [x] T3 — Back-pressure: bounded media decode concurrency.
  what: (a) `AgentTool.maxConcurrent` enforced by the loop's parallel batch
        executor as a per-tool queue (slot freed before next call starts;
        queued calls abort promptly on token cancel; sequential mode
        unaffected); inspect_image declares 2. (b) the isolate pipeline
        executor gates concurrent decodes (2) so N parallel image reads
        cannot spawn N decode isolates.
  verify: `dart test test/agent/gh2645_max_concurrent_test.dart` — 4 parallel
        calls on a maxConcurrent:2 tool run at most 2 at once; cancel while
        queued returns aborted. Pipeline gate: concurrent process jobs cap
        at 2 in-flight decodes.
- [x] T4 — Read-side decode cache per path+mtime+size.
  what: small LRU in readFileTool (and inspect's per-path prep) keyed
        path+mtimeMs+size (stat via env.fileInfo); hit skips readBinaryFile +
        decode, returns the cached InlineImageResult; model-dependent
        branching still runs per call.
  verify: `dart test test/tools/read_image_cache_test.dart` — second read of
        the same image does not re-read bytes (env probe counts) and returns
        identical payload; changed mtime re-reads.

## Decisions
- Follow the `SessionParseExecutor` precedent for the isolate seam (interface
  in lib/src, IO impl exported from lib/io.dart, app conditional factory).
  No host-capability matrix entry: injection-only, no host-visible surface.
- Keep the executor seam sealed over the three byte-pipeline shapes actually
  used (process/keep/stitch) — `Image` objects never cross the boundary.
- Loop-level throttle is opt-in per tool via `AgentTool.maxConcurrent`
  (default null = unlimited) — no global serialization of read/bash.
- Decode cache stores `InlineImageResult` only (payload, not the final tool
  result): per-call model/vision branching stays live.

## Open questions
- yoclip-side custom tools (video_probe etc.) live in the app repo, not here —
  this leg ships the dispatcher mechanisms; the app adopts them in its own leg.
- .ips crash log not yet available (device locked); not needed for these
  generic fixes.
