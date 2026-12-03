@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/memory/sync/memory_replica.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_endpoint.dart';
import 'package:flutter_agent_harness/src/memory_config.dart';
import 'package:test/test.dart';

/// gh-2607 T13: the host-side endpoint factory — turns the parsed
/// `memory.sync:` config into a [MemoryReplica] for the io host. The
/// token never appears anywhere but the HTTP headers (resolved by NAME
/// from the host environment), and the runner id falls back to what the
/// legs already carry.
void main() {
  MemorySyncConfig config({
    String? url = 'https://memory.example/repo',
    String? tokenEnv = 'FA_FACTORY_TOKEN',
    String? runnerId,
  }) {
    final yaml = <String, Object?>{'url': url, 'tokenEnv': tokenEnv};
    if (runnerId != null) yaml['runnerId'] = runnerId;
    return MemorySyncConfig.fromYaml(yaml);
  }

  group('MemorySyncEndpoint.replicaFor', () {
    test('null config → no replica (plain local memory)', () {
      expect(MemorySyncEndpoint.replicaFor(null, environment: const {}), isNull);
    });

    test('a config without a url is disabled → no replica', () {
      final cfg = MemorySyncConfig.fromYaml({'tokenEnv': 'FA_FACTORY_TOKEN'});
      expect(MemorySyncEndpoint.replicaFor(cfg, environment: const {}), isNull);
    });

    test('wires the runner header and the bearer token by env-var NAME', () {
      final headers = MemorySyncEndpoint.resolveHeaders(
        config(runnerId: 'runner-42'),
        environment: const {'FA_FACTORY_TOKEN': 'factory-secret-value'},
      );
      expect(headers['authorization'], 'Bearer factory-secret-value');
      expect(headers['x-fa-runner'], 'runner-42');
      // And the factory produces the hosted replica over those headers.
      final replica = MemorySyncEndpoint.replicaFor(
        config(runnerId: 'runner-42'),
        environment: const {'FA_FACTORY_TOKEN': 'factory-secret-value'},
      );
      expect(replica, isA<KbMemoryReplica>());
    });

    test('a missing token env value still builds (unauthenticated sync)', () {
      final headers = MemorySyncEndpoint.resolveHeaders(
        config(),
        environment: const {},
      );
      expect(headers.containsKey('authorization'), isFalse);
      expect(MemorySyncEndpoint.replicaFor(config(), environment: const {}), isNotNull);
    });

    test('the runner id falls back to FAH_RUNER_ID, then the host fallback',
        () {
      final headers = MemorySyncEndpoint.resolveHeaders(
        config(),
        environment: const {'FAH_RUNER_ID': 'ci-runner-7'},
        fallbackRunnerId: 'fa-host',
      );
      expect(headers['x-fa-runner'], 'ci-runner-7');
      final second = MemorySyncEndpoint.resolveHeaders(
        config(),
        environment: const {},
        fallbackRunnerId: 'fa-host',
      );
      expect(second['x-fa-runner'], 'fa-host');
    });

    test('the config object never carries the token value (name only)', () {
      final cfg = config();
      expect(
        '$cfg',
        isNot(contains('factory-secret-value')),
        reason: 'the token is resolved per-call from the environment; the '
            'config object only knows the env-var NAME',
      );
    });
  });
}
