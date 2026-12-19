import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'project_mount_env.dart';

/// Product policy for the runtime working directory of a persisted chat.
///
/// Stock Fa keeps the cwd recorded in session metadata. A product opting into
/// `sharedWorkspace` instead runs every chat in the current, mount-aware
/// environment root. This is a runtime decision only: session JSONL metadata
/// remains the historical record and is never rewritten here.
final class SessionWorkspacePolicy {
  const SessionWorkspacePolicy({this.sharedWorkspace = false});

  factory SessionWorkspacePolicy.fromProduct(FaProductConfig product) =>
      SessionWorkspacePolicy(
        sharedWorkspace: product.featureFlags.contains('sharedWorkspace'),
      );

  final bool sharedWorkspace;

  String cwdForSession(ExecutionEnv env, String persistedCwd) =>
      sharedWorkspace ? env.sessionCwd : persistedCwd;
}
