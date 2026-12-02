/// Built-in agent tools for the CLI harness: file read, file write,
/// directory listing, and shell execution — all on top of the abstract
/// [ExecutionEnv] (never `dart:io` directly), so the same tools run against
/// [MemoryExecutionEnv] in tests or a browser-storage-backed env on web.
///
/// Shaped after pi-mono's built-in tools (`packages/coding-agent/src/core/
/// tools/{read,write,ls,bash}.ts`): same tool names (`read`, `write`, `ls`,
/// `bash`), same JSON-schema parameters, same output-truncation limits
/// ([defaultToolMaxLines] lines / [defaultToolMaxBytes] bytes, whichever is
/// hit first), and the same continuation notices so the model knows how to
/// page through truncated output.
///
/// The `edit` tool additionally ports oh-my-pi's hashline patch language
/// (`packages/hashline`): the model may pass a `patch` with `[path#TAG]`
/// section headers and `SWAP`/`DEL`/`INS` ops anchored on line numbers from
/// a hashline-mode `read`; a stale tag is rejected before any write. The
/// `read` tool's `hashline` parameter emits the numbered, tag-carrying
/// output those anchors cite, and both tools share one session
/// [HashlineSnapshotStore] (see [builtinTools]).
///
/// Deliberate divergences from the TypeScript originals:
///
/// - [readFileTool] image support runs in-process on `package:image` instead
///   of pi's Photon/WASM worker; the pipeline matches pi's
///   `utils/image-process.ts` (EXIF orientation baking, pass-through within
///   limits, PNG-then-JPEG byte-budget ladder at 4.5MB base64).
/// - The `bash` tool does not spill truncated output to a temp file (pi's
///   `fullOutputPath`); the truncation notice omits the path. Streaming
///   `onUpdate` partials and pi's `commandPrefix`/spawn hooks are also
///   deferred.
/// - [writeFileTool] reports UTF-8 bytes (pi reports `String.length`, which
///   is UTF-16 code units mislabeled as bytes).
/// - The hashline port covers the line-range ops only (`SWAP`/`DEL`/`INS.*`);
///   omp's tree-sitter block ops (`SWAP.BLK`/`DEL.BLK`/`INS.BLK.POST`), file
///   ops (`REM`/`MV`), boundary-repair leniency, and diff-based stale-anchor
///   auto-remap are skipped (see `lib/src/hashline/`).
library;

import 'dart:async';

import '../agent/agent_tool.dart';
import '../config/config_tool.dart';
import '../config/config_service.dart';
import '../cube/network_gate.dart';
import '../env/execution_env.dart';
import '../hashline/hashline.dart';
import '../lsp/lsp_tool.dart';
import '../mcp/mcp_manager.dart';
import '../model.dart';
import '../redact/redaction_types.dart';
import '../types.dart';
import '../web_search/web_search.dart';
import 'bash_auto_background.dart';
import 'inspect_image.dart';
import 'password_prompt.dart';
import 'shell_jobs.dart';
import 'sqlite/sqlite_reader.dart';
import 'builtin_tools_ls.dart';
import 'builtin_tools_write_edit.dart';
import 'builtin_tools_read.dart';
import 'builtin_tools_bash.dart';

// gh-1985 C3: the inline-image ladder lives in `image_pipeline.dart` now;
// these re-exports keep this library's public surface (and the existing
// tests that import it directly) stable.
export 'image_pipeline.dart'
    show
        InlineImageResult,
        bakeExifOrientation,
        base64Length,
        clampToMaxDimension,
        decodeImageOrThrow,
        detectImageFormat,
        fitImageAtSize,
        mimeTypeForImageFormat,
        nextShrinkStep,
        processImage,
        resizeInlineImage,
        shrinkInlineImageToFit,
        shrinkStepStalls;

export 'tool_format.dart' show formatToolSize;

// Partless transition (gh #2546): the former `part` files are real libraries
// now; these exports keep this library's public surface (and the barrel's)
// byte-identical — only the names the single library exposed before.
export 'builtin_tools_read.dart' show defaultArchiveListLimit, readFileTool;
export 'builtin_tools_write_edit.dart' show editFileTool, writeFileTool;
export 'builtin_tools_ls.dart' show listDirTool;
export 'builtin_tools_bash.dart'
    show
        bareForegroundSleepSeconds,
        bashJobTool,
        bashShellSyntaxHint,
        bashTimeoutStatus,
        foregroundSleepDenial,
        maxForegroundSleepSeconds,
        shellFlavorGuidance,
        shellTool,
        timeoutSecondsFromMessage;


/// Default line limit for tool output truncation (pi's `DEFAULT_MAX_LINES`).
const defaultToolMaxLines = 2000;

/// Default byte limit for tool output truncation (pi's `DEFAULT_MAX_BYTES`).
const defaultToolMaxBytes = 50 * 1024;

/// Default entry cap for the `ls` tool (pi's `DEFAULT_LIMIT`).
const defaultLsEntryLimit = 500;

/// Transient-failure retries for foreground bash runs: timeout-class
/// failures (a hung transport, or the model's own per-call cap) are
/// retried up to this many times — 3 attempts total — before the error
/// surfaces. Aborts and real command failures never retry.
const bashToolMaxRetries = 2;

/// Creates the four built-in tools ([readFileTool], [writeFileTool],
/// [listDirTool], [shellTool]) bound to [env].
///
/// [snapshots] is the session-scoped hashline snapshot store shared by the
/// `read` and `edit` tools: hashline-mode reads mint the content tags that
/// hashline edit patches cite, and edits mint fresh tags for follow-ups.
/// Defaults to a fresh store — one per [builtinTools] call, i.e. one per
/// agent session.
///
/// When [webSearch] is provided, the `web_search` and `web_fetch` tools are
/// registered with it (provider chain resolved from the config; keyless
/// DuckDuckGo works with all defaults).
///
/// When [networkGate] is provided, it gates every model-invoked web egress
/// of the web tools (issue #682): `null` — no cube — keeps the requests on
/// the unwrapped client, byte-identical to pre-gate runs.
///
/// When [sqlite] is provided, the `read` tool resolves SQLite database
/// targets (`data.db:table`); without an engine (e.g. web hosts, where FFI
/// is unavailable) such reads return a clean "not supported" note.
///
/// When [lsp] is provided, the `lsp` tool is registered (diagnostics /
/// definition / references / rename backed by a language server). Only
/// process-capable hosts (CLI/desktop) pass it — the process transport
/// factory lives in `lib/io.dart`; web/stub construction leaves the tool
/// out.
///
/// When [config] is provided, the `config` tool is registered (the
/// `check|path|get|set` ops over [ConfigService] — issue #29 S3). Hosts
/// without a config service (tests of individual tools, minimal embeds)
/// leave it out.
///
/// When [mcp] is provided, the tools of currently CONNECTED MCP servers are
/// included (as `mcp__<server>__<tool>`); servers connect in the background
/// after startup, so the host must additionally listen to
/// `McpManager.onChanged` to re-register late arrivals (see `AgentCli`).
///
/// [model] is forwarded to [readFileTool] for the non-vision image note.
///
/// gh-1984 media parity: [vision] is the host's live vision-slot resolver
/// (per read, so `/models set` edits apply without a restart); with a
/// non-vision chat model the `read` auto-route describes images through it
/// (the `images.autoInspect` knob reads the process-global registry
/// config unless [autoInspect] overrides). [onImageUsage] forwards the
/// side-call's usage to the host's /cost meter. [mediaFileReadNotes] opts
/// the host into the audio/video read notes (AC10) — hosts whose media
/// surface differs (the app's transcriptionTool/read_video) leave it off.
List<AgentTool> builtinTools(
  ExecutionEnv env, {
  HashlineSnapshotStore? snapshots,
  WebSearchConfig? webSearch,
  CubeNetworkGate? networkGate,
  ConfigService? config,
  Model? Function()? model,
  SqliteEngine? sqlite,
  LspToolConfig? lsp,
  McpManager? mcp,
  ShellJobRegistry? shellJobs,
  PasswordPromptCallback? onPasswordPrompt,
  RedactionConfig? redactionConfig,
  Set<String> Function()? approvedSecretLiterals,
  Duration shellAutoBackgroundAfter = const Duration(
    seconds: defaultShellAutoBackgroundSeconds,
  ),
  Future<InspectImageConfig?> Function()? vision,

  /// TEST SEAM (gh-1984 review thread 8): no production caller passes
  /// this — hosts read the boot-published process-global
  /// `images.autoInspect` knob (`imageRegistryConfig`) inside `read`.
  /// Passing it here would fork a host from the process-global truth;
  /// it exists so the tests can fault-inject without mutating the
  /// global (same spirit as [builtinText]).
  bool Function()? autoInspect,
  void Function(Usage usage)? onImageUsage,
  bool mediaFileReadNotes = false,
  bool Function()? transcribeAvailable,
}) {
  final store = snapshots ?? HashlineSnapshotStore();
  return [
    readFileTool(
      env,
      snapshots: store,
      model: model,
      sqlite: sqlite,
      vision: vision,
      autoInspect: autoInspect,
      onImageUsage: onImageUsage,
      mediaFileReadNotes: mediaFileReadNotes,
      transcribeAvailable: transcribeAvailable,
    ),
    writeFileTool(env),
    editFileTool(env, snapshots: store),
    listDirTool(env),
    shellTool(
      env,
      jobs: shellJobs,
      onPasswordPrompt: onPasswordPrompt,
      redactionConfig: redactionConfig,
      approvedSecretLiterals: approvedSecretLiterals,
      autoBackgroundAfter: shellAutoBackgroundAfter,
    ),
    if (shellJobs != null) bashJobTool(shellJobs),
    if (lsp != null) lspTool(env, config: lsp),
    if (webSearch != null) ...[
      webSearchTool(config: webSearch.withNetworkGate(networkGate)),
      webFetchTool(env: env, config: webSearch.withNetworkGate(networkGate)),
    ],
    if (config != null) configTool(config),
    ...?mcp?.tools,
  ];
}
