/// The gh-2607 host-side endpoint factory: turns the parsed `memory.sync:`
/// config into a hosted [MemoryReplica] (plus the identity headers it
/// rides). Pure Dart — the io host hands in its environment VIEW (bin/fah
/// passes `Platform.environment`), so no `dart:io` and no secret handling
/// beyond "read the env var NAME once into a header".
///
/// The token lives ONLY in the resolved `Authorization` header: the
/// config object knows the env-var NAME ([MemorySyncConfig.tokenEnv]),
/// never the value — no new secrets on runners, no interactive auth.
library;

import 'dart:math';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

import '../../memory_config.dart';
import 'memory_replica.dart';

/// Environment variable the legs already carry for runner identity
/// (explicit config wins over it, the host fallback wins last).
const fahRunnerIdEnv = 'FAH_RUNNER_ID';

/// The per-process instance nonce behind [MemorySyncEndpoint
/// .defaultRunnerId]: minted ONCE per process from a secure RNG, so every
/// replica this process creates shares one stable, unique identity even
/// when the host fallback (a shared checked-out absolute path) collides.
final String _processNonce = () {
  final random = Random.secure();
  return List.generate(
    6,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}();

/// The sync endpoint factory (see the library docs).
abstract final class MemorySyncEndpoint {
  /// A machine-unique default runner id: [stem] (the shared project root
  /// / cwd) plus a per-process nonce. Two ephemeral legs that check out
  /// the SAME absolute path must never mint colliding op ids — with the
  /// old `fa-<cwd>` default, `fa-<cwd>@1:add` collided across legs and
  /// the merge engine silently dropped the second offline-queued note.
  /// Stable within one process (the header resolution and the controller
  /// clock must agree on the identity).
  static String defaultRunnerId(String stem) => '$stem#$_processNonce';

  /// The identity headers for [config]: the runner id (explicit config →
  /// `FAH_RUNNER_ID` → [fallbackRunnerId]) under `x-fa-runner`, and the
  /// bearer token read from the environment under `authorization` (only
  /// when the env var NAME resolves to a non-empty value).
  static Map<String, String> resolveHeaders(
    MemorySyncConfig config, {
    required Map<String, String> environment,
    String? fallbackRunnerId,
  }) {
    final headers = <String, String>{};
    final runnerId =
        config.runnerId ?? environment[fahRunnerIdEnv] ?? fallbackRunnerId;
    if (runnerId != null && runnerId.isNotEmpty) {
      headers['x-fa-runner'] = runnerId;
    }
    final tokenEnvName = config.tokenEnv;
    if (tokenEnvName != null && tokenEnvName.isNotEmpty) {
      final token = environment[tokenEnvName];
      if (token != null && token.isNotEmpty) {
        headers['authorization'] = 'Bearer $token';
      }
    }
    return headers;
  }

  /// The hosted replica for [config], or null when sync is disabled
  /// (no url — the tools keep working on the local store).
  static MemoryReplica? replicaFor(
    MemorySyncConfig? config, {
    required Map<String, String> environment,
    String? fallbackRunnerId,
  }) {
    if (config == null || !config.isEnabled) return null;
    final headers = resolveHeaders(
      config,
      environment: environment,
      fallbackRunnerId: fallbackRunnerId,
    );
    return KbMemoryReplica(HttpKbStorage(config.url!, headers: headers));
  }
}
