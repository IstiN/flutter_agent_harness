/// Inline-image pipeline for the `read` tool — thin private aliases over the
/// shared pipeline in `image_pipeline.dart` (gh-1985 C3 split the part-file
/// implementation out so `inspect_image` drives the SAME settings ladder;
/// the `read`-side call sites below keep their names and shapes unchanged).
library;

import 'dart:typed_data';

import 'package:image/image.dart';
import 'package:meta/meta.dart';

import 'image_pipeline.dart';

// ---------------------------------------------------------------------------
// Image handling for the read tool (aliases over src/tools/image_pipeline.dart)
// ---------------------------------------------------------------------------

/// Internal: shared across the builtin_tools facade files.
@internal
const readSupportedImageFormats = supportedImageFormats;

/// The pipeline result type (moved to [InlineImageResult] in
/// `image_pipeline.dart`); the part-tree call sites keep the private alias.
///
/// Internal: shared across the builtin_tools facade files.
@internal
typedef ReadInlineImageResult = InlineImageResult;

/// Internal: shared across the builtin_tools facade files.
@internal
ImageFormat? readDetectImageFormat(Uint8List bytes) => detectImageFormat(bytes);
