/// Injectable execution seam for the heavy media pipeline (gh-2645).
///
/// `package:image` decode/resize/re-encode of a full-resolution photo costs
/// seconds of CPU; when a tool handler runs it on the caller's isolate that
/// work freezes the host's UI thread (gh-2645: the iOS app's Stop button
/// went unresponsive while agent image reads decoded on the UI isolate).
/// Tools that build inline image payloads consult [imagePipelineExecutor]
/// instead of calling `processImage` / `keepOriginalImage` / the stitch
/// path directly, so an IO host can swap in the
/// `IsolateImagePipelineExecutor` (exported from `lib/io.dart`) and push
/// the pixels off the UI isolate. Web has no isolates and keeps the inline
/// executor — the default — which is byte-identical to calling the
/// pipeline functions directly.
///
/// Only `Uint8List` / `String` / numbers cross the seam: `Image` objects
/// never leave the executor.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' show ImageFormat;

import 'image_pipeline.dart';
import 'inspect_image_stitch.dart' show stitchTiles;

/// One unit of heavy media work for an [ImagePipelineExecutor].
sealed class ImagePipelineJob {
  const ImagePipelineJob();
}

/// `processImage`: normalize, shrink to the dimension/base64 budget, build
/// the inline payload.
final class ProcessImageJob extends ImagePipelineJob {
  const ProcessImageJob({
    required this.bytes,
    required this.format,
    required this.maxDimension,
    required this.maxBase64Bytes,
  });

  final Uint8List bytes;
  final ImageFormat format;
  final int maxDimension;
  final int maxBase64Bytes;
}

/// `keepOriginalImage`: keep the original bytes when they already fit the
/// inline budget (EXIF-baked), else fall through to the process ladder.
final class KeepOriginalImageJob extends ImagePipelineJob {
  const KeepOriginalImageJob({
    required this.bytes,
    required this.format,
    required this.maxBase64Bytes,
  });

  final Uint8List bytes;
  final ImageFormat format;
  final int maxBase64Bytes;
}

/// The `inspect_image` stitch path: decode the labeled tile PNGs, compose
/// them into one grid image, and ride the same base64 budget ladder a
/// single image gets (a huge stitch shrinks before the call).
final class StitchTilesJob extends ImagePipelineJob {
  const StitchTilesJob({required this.tiles, required this.maxBase64Bytes});

  /// Base64-encoded PNG tiles, in ride order.
  final List<String> tiles;
  final int maxBase64Bytes;
}

/// Runs one heavy media job. Implementations may run it inline, on a
/// short-lived isolate, or on a worker pool — the result is the same
/// payload either way. Heavy work SHOULD be cancellable at the job
/// boundary only: a cancelled run discards the result, an in-flight
/// decode cannot be interrupted mid-pixels.
abstract interface class ImagePipelineExecutor {
  Future<InlineImageResult> run(ImagePipelineJob job);
}

/// The default executor: run the pipeline functions synchronously on the
/// caller's isolate. Byte-identical to the pre-seam direct calls, so
/// hosts that never opt in keep today's behavior exactly.
final class InlineImagePipelineExecutor implements ImagePipelineExecutor {
  const InlineImagePipelineExecutor();

  @override
  Future<InlineImageResult> run(ImagePipelineJob job) async {
    return switch (job) {
      ProcessImageJob() => processImage(
        job.bytes,
        job.format,
        maxDimension: job.maxDimension,
        maxBase64Bytes: job.maxBase64Bytes,
      ),
      KeepOriginalImageJob() => keepOriginalImage(
        job.bytes,
        job.format,
        maxBase64Bytes: job.maxBase64Bytes,
      ),
      StitchTilesJob() => _runStitch(job),
    };
  }

  /// The `inspect_image` stitch path, verbatim: decode tiles (EXIF-baked),
  /// compose, then the same budget ladder a single image rides.
  static InlineImageResult _runStitch(StitchTilesJob job) {
    final tiles = [
      for (final tile in job.tiles) decodeImageOriented(base64Decode(tile)),
    ];
    final composite = Uint8List.fromList(stitchTiles(tiles));
    if (base64Length(composite) >= job.maxBase64Bytes) {
      return processImage(
        composite,
        ImageFormat.png,
        maxBase64Bytes: job.maxBase64Bytes,
      );
    }
    final image = decodeImageOrThrow(composite);
    return InlineImageResult(
      mimeType: mimeTypeForImageFormat(ImageFormat.png)!,
      base64: base64Encode(composite),
      width: image.width,
      height: image.height,
      resized: false,
      outputWidth: image.width,
      outputHeight: image.height,
    );
  }
}

/// LRU cache of processed inline-image payloads (gh-2645 ask 4): an agent
/// that re-reads the same image — several tool calls over one photo —
/// otherwise re-reads the full file and re-runs the decode each time.
/// Callers key entries by an identity string that includes the file's
/// stat (path + mtime + size), so any change to the file invalidates.
/// Capacity bounds memory: 8 full-res inline payloads (~a few MB each).
final class ProcessedImageCache {
  ProcessedImageCache({this.capacity = 8})
    : assert(capacity > 0, 'capacity must be positive');

  final int capacity;
  final _entries = <String, InlineImageResult>{};

  /// Returns the cached payload for [key] (refreshing its recency), or
  /// null on a miss.
  InlineImageResult? get(String key) {
    final value = _entries.remove(key);
    if (value == null) return null;
    _entries[key] = value;
    return value;
  }

  /// Stores [value] under [key], evicting the least-recently-used entry
  /// past [capacity].
  void put(String key, InlineImageResult value) {
    _entries.remove(key);
    _entries[key] = value;
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
  }
}

/// Boot-published process-global executor (the `imageRegistryConfig`
/// precedent): IO hosts publish the isolate-backed executor at boot; web
/// and every test keep the inline default. Tests that swap it MUST
/// restore the previous value.
ImagePipelineExecutor imagePipelineExecutor =
    const InlineImagePipelineExecutor();
