/// `dart:isolate`-backed [ImagePipelineExecutor] (gh-2645): heavy
/// `package:image` decode/resize/re-encode work runs inside `Isolate.run`,
/// so the calling (UI) isolate never touches pixels. Exported only from
/// `lib/io.dart` — web has no isolates and keeps the inline executor.
///
/// Back-pressure (gh-2645 ask 3): a [ToolConcurrencyGate] caps concurrent
/// decodes (default 2 — the yoclip fix's budget) so N parallel image
/// reads queue instead of spawning N decode isolates; each full-res
/// decode holds tens of MB of RGBA, and unbounded parallelism is the
/// jetsam signature from the ticket. `Isolate.run` forks from the isolate
/// group (sub-ms spawn), matching the `IsolateSessionParseExecutor`
/// pinned tradeoff: per-job spawning amortizes with zero worker
/// lifecycle code.
library;

import 'dart:isolate';

import 'image_pipeline.dart' show InlineImageResult;
import 'image_pipeline_executor.dart';
import '../agent/tool_concurrency_gate.dart';

/// Runs every job in a fresh short-lived isolate, at most
/// [maxConcurrentDecodes] at a time.
final class IsolateImagePipelineExecutor implements ImagePipelineExecutor {
  final ToolConcurrencyGate _gate;

  /// The decode concurrency budget.
  final int maxConcurrentDecodes;

  IsolateImagePipelineExecutor({this.maxConcurrentDecodes = 2})
    : assert(maxConcurrentDecodes > 0, 'maxConcurrentDecodes must be positive'),
      _gate = ToolConcurrencyGate(maxPermits: maxConcurrentDecodes);

  @override
  Future<InlineImageResult> run(ImagePipelineJob job) async {
    await _gate.acquire();
    try {
      // Jobs carry only sendable state (bytes, strings, numbers); the
      // inline executor is a pure switch over them, so the closure is
      // isolate-safe.
      return await Isolate.run(
        () => const InlineImagePipelineExecutor().run(job),
      );
    } finally {
      _gate.release();
    }
  }
}
