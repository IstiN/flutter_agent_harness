// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// IO platforms (gh-2645): the isolate-backed media pipeline — heavy
/// `package:image` decode/encode runs off the UI isolate, capped at 2
/// concurrent decodes.
ImagePipelineExecutor? createImagePipelineExecutor() =>
    IsolateImagePipelineExecutor();
