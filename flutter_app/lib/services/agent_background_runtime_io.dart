import 'dart:io' show Platform;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';

/// False under `flutter test` (FLUTTER_TEST=true): widget and service tests
/// keep the inline agent they were written against instead of spawning a
/// real worker isolate per [AgentService.create] (lease/attach, Drive
/// mailbox and setup-screen suites hung or lost their UI hooks otherwise).
bool get backgroundAgentRuntimeAvailable =>
    Platform.environment['FLUTTER_TEST'] != 'true';

Future<AgentRuntimeClient?> startBackgroundAgentRuntime({
  Map<String, Object?> config = const {},
  Future<RuntimeHostResult> Function(RuntimeHostCall call)? hostHandler,
}) => startNativeAgentClient(config: config, hostHandler: hostHandler);
