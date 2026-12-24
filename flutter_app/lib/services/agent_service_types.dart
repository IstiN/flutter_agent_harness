// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_ui/fa_ui.dart' as fa_ui show emptyResponsePlaceholder;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

typedef WindowSourceUncappedCap = ({
  int window,
  CapabilityWindowLayer source,
  int uncapped,
  int? cap,
});

/// A UI-facing chat message.
/// Shown in place of an assistant bubble when a completed turn produced
/// neither text nor tool calls — a small on-device model occasionally
/// returns an empty completion, and a blank bubble looks like a UI bug.
/// UI-only: the persisted session message keeps its real (empty) content.
/// Alias of the shared fa_ui constant.
const emptyResponsePlaceholder = fa_ui.emptyResponsePlaceholder;

/// A chat attachment already staged in the sandbox (see
/// [AgentService.stageAttachment]): [path] is the env-relative path the
/// outgoing message references; raster image attachments (see
/// [isInlineImageMimeType] — PNG/JPEG/GIF/WebP, never SVG) additionally
/// ride along inline for hosted providers.
typedef StagedAttachment = ({String path, Uint8List bytes, String mimeType});

/// Platforms whose agent runs without host-process spawning: MCP stdio
/// servers are "not applicable" there (the `config` tool refuses them —
/// issue #29 AC11); remote (`url`) MCP servers stay configurable.
/// Internal: shared across the agent_service facade files.
const noProcessPlatforms = {'web', 'android', 'ios'};
