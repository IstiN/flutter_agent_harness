// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Conditional export (gh-2645): IO platforms run the heavy media
/// pipeline (`package:image` decode/resize/re-encode) in background
/// isolates ([IsolateImagePipelineExecutor], bounded at 2 concurrent
/// decodes); web has no `dart:isolate`, so the stub returns `null` and
/// the inline pipeline keeps running on the caller's isolate.
library;

export 'image_pipeline_factory_stub.dart'
    if (dart.library.io) 'image_pipeline_factory_io.dart';
