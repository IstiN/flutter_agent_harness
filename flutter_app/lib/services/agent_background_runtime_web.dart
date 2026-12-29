import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'cloud/web_worker_transport.dart';

bool get backgroundAgentRuntimeAvailable => true;

/// Starts the unified web worker (sandbox + MemoryShell + Drive + agent).
Future<AgentRuntimeClient?> startBackgroundAgentRuntime({
  Map<String, Object?> config = const {},
  Future<RuntimeHostResult> Function(RuntimeHostCall call)? hostHandler,
}) async {
  try {
    final transport = await WebWorkerTransport.start(
      driveWorkerScriptUrl('fah_drive_worker.js'),
    );
    if (hostHandler != null) transport.hostHandler = hostHandler;
    await transport.startWorker({'unified': false, ...config});
    final client = AgentRuntimeClient(transport: transport);
    final ping = await client.ping().timeout(const Duration(seconds: 10));
    if (ping['ok'] != true) {
      await client.close();
      return null;
    }
    return client;
  } on Object {
    return null;
  }
}
