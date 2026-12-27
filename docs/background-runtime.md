# Background Dart runtime for Drive sync and agents (all platforms)

**Status: Phases 1 and 2 landed; Phase 3a and the unified web worker (3b) landed on `fix/drive-append-operation-id` (PR #2837).**

Goal: keep the Flutter UI thread to rendering and input only. Drive sync
(`DriveSyncEngine`, hashing, snapshot serialization, flush/pull/hydrate) and,
later, the agent loop and tool execution run in ONE shared pure-Dart background
runtime: a `dart:isolate` (`Isolate.spawn`) on Android, iOS, macOS, Windows and
Linux, and a Dart-compiled Web Worker (`dart compile js -O2`) on Web. Only a
thin transport differs per platform; business logic is never duplicated.

Decisions adopted for this plan:

- All six platforms are in scope.
- One shared Dart runtime; thin platform transports only.
- The Drive JS extension (`ain-drive`) stays the provider and is reached from
  the runtime through host RPC — no second provider implementation.
- Native Drive sync (durable file-backed CAS `DriveSyncStore` and the
  desktop/mobile wiring) is part of Phase 2, because Drive sync is web-only
  today.

---

## 1. Current state (audited at `e171d0bd3f`)

### Drive sync

| Piece | Location | Notes |
|---|---|---|
| `DriveSyncEngine` | `lib/src/cloud/drive_sync_engine.dart` (+ `part` `drive_sync_auto_resolver.dart`) | Owns `_operationTail`, one FIFO for every snapshot operation |
| `DriveSyncStore` | `lib/src/cloud/drive_sync_store.dart` | `load` + CAS `save(expectedStorageRevision)`; `MemoryDriveSyncStore` |
| `HydratingEnv` | `lib/src/cloud/hydrating_env.dart` | Placeholder metadata, hydrate-on-read, write/delete/rename capture |
| `JsrDriveSyncProvider` | `lib/src/cloud/jsr_drive_sync_provider.dart` | Adapter over `JsrBridgeRemoteDriveProvider` (`lib/src/drive/jsr_drive_bridge.dart`) |
| `DriveSyncWiring`, `DriveSyncController` | `flutter_app/lib/services/cloud/` | `ChangeNotifier`s, poll/flush/retry timers |
| `IdbDriveSyncStore` | `flutter_app/lib/services/cloud/idb_drive_sync_store.dart` | Web: `__fahDriveLoad`/`__fahDriveSave` in `flutter_app/web/drive_store.js` (IndexedDB CAS). Save encodes JSON in the JS CPU worker; load decodes JSON + pending base64 on the main thread |
| Store factory | `drive_sync_store_factory.dart` | Web → IndexedDB; non-web → `MemoryDriveSyncStore` (not durable) |

- **Platform gate:** `DriveSyncWiring._defaultPlatformGate() => kIsWeb`. Desktop
  and mobile are not wired (tracked follow-up: container-relative `/drive`
  mapping, CLI-shared sessions root and `/project` excluded).
- **Provider host:** the JS extension runs in `flutter_js` (QuickJS, FFI) on
  native and in a `Worker` (`WebWorkerExtRuntime`) on web. The token is
  resolved per call by `networkSessions?.ensureFreshJwt()` on the main side.
- **Queue:** `enqueueUpload`, `enqueueDelete`, `markTooLarge`,
  `refencePending`, `flush`, `pull`, `hydrate`, `evictToBudget`,
  `resolveConflictKeepLocal` and `resolveConflictAcceptRemote` all run on
  `_operationTail`. `flush` holds it across `upload`/`delete`/`get` and
  auto-resolve (`get`, `download`, `upload`); `pull` across `changes`,
  per-item `download`, repairs, save, sandbox mutations and the inline
  auto-flush; `hydrate` across `download`; `resolveConflictAcceptRemote`
  across `download`.
- **Mitigation already landed (`e171d0bd3f`):** when
  `hasSerializedBacklog` is true, `HydratingEnv` records write/delete/rename
  capture without awaiting it.
- **Reads:** a read of local bytes returns before hydration. A placeholder read
  calls `hydrate`, which waits behind a running flush/pull. `exists`,
  `fileInfo` and `listDir` call `store.load` (full snapshot decode) on
  every call.

### Local storage

| Platform | Live sandbox | Persistence |
|---|---|---|
| Web | `MemoryExecutionEnv` + `MemoryShell` (`flutter_app/lib/sandbox/env_factory_stub.dart`) | `PersistentWebExecutionEnv` mirrors to IndexedDB (`fs_store.js`), 800 ms debounce; one envelope + per-session records; a second live instance overwrites the first (last writer wins) |
| macOS / Windows / Linux | `LocalExecutionEnv` (real files, app support dir) + host shell | Disk |
| Android / iOS | `LocalExecutionEnv` on `<documents>/fah_sandbox` + `WasiSandboxShell` (`wasm_run`) | Disk; WASM failure falls back to `MemoryShell` + `MemoryExecutionEnv` + `InMemoryFsSnapshotStore` (memory only) |

There is no OPFS. On web the IndexedDB records are a lagging mirror of the
in-memory tree, so a Web Worker cannot read or write the live files directly.
`drive_store.js` and `fs_store.js` attach helpers to `window`, which does not
exist in a worker.

### Agents and UI

- `Agent` and `agent_loop*.dart` (`lib/src/agent/`) are pure Dart (no Flutter
  imports). LLM streaming uses `package:http`.
- `AgentService` (`flutter_app/lib/services/agent_service.dart`) wraps an
  `Agent` for the chat UI, is a `ChangeNotifier`, and runs on the UI isolate on
  every platform.
- `VoiceChatSubagent` (`packages/fa_voice_app`) builds a second `Agent` from
  the same `AgentService` (tools, approval, redactor) — same isolate, same env.
- Precedent for a split: `RelayAgentService` (browser-extension panel) keeps the
  `AgentService` type in the UI while the agent, providers, tools and session
  run in the extension service worker (`dart compile js` → `sw/agent.js`),
  over a protocol of prompt / steer / delta / tool_result / status /
  approval_request.
- Ties to the UI isolate: `ChangeNotifier` + widgets; `approvalPromptHandler`
  and `askHandler`; plugin tools (calendar, contacts, health
  `MethodChannel('fah/health')`, home, notify, iCloud); `flutter_js`
  extensions and custom tools (`rootBundle`); the `ExecutionEnv` instance
  (in memory on web); mic/audio/TTS plugins.

### Existing workers

- `Isolate.run`: session parsing (`lib/src/env/isolate_session_parse_executor.dart`),
  images (`lib/src/tools/isolate_image_pipeline_executor.dart`).
- `Isolate.spawn`: `lib/src/cli/shift_hid.dart`.
- Web: `fah_cpu_worker.js` (hand-written JS, JSON/base64), pyodide Worker
  (`web_interpreters_web.dart`), extension Workers.
- No `BackgroundIsolateBinaryMessenger` / `RootIsolateToken` usage.

## 2. Target architecture

```
Flutter UI isolate / main thread            Background runtime (shared Dart)
---------------------------------           --------------------------------
widgets, input, projected view state  <-->  RuntimeProtocol messages
Host services (RPC server):                 DriveSyncEngine (lock-split)
  Drive provider (JS extension)               hashing, snapshot codec
  token (ensureFreshJwt)                      flush / pull / hydrate
  approvals / ask                             (Phase 3) Agent + loop, sessions,
  plugin tools (calendar, health, ...)                  pure-Dart tools, shell
  sandbox file RPC (web, Phase 2 only)      ExecutionEnv owned by runtime
Transport: Isolate.spawn  |  Web Worker     (native: disk; web: memory + IDB)
```

- **Shared runtime** (`lib/src/runtime/`): pure Dart, no Flutter imports. One
  entrypoint handles requests and emits events; host services are called back
  over the same channel.
- **Transports:**
  - `native_worker_transport.dart` — `Isolate.spawn`, `SendPort`/`ReceivePort`,
    typed Dart objects (no JSON needed).
  - `web_worker_transport.dart` — `Worker` + `postMessage`; messages are
    structured-cloneable maps (`toMap`/`fromMap`), `Uint8List` stays bytes.
  - `inline_transport.dart` — same runtime in the caller's isolate, for tests
    and as the fallback when a worker cannot start.
- **Host services stay on the main side:** the Drive provider (JS extension),
  token refresh, approval/ask prompts, plugin tools, audio devices. The runtime
  never holds refresh credentials; it asks for the current token per call.
- **Storage ownership:**
  - Native: the runtime opens the same sandbox directory by path (isolates share
    the disk). The mobile in-memory fallback stays inline.
  - Web Phase 2: the main thread still owns the in-memory sandbox; the Drive
    runtime reaches files through `RuntimeHostService.fileEnv` RPC.
  - Web Phase 3: the runtime owns the sandbox `MemoryExecutionEnv` and is the
    single IndexedDB writer; the UI never touches files.
- **UI projection:** the UI receives coalesced view-state events (transcript
  rows, tool status, Drive badges), at most about one update per frame
  (16–50 ms), and sends commands (prompt, steer, cancel, approve).

## 3. Platform matrix

| Platform | Runtime transport | Sandbox access from runtime | Drive provider | Notes |
|---|---|---|---|---|
| Android | `Isolate.spawn` | Disk `fah_sandbox`; memory fallback stays inline | RPC → `flutter_js` on main isolate | Check `wasm_run` shell inside a background isolate (Phase 3) |
| iOS | `Isolate.spawn` | Disk `fah_sandbox` | RPC → `flutter_js` | Same as Android |
| macOS | `Isolate.spawn` | Disk, `/project` mount excluded from Drive | RPC → `flutter_js` | Host shell processes from runtime isolate |
| Windows | `Isolate.spawn` | Disk | RPC → `flutter_js` | Path separators normalized to POSIX drive paths |
| Linux | `Isolate.spawn` | Disk | RPC → `flutter_js` | |
| Web | Web Worker, `dart compile js -O2` | Phase 2: file RPC to main; Phase 3: runtime owns memory FS + IndexedDB | RPC → extension `Worker` via main | `drive_store.js`/`fs_store.js` must use `globalThis` for worker use; no `dart:isolate` |

## 4. Lock split design (Phase 1)

- Replace the single `_operationTail` with:
  - a short **store mutex** (`_withStoreLock`) held only around `store.load`,
    snapshot merge and CAS `store.save`, retrying on
    `DriveStoreConcurrencyException` (other tabs write the same IndexedDB);
  - a **sync lane** for `flush` and `pull` (and conflict resolution), so their
    relative ordering stays as before, but they release the store mutex while
    waiting on the network;
  - `hydrate` outside the sync lane, bounded concurrency, keeping the per-path
    `_inFlight` single-flight; commits through merge-save.
- `enqueueUpload` / `enqueueDelete` / `markTooLarge` take only the store
  mutex, so they never wait on network I/O.
- Every save made after network I/O reloads the latest snapshot under the mutex
  and rebases its own change (pending operation ids, per-path rows) onto it, so
  a concurrent enqueue or hydration is never dropped.
- Concurrent `flush` calls share one in-flight flush (single-flight) and never
  send the same head operation twice.
- `pull` records a per-path local mutation generation before computing its
  updates; before writing sandbox bytes it re-checks the generation, the latest
  row's `localRevision`/pending operations, and skips the write when the local
  file changed meanwhile. `HydratingEnv` notes local writes/deletes/renames on
  the engine as soon as they land, before capture.
- `HydratingEnv` caches the snapshot metadata and refreshes it when the engine
  reports a snapshot change.

## 5. Phases

### Phase 1 — lock split, metadata cache, protocol definitions

- `lib/src/cloud/drive_sync_engine.dart`: store mutex, sync lane, network
  outside the mutex, parallel bounded hydrate, single-flight flush, rebased
  commits, pull mutation guard, snapshot-change notifications.
- `lib/src/cloud/hydrating_env.dart`: metadata cache; capture awaits only the
  short enqueue (durable) and never waits on network; local mutation notes.
- `lib/src/runtime/runtime_protocol.dart`: pure-Dart request/response/event
  envelopes, message maps, host-service RPC interfaces (Drive provider, token,
  file env, approvals/ask, plugin tools).
- Tests: concurrency tests in `test/cloud/`, protocol round-trips in
  `test/runtime/`.
- Risk: medium (sync correctness). No behavior change intended for clients.

### Phase 2 — Drive sync in the background runtime, all platforms

- Add `lib/src/runtime/drive_worker_runtime.dart` (shared entrypoint),
  `drive_engine_client.dart` (same API shape as `DriveSyncEngine` for
  `HydratingEnv`/controller), `runtime_transport.dart`,
  `native_worker_transport.dart`, `web_worker_transport.dart`,
  `inline_transport.dart`, and `web/fah_drive_worker.dart`.
- Provider and token via host RPC to the existing JS extension bridge.
- Native: durable file-backed CAS `DriveSyncStore` (JSON snapshot + revision,
  atomic rename, lock file), desktop/mobile wiring with container-relative
  `/drive` mapping.
- Web: worker uses IndexedDB Drive store directly (`globalThis` helpers); file
  access through main-side file RPC until Phase 3.
- Build: `scripts/build_product_web.dart` compiles the worker and copies it
  next to `drive_store.js`, with an output check. `aiin`
  `client/tool/build_agent_web.sh` only needs its FAH pin bumped.
- Flag: `driveSync.backgroundRuntime` (product profile), default off until
  verified; inline transport fallback on worker start failure.
- Risk: medium native, medium-high web.

### Phase 3 — agents, tools and voice subagent in the runtime

- The runtime hosts `Agent`, the loop, sessions, pure-Dart tools and the web
  `MemoryShell`, sharing file ownership with Drive.
- Web: runtime owns the sandbox and IndexedDB persistence.
- Native: runtime uses the disk env; `wasm_run` (mobile) and `flutter_js`
  either run in the isolate or are reached by RPC.
- `AgentService` becomes a projection client over the relay-style protocol;
  approvals, ask, plugin tools, mic/audio stay on the main side via RPC.
- Rollout: web first (reported lag), then desktop, then mobile, behind a flag.
- Risk: high.

## 6. Test plan

- Phase 1: `test/cloud/drive_sync_engine_test.dart`,
  `drive_sync_lazy_test.dart`, `hydrating_env_test.dart`,
  `drive_sync_store_test.dart`; browser Drive E2E
  `test/browser_ext/drive_web_e2e_test.dart`; new `test/runtime/`.
- Phase 2: protocol/transport tests on the VM isolate and in a browser worker;
  Drive suites through the client; native store CAS tests; app drive wiring
  tests on VM.
- Phase 3: relay protocol tests, chat goldens (`TZ=UTC`), voice tests, UI
  frame-time check during long bash/grep and Drive flush.

## 7. Rollout

- PR #2837 keeps the `blocked` label until the owner verifies the web app.
- Each phase lands separately; Phase 2/3 runtime paths are flag-gated and fall
  back to the inline transport.
- `aiin` web is rebuilt/deployed only when asked.


## 8. Phase 3 implementation notes

- `lib/src/runtime/agent_view_model.dart`: prepared `AgentViewModel` rows
  (formatted text, tool summary, status badge, timestamp label), snapshot /
  delta codec, and `AgentViewCoalescer` (default 32 ms).
- `lib/src/runtime/agent_worker_runtime.dart`: hosts `Agent` sessions,
  pure-Dart tools (`echo`, `bash` on the runtime-owned shell), approval
  gates and plugin-tool host RPC, and projects coalesced views.
- `lib/src/runtime/agent_runtime_client.dart`: thin client over inline,
  native isolate and Web Worker transports.
- `lib/src/runtime/native_agent_worker_transport.dart`: `Isolate.spawn`.
- Web worker entrypoint moved to `flutter_app/lib/workers/fah_runtime_worker.dart`
  so `flutter build web` does not ship the `.dart` source. `unified: true`
  makes the worker own `MemoryExecutionEnv` + `MemoryShell` + IndexedDB,
  `DriveSyncEngine` and `AgentWorkerRuntime`.
- `AgentService.backgroundAgentRuntime (no opt-in flag; active by default)` (default off) starts the
  background runtime and copies prepared rows into the existing chat
  message list. Worker start failure leaves the inline agent in place.
- Follow-up: the background agent currently exposes `echo`, `bash` and
  host plugin tools, not the full app tool registry, session persistence,
  compaction or approvals UI. Keep the flag off in production until that
  parity lands. Voice subagent shares `AgentService`, so it follows the
  same switch.


## Background Markdown pre-parsing (`android_xcore` UI projection)

Following the `android_xcore` principle, chat Markdown parsing also runs inside
the background Dart runtime rather than on the Flutter UI thread:

- `lib/src/runtime/prepared_markdown.dart` defines a pure-Dart,
  structured-cloneable AST (`PreparedMarkdownDocument`,
  `PreparedMarkdownBlock`, `PreparedMarkdownInline`) covering paragraphs,
  headings, fenced code blocks (with language), bullet/ordered lists,
  blockquotes, tables, thematic breaks, and inline bold/italic/boldItalic/code/
  strikethrough/links.
- `IncrementalMarkdownParser` caches completed leading blocks across
  streaming chunks so only the active trailing block is re-parsed on each
  delta.
- `AgentViewProjector` attaches `markdown` to each user and assistant
  `AgentTranscriptItem` inside the worker before snapshots/deltas cross the
  transport.
- `packages/fa_ui/lib/src/chat/prepared_markdown_view.dart` renders
  `PreparedMarkdownDocument` directly with the active `MarkdownStyleSheet`
  and link handler when `FaChatMessage.preparedMarkdown` is present (and has
  no inline sandbox image syntax, falling back to `MarkdownBody` when
  image widgets are required).


## Cutover status

Phase 1, Phase 2 (Drive sync in compiled Dart Web Worker + native `Isolate.spawn` + file-backed CAS store), and Phase 3 (full-parity `AgentWorkerRuntime` with `builtinTools`, JSONL session persistence, `CompactionManager`, `ApprovalManager` & `ask` over host-RPC, native disk sandbox, incremental background Markdown pre-parsing, and unified Web Worker) are complete and enabled by default with **no opt-in feature flag**. Graceful inline fallback applies only when a host/browser cannot spawn a Worker/Isolate or when an on-device browser GPU engine (`webllm`/`transformers_js`) is selected.
