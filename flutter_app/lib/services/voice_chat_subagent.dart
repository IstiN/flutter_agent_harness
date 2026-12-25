// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// App adapter for the voice subagent (implementation in fa_voice_app).
library;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_host_adapter.dart';
import 'package:fa_voice_app/fa_voice_app.dart' as p;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

export 'package:fa_voice_app/fa_voice_app.dart'
    hide VoiceLiveService, VoiceChatSubagent;
export 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show voiceChatSubagentSystemPrompt;

/// Thin app wrapper binding [p.VoiceChatSubagent] to an [AgentService].
class VoiceChatSubagent extends p.VoiceChatSubagent {
  /// Default context-window limit of a voice child session (tokens).
  static const int defaultContextWindowCap =
      p.VoiceChatSubagent.defaultContextWindowCap;

  /// Maximum recent voice history messages kept for a turn.
  static const int maxHistoryMessages = p.VoiceChatSubagent.maxHistoryMessages;

  /// Creates the voice subagent over [service].
  VoiceChatSubagent({
    required AgentService service,
    super.contextWindowCap,
    super.playbackStatus,
    super.liveAgentsSummary,
    super.voiceStreamControl,
    super.peerMessageSender,
  }) : super(service: VoiceHostAdapter(service));
}
