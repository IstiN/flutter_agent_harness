import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Web stub: native isolate transport is unavailable.
Future<DriveEngineClient?> startNativeDriveRuntime({
  required String containerRoot,
  required String storeDirectory,
  required DriveSyncProvider provider,
  required DriveSyncMode mode,
  required bool autoResolve,
}) async => null;

DriveSyncStore nativeFileDriveSyncStore(String directory) =>
    MemoryDriveSyncStore();

ExecutionEnv nativeDriveContainerEnv(
  ExecutionEnv inner, {
  required String containerRoot,
}) => inner;

bool get nativeDriveRuntimeAvailable => false;
