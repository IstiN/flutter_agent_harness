// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// App adapter for the live voice service (implementation in fa_voice_app).
library;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_host_adapter.dart';
import 'package:fa_voice_app/fa_voice_app.dart' as p;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

export 'package:fa_voice_app/fa_voice_app.dart' hide VoiceLiveService;

/// Thin app wrapper binding [p.VoiceLiveService] to an [AgentService].
class VoiceLiveService extends p.VoiceLiveService {
  /// Creates the live voice service over the active [AgentService].
  VoiceLiveService({
    AgentService? service,
    super.asr,
    super.sink,
    super.stt,
    super.tts,
    super.chat,
    super.pauseDetector,
    super.directAudioInput,
    super.levelPollInterval,
    super.voiceContextWindowCap,
    super.vadScorer,
  }) : _appService = service,
       super(service: service == null ? null : VoiceHostAdapter(service));

  final AgentService? _appService;

  @override
  AgentService? get service => _appService;
}
