import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';

Future<DriveEngineClient?> startNativeDriveRuntime({
  required String containerRoot,
  required String storeDirectory,
  required DriveSyncProvider provider,
  required DriveSyncMode mode,
  required bool autoResolve,
}) {
  return startNativeDriveClient(
    config: NativeDriveWorkerConfig(
      containerRoot: containerRoot,
      storeDirectory: storeDirectory,
      mode: mode,
      autoResolve: autoResolve,
    ),
    providerHost: DriveProviderHostHandler(provider),
    provider: provider,
  );
}

DriveSyncStore nativeFileDriveSyncStore(String directory) =>
    FileDriveSyncStore(directory);

ExecutionEnv nativeDriveContainerEnv(
  ExecutionEnv inner, {
  required String containerRoot,
}) => DriveContainerEnv(inner, containerRoot: containerRoot);

bool get nativeDriveRuntimeAvailable => true;
