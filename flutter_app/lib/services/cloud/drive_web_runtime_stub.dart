import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Non-web stub: the Dart Web Worker transport is unavailable.
Future<DriveEngineClient?> startWebDriveRuntime({
  required DriveSyncProvider provider,
  required ExecutionEnv files,
  required DriveSyncMode mode,
  required bool autoResolve,
}) async => null;

bool get webDriveRuntimeAvailable => false;
