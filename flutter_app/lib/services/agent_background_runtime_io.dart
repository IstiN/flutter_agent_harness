import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';

bool get backgroundAgentRuntimeAvailable => true;

Future<AgentRuntimeClient?> startBackgroundAgentRuntime({
  Map<String, Object?> config = const {},
  Future<RuntimeHostResult> Function(RuntimeHostCall call)? hostHandler,
}) => startNativeAgentClient(config: config, hostHandler: hostHandler);
