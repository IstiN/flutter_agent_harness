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

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

import '../../memory_config.dart';
import 'memory_replica.dart';

/// Environment variable the legs already carry for runner identity
/// (explicit config wins over it, the host fallback wins last).
const fahRunnerIdEnv = 'FAH_RUNER_ID';

/// The sync endpoint factory (see the library docs).
abstract final class MemorySyncEndpoint {
  /// The identity headers for [config]: the runner id (explicit config →
  /// `FAH_RUNER_ID` → [fallbackRunnerId]) under `x-fa-runner`, and the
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
