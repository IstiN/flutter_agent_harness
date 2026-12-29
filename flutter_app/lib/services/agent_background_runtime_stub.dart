import 'package:flutter_agent_harness/flutter_agent_harness.dart';

bool get backgroundAgentRuntimeAvailable => false;

Future<AgentRuntimeClient?> startBackgroundAgentRuntime({
  Map<String, Object?> config = const {},
  Future<RuntimeHostResult> Function(RuntimeHostCall call)? hostHandler,
}) async => null;
