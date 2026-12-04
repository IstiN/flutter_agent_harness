@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// gh-2607 T6: the `memory.sync:` sub-section — the hosted-store pointer
/// and the runner identity the legs already carry (a token env var NAME,
/// never a secret value in the config; no interactive auth). Strict like
/// the rest of the `memory:` section: a typo must surface at boot.
Object? syncNode(String yaml) => (loadYaml(yaml) as YamlMap)['memory']['sync'];

void main() {
  group('memory.sync: parsing', () {
    test('parses url, tokenEnv and runnerId', () {
      final config = MemorySyncConfig.fromYaml(
        syncNode('''
provider: x
memory:
  sync:
    url: https://memory.example/repo-ns
    tokenEnv: FA_FACTORY_TOKEN
    runnerId: runner-42
'''),
      );
      expect(config.url, 'https://memory.example/repo-ns');
      expect(config.tokenEnv, 'FA_FACTORY_TOKEN');
      expect(config.runnerId, 'runner-42');
    });

    test('all fields are optional (empty map is a valid offline config)', () {
      final config = MemorySyncConfig.fromYaml(
        syncNode('''
memory:
  sync: {}
'''),
      );
      expect(config.url, isNull);
      expect(config.tokenEnv, isNull);
      expect(config.runnerId, isNull);
      expect(config.isEnabled, isFalse);
    });

    test('isEnabled needs a url (an identity alone is not a backend)', () {
      final config = MemorySyncConfig.fromYaml(
        syncNode('''
memory:
  sync:
    tokenEnv: FA_FACTORY_TOKEN
'''),
      );
      expect(config.isEnabled, isFalse);
    });

    test('a non-map sync node throws ConfigException', () {
      expect(
        () => MemorySyncConfig.fromYaml(
          syncNode('''
memory:
  sync: https://nope
'''),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('an unknown sync key throws ConfigException', () {
      expect(
        () => MemorySyncConfig.fromYaml(
          syncNode('''
memory:
  sync:
    url: https://x
    apiKey: sk-no-secrets-in-config
'''),
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('apiKey'),
          ),
        ),
      );
    });

    test('a non-string sync value throws ConfigException', () {
      expect(
        () => MemorySyncConfig.fromYaml(
          syncNode('''
memory:
  sync:
    url: 123
'''),
        ),
        throwsA(isA<ConfigException>()),
      );
    });
  });

  group('MemoryConfig.sync integration', () {
    test('memory: without sync keeps sync null (back-compat)', () {
      final config = MemoryConfig.fromYaml(
        loadYaml('''
projectPath: ./memory
''')
            as YamlMap,
      );
      expect(config.sync, isNull);
    });

    test('memory: with a sync map parses it', () {
      final config = MemoryConfig.fromYaml(
        loadYaml('''
projectPath: ./memory
sync:
  url: https://memory.example
''')
            as YamlMap,
      );
      expect(config.sync?.url, 'https://memory.example');
    });

    test('memory: with a non-map sync throws', () {
      expect(
        () => MemoryConfig.fromYaml(
          loadYaml('''
sync: nope
''')
              as YamlMap,
        ),
        throwsA(isA<ConfigException>()),
      );
    });
  });
}
