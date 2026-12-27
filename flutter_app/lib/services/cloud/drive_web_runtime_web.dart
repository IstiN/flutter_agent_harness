import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'web_worker_transport.dart';

bool get webDriveRuntimeAvailable => true;

/// Starts the compiled Drive Web Worker. Returns null when the worker cannot
/// start so the caller can keep the inline [DriveSyncEngine].
Future<DriveEngineClient?> startWebDriveRuntime({
  required DriveSyncProvider provider,
  required ExecutionEnv files,
  required DriveSyncMode mode,
  required bool autoResolve,
}) async {
  try {
    final transport = await WebWorkerTransport.start(
      driveWorkerScriptUrl('fah_drive_worker.js'),
    );
    transport.hostHandler = DriveRuntimeHostRouter(
      provider: DriveProviderHostHandler(provider),
      files: FileEnvHostHandler(files),
    ).handle;
    await transport.startWorker({
      'unified': false,
      'mode': mode.name,
      'autoResolve': autoResolve,
    });
    final client = DriveEngineClient(
      transport: transport,
      provider: provider,
      autoResolve: autoResolve,
    );
    final ping = await transport.send(
      const RuntimeRequest(id: 1, method: 'drive.ping'),
    );
    if (!ping.isOk) {
      await client.close();
      return null;
    }
    return client;
  } on Object {
    return null;
  }
}
