import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

YamlMap _yaml(String source) => loadYaml(source) as YamlMap;

void main() {
  group('ModelRef', () {
    test('parses the provider/modelId shorthand', () {
      final ref = ModelRef.parse('anthropic/claude-sonnet-4');
      expect(ref.provider, 'anthropic');
      expect(ref.modelId, 'claude-sonnet-4');
      expect(ref.apiKeyName, isNull);
    });

    test('keeps slashes in the model id (openrouter ids)', () {
      final ref = ModelRef.parse('openrouter/anthropic/claude-sonnet-4');
      expect(ref.provider, 'openrouter');
      expect(ref.modelId, 'anthropic/claude-sonnet-4');
    });

    test('rejects malformed shorthands', () {
      expect(() => ModelRef.parse('no-slash'), throwsA(isA<ConfigException>()));
      expect(() => ModelRef.parse('/model'), throwsA(isA<ConfigException>()));
      expect(
        () => ModelRef.parse('provider/'),
        throwsA(isA<ConfigException>()),
      );
    });

    test('parses the map form with overrides', () {
      final ref = ModelRef.fromYaml(
        _yaml('''
provider: openai
model: gpt-4o
apiKeyName: OPENAI_API_KEY
baseUrl: https://api.openai.com/v1
contextWindow: 128000
maxTokens: 4096
'''),
      );
      expect(ref.provider, 'openai');
      expect(ref.modelId, 'gpt-4o');
      expect(ref.apiKeyName, 'OPENAI_API_KEY');
      expect(ref.baseUrl, 'https://api.openai.com/v1');
      expect(ref.contextWindow, 128000);
      expect(ref.maxTokens, 4096);
    });

    test('rejects maps without provider or model', () {
      expect(
        () => ModelRef.fromYaml(_yaml('model: gpt-4o\n')),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRef.fromYaml(_yaml('provider: openai\n')),
        throwsA(isA<ConfigException>()),
      );
    });

    test('rejects invalid scalar overrides', () {
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\ncontextWindow: -5\n'),
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\napiKeyName: 42\n'),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('parses and round-trips authHeader (issue #964)', () {
      final ref = ModelRef.fromYaml(
        _yaml(
          'provider: openai\nmodel: gpt-4o\n'
          'baseUrl: https://gateway.example.com/v1\n'
          'authHeader: x-api-key\n',
        ),
      );
      expect(ref.authHeader, 'x-api-key');
      // JSON-quoted: a raw scalar would round-trip tokens leading with
      // yaml specials (`#`, `*`, `!`) as comments/aliases (issue #964
      // review).
      expect(ref.toYaml(), contains('authHeader: "x-api-key"'));
      expect(ModelRef.fromYaml(_yaml(ref.toYaml())).authHeader, 'x-api-key');
      // Unset stays unset.
      expect(
        ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\n'),
        ).authHeader,
        isNull,
      );
    });

    test('parses and round-trips project (issue #1941)', () {
      final ref = ModelRef.fromYaml(
        _yaml(
          'provider: openai\nmodel: gpt-4o\n'
          'project: demo-project\n',
        ),
      );
      expect(ref.project, 'demo-project');
      // JSON-quoted: a project name with a yaml special (`#`) must not
      // round-trip as a comment (same rule as authHeader).
      expect(ref.toYaml(), contains('project: "demo-project"'));
      expect(
        ModelRef.fromYaml(_yaml(ref.toYaml())).project,
        'demo-project',
        reason: 'round-trip',
      );
      // Unset stays unset.
      expect(
        ModelRef.fromYaml(_yaml('provider: openai\nmodel: gpt-4o\n')).project,
        isNull,
      );
      // The project rides the wire RAW — a non-Latin-1 value is refused at
      // parse time instead of killing the request mid-chat (issue #1941).
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nproject: репо\n'),
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('"project"'), contains('Latin-1')),
          ),
        ),
      );
    });

    test('round-trips the watchdog windows and the input list', () {
      final ref = ModelRef.fromYaml(
        _yaml(
          'provider: openai-completions\nmodel: qwen3\n'
          'baseUrl: http://localhost:8080/v1\n'
          'input: [text, image]\n'
          'connectTimeoutMs: 2500\nstreamIdleTimeoutMs: 4000\n',
        ),
      );
      expect(ref.connectTimeout, const Duration(milliseconds: 2500));
      expect(ref.streamIdleTimeout, const Duration(milliseconds: 4000));
      expect(ref.input, ['text', 'image']);
      final round = ModelRef.fromYaml(_yaml(ref.toYaml()));
      expect(round.connectTimeout, ref.connectTimeout);
      expect(round.streamIdleTimeout, ref.streamIdleTimeout);
      expect(round.input, ref.input);
      // Absent windows stay absent through the round-trip.
      final bare = ModelRef.fromYaml(
        _yaml('provider: openai\nmodel: gpt-4o\n'),
      );
      expect(bare.toYaml(), isNot(contains('connectTimeoutMs')));
      expect(bare.toYaml(), isNot(contains('streamIdleTimeoutMs')));
      expect(bare.toYaml(), isNot(contains('input:')));
    });

    test('parses and round-trips keyless (gh-1570 AC8)', () {
      final ref = ModelRef.fromYaml(
        _yaml(
          'provider: openai-completions\nmodel: qwen3\n'
          'baseUrl: http://localhost:8080/v1\n'
          'keyless: true\n',
        ),
      );
      expect(ref.keyless, isTrue);
      expect(ref.toYaml(), contains('keyless: true'));
      expect(
        ModelRef.fromYaml(_yaml(ref.toYaml())).keyless,
        isTrue,
        reason: 'round-trip',
      );
      // Absent stays false — no keyless on a credentialed entry.
      expect(
        ModelRef.fromYaml(_yaml('provider: openai\nmodel: gpt-4o\n')).keyless,
        isFalse,
      );
      // A non-bool is a named config error.
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nkeyless: yes-please\n'),
        ),
        throwsA(isA<ConfigException>()),
      );
      // keyless + apiKeyName on one entry is a named config error — the
      // key name would be silently ignored (gh-1570 review).
      expect(
        () => ModelRef.fromYaml(
          _yaml(
            'provider: openai-completions\nmodel: qwen3\n'
            'baseUrl: http://localhost:8080/v1\n'
            'keyless: true\napiKeyName: MY_KEY\n',
          ),
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('keyless'), contains('apiKeyName')),
          ),
        ),
      );
    });

    test('authHeader round-trips yaml-special tokens losslessly '
        '(issue #964 review)', () {
      const token = '#gateway-key';
      final ref = ModelRef.fromYaml(
        _yaml(
          'provider: openai\nmodel: gpt-4o\n'
          'authHeader: "$token"\n',
        ),
      );
      expect(ref.authHeader, token);
      expect(ModelRef.fromYaml(_yaml(ref.toYaml())).authHeader, token);
    });

    test('rejects authHeader on a non-openai-completions dialect '
        '(issue #964 review)', () {
      expect(
        () => ModelRef.fromYaml(
          _yaml(
            'provider: anthropic\nmodel: claude-x\n'
            'authHeader: x-api-key\n',
          ),
          role: 'default',
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('model chain entry in role "default"'),
              contains('provider "anthropic"'),
              contains('anthropic adapter'),
            ),
          ),
        ),
      );
      // An unknown provider passes parse (the resolver skips it later).
      expect(
        ModelRef.fromYaml(
          _yaml('provider: bogus\nmodel: x\nauthHeader: x-api-key\n'),
        ).authHeader,
        'x-api-key',
      );
    });

    test('rejects invalid authHeader values naming the role '
        '(issue #964 AC5)', () {
      expect(
        () => ModelRef.fromYaml(
          _yaml(
            'provider: openai\nmodel: gpt-4o\n'
            'authHeader: "x-api-key\\r\\nX-Evil: 1"\n',
          ),
          role: 'default',
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('invalid authHeader'), contains('role "default"')),
          ),
        ),
      );
    });
  });

  group('ModelRolesConfig.fromYaml', () {
    test('parses roles, overrides, and retry knobs', () {
      final config = ModelRolesConfig.fromYaml(
        _yaml('''
roles:
  default:
    - openrouter/anthropic/claude-sonnet-4
    - provider: openai
      model: gpt-4o
  smol:
    - openrouter/openai/gpt-4o-mini
modelOverrides:
  - path: ~/work/acme
    roles:
      plan:
        - anthropic/claude-opus-4-5
retry:
  retriesPerEntry: 3
  baseDelayMs: 250
  maxBackoffMs: 4000
  maxWaitMs: 60000
  keyBackoffMs: 30000
'''),
      );
      expect(config.roles.keys, containsAll(['default', 'smol']));
      expect(config.roles['default'], hasLength(2));
      expect(config.roles['default']![1].provider, 'openai');
      expect(config.roles['smol']!.single.modelId, 'openai/gpt-4o-mini');
      expect(config.pathOverrides.single.pattern, '~/work/acme');
      expect(
        config.pathOverrides.single.roles['plan']!.single.modelId,
        'claude-opus-4-5',
      );
      expect(config.retry.retriesPerEntry, 3);
      expect(config.retry.baseDelay, const Duration(milliseconds: 250));
      expect(config.retry.maxBackoff, const Duration(seconds: 4));
      expect(config.retry.maxWait, const Duration(minutes: 1));
      expect(config.retry.keyBackoff, const Duration(seconds: 30));
    });

    test('defaults the retry policy when the section is absent', () {
      final config = ModelRolesConfig.fromYaml(
        _yaml('roles:\n  default:\n    - openai/gpt-4o\n'),
      );
      expect(config.retry.retriesPerEntry, 2);
      expect(config.retry.baseDelay, const Duration(milliseconds: 500));
      expect(config.retry.maxBackoff, const Duration(seconds: 8));
      expect(config.retry.maxWait, const Duration(minutes: 5));
      expect(config.retry.keyBackoff, const Duration(minutes: 1));
    });

    test('rejects unknown roles', () {
      expect(
        () => ModelRolesConfig.fromYaml(
          _yaml('roles:\n  huge:\n    - openai/gpt-4o\n'),
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('unknown model role "huge"'),
          ),
        ),
      );
    });

    test('rejects empty chains and non-list chains', () {
      expect(
        () => ModelRolesConfig.fromYaml(_yaml('roles:\n  default: []\n')),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRolesConfig.fromYaml(
          _yaml('roles:\n  default: openai/gpt-4o\n'),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('rejects a missing roles section and bad override entries', () {
      expect(
        () => ModelRolesConfig.fromYaml(_yaml('retry: {}\n')),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRolesConfig.fromYaml(
          _yaml('''
roles:
  default:
    - openai/gpt-4o
modelOverrides:
  - roles:
      default:
        - openai/gpt-4o
'''),
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRolesConfig.fromYaml(
          _yaml('roles:\n  default:\n    - openai/gpt-4o\nretry: 5\n'),
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => ModelRolesConfig.fromYaml(
          _yaml(
            'roles:\n  default:\n    - openai/gpt-4o\nretry:\n  retriesPerEntry: -1\n',
          ),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('round-trips through toYaml', () {
      const source = '''
roles:
  default:
    - provider: openrouter
      model: anthropic/claude-sonnet-4
    - provider: openai
      model: gpt-4o
      apiKeyName: OPENAI_API_KEY
      baseUrl: https://proxy.example/v1
      contextWindow: 128000
      maxTokens: 4096
      thinkingLevel: high
  smol:
    - provider: openrouter
      model: openai/gpt-4o-mini
modelOverrides:
  - path: ~/work/acme
    roles:
      default:
        - provider: anthropic
          model: claude-opus-4-5
retry:
  retriesPerEntry: 3
  baseDelayMs: 250
  maxBackoffMs: 4000
  maxWaitMs: 60000
  keyBackoffMs: 30000
''';
      final first = ModelRolesConfig.fromYaml(_yaml(source));
      final second = ModelRolesConfig.fromYaml(_yaml(first.toYaml()));
      expect(second.toYaml(), first.toYaml());
      expect(second.roles['default']![1].apiKeyName, 'OPENAI_API_KEY');
      // Issue #734: the config → write → read loop is lossless for the
      // overrides a chain entry carries.
      expect(second.roles['default']![1].maxTokens, 4096);
      expect(second.roles['default']![1].thinkingLevel, 'high');
      expect(
        second.pathOverrides.single.roles['default']!.single.provider,
        'anthropic',
      );
      expect(second.retry.retriesPerEntry, 3);
    });

    test('thinkingLevel (issue #734)', () {
      // A declared rung parses onto the reference.
      final ref = ModelRef.fromYaml(
        _yaml('provider: openai\nmodel: gpt-4o\nthinkingLevel: low\n'),
      );
      expect(ref.thinkingLevel, 'low');

      // An undeclared level stays null — the string shorthand has no field.
      expect(ModelRef.parse('anthropic/claude-sonnet-4').thinkingLevel, isNull);
      expect(
        ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\n'),
        ).thinkingLevel,
        isNull,
      );

      // xhigh/max are accepted and normalize to high (the clamp fold).
      expect(
        ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nthinkingLevel: max\n'),
        ).thinkingLevel,
        'high',
      );
      expect(
        ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nthinkingLevel: xhigh\n'),
        ).thinkingLevel,
        'high',
      );

      // An off-ladder value fails loud naming the role and the ladder.
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nthinkingLevel: ultra\n'),
          role: 'default',
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('role "default"'),
              contains('ultra'),
              contains('minimal, low, medium, high, xhigh, max'),
            ),
          ),
        ),
      );
      expect(
        () => ModelRef.fromYaml(
          _yaml('provider: openai\nmodel: gpt-4o\nthinkingLevel: 3\n'),
        ),
        throwsA(isA<ConfigException>()),
      );

      // toYaml emits the field only when set.
      expect(ref.toYaml(), contains('thinkingLevel: low\n'));
      expect(
        ModelRef.fromYaml(_yaml('provider: openai\nmodel: gpt-4o\n')).toYaml(),
        isNot(contains('thinkingLevel')),
      );
    });
  });

  group('ModelRolesConfig.chainFor', () {
    final config = ModelRolesConfig.fromYaml(
      _yaml('''
roles:
  default:
    - openai/gpt-4o
  smol:
    - openai/gpt-4o-mini
modelOverrides:
  - path: /work
    roles:
      default:
        - anthropic/claude-sonnet-4-5
  - path: /work/acme/**
    roles:
      default:
        - google/gemini-2.5-pro
'''),
    );

    test('path overrides win over the top-level role chain', () {
      expect(
        config.chainFor('default', cwd: '/work')!.single.provider,
        'anthropic',
      );
      expect(
        config.chainFor('default', cwd: '/elsewhere')!.single.modelId,
        'gpt-4o',
      );
    });

    test('the longest matching override pattern wins', () {
      expect(
        config.chainFor('default', cwd: '/work/acme/src')!.single.provider,
        'google',
      );
    });

    test('an override not pinning the role falls through to the role', () {
      expect(
        config.chainFor('smol', cwd: '/work')!.single.modelId,
        'gpt-4o-mini',
      );
    });

    test('gh-2433 — a runtime-pinned role skips path overrides', () {
      // The runtime /provider //model switch writes the new chain into the
      // top-level roles AND pins the role; the pin skips the override step
      // so the longest-match override cannot silently resurrect the
      // config chain over the user's live decision.
      final pinned = ModelRolesConfig(
        roles: const {
          'default': [ModelRef(provider: 'openai', modelId: 'gpt-switched')],
          'smol': [ModelRef(provider: 'openai', modelId: 'gpt-4o-mini')],
        },
        pathOverrides: config.pathOverrides,
        runtimePinned: const {'default'},
      );
      expect(
        pinned.chainFor('default', cwd: '/work/acme/src')!.single.modelId,
        'gpt-switched',
      );
      expect(pinned.pinsRole('default', cwd: '/work'), isTrue);
      // The pin is per role — an unpinned role keeps the override win.
      final override = ModelRolesConfig(
        roles: pinned.roles,
        pathOverrides: config.pathOverrides,
        runtimePinned: const {'smol'},
      );
      expect(
        override.chainFor('default', cwd: '/work')!.single.provider,
        'anthropic',
      );
    });

    test('gh-2433 — a config built without a pin keeps the override win', () {
      expect(
        config.chainFor('default', cwd: '/work')!.single.provider,
        'anthropic',
      );
      expect(config.runtimePinned, isEmpty);
    });

    test(
      'voice role falls back to smol, then default, and explicit voice wins',
      () {
        expect(config.chainFor('voice')!.single.modelId, 'gpt-4o-mini');
        final defaultsOnly = ModelRolesConfig(
          roles: const {
            'default': [ModelRef(provider: 'openai', modelId: 'gpt-4o')],
          },
        );
        expect(defaultsOnly.chainFor('voice')!.single.modelId, 'gpt-4o');
        final explicit = ModelRolesConfig.fromYaml(
          _yaml('''
roles:
  default:
    - openai/gpt-4o
  smol:
    - openai/gpt-4o-mini
  voice:
    - openai/gpt-4o-realtime
'''),
        );
        expect(explicit.chainFor('voice')!.single.modelId, 'gpt-4o-realtime');
      },
    );

    test('unset roles inherit the default chain', () {
      expect(
        config.chainFor('plan', cwd: '/elsewhere')!.single.modelId,
        'gpt-4o',
      );
      expect(config.chainFor('slow')!.single.modelId, 'gpt-4o');
    });

    test('returns null when nothing is configured', () {
      final empty = ModelRolesConfig(
        roles: const {
          'smol': [ModelRef(provider: 'openai', modelId: 'gpt-4o-mini')],
        },
      );
      expect(empty.chainFor('default'), isNull);
    });

    test('rejects unknown role ids', () {
      expect(() => config.chainFor('huge'), throwsA(isA<ConfigException>()));
    });
  });

  group('ModelRolesConfig.pinsRole', () {
    final config = ModelRolesConfig.fromYaml(
      _yaml('''
roles:
  default:
    - openai/gpt-4o
  smol:
    - openai/gpt-4o-mini
modelOverrides:
  - path: /work
    roles:
      plan:
        - anthropic/claude-opus-4-5
'''),
    );

    test('a top-level chain pins its role', () {
      expect(config.pinsRole('smol'), isTrue);
      expect(config.pinsRole('smol', cwd: '/elsewhere'), isTrue);
    });

    test('a path override pins its role only inside the pattern', () {
      expect(config.pinsRole('plan', cwd: '/work'), isTrue);
      expect(config.pinsRole('plan', cwd: '/elsewhere'), isFalse);
      expect(config.pinsRole('plan'), isFalse);
    });

    test('an unpinned role riding inherit-default is not pinned', () {
      // slow is unconfigured: chainFor('slow') inherits default, but the
      // role itself is not explicitly configured anywhere (#302).
      expect(config.pinsRole('slow'), isFalse);
      expect(config.pinsRole('slow', cwd: '/work'), isFalse);
    });
  });

  group('pathPatternMatches', () {
    test('matches the path itself and subdirectories', () {
      expect(pathPatternMatches('/work', '/work'), isTrue);
      expect(pathPatternMatches('/work', '/work/project'), isTrue);
      expect(pathPatternMatches('/work', '/workbench'), isFalse);
      expect(pathPatternMatches('/work', '/other'), isFalse);
    });

    test('tolerates trailing slashes', () {
      expect(pathPatternMatches('/work/', '/work'), isTrue);
      expect(pathPatternMatches('/work', '/work/'), isTrue);
    });

    test('expands ~ against homeDir', () {
      expect(
        pathPatternMatches('~/work', '/home/u/work', homeDir: '/home/u'),
        isTrue,
      );
      expect(pathPatternMatches('~/work', '/home/u/work'), isFalse);
      expect(pathPatternMatches('~', '/home/u', homeDir: '/home/u'), isTrue);
    });

    test('glob: * stays within a segment, ** crosses segments', () {
      expect(pathPatternMatches('/work/*', '/work/acme'), isTrue);
      expect(pathPatternMatches('/work/*', '/work/acme/src'), isFalse);
      expect(pathPatternMatches('/work/**', '/work/acme/src'), isTrue);
      expect(pathPatternMatches('/work/*/src', '/work/acme/src'), isTrue);
      expect(pathPatternMatches('/work/a*c', '/work/abc'), isTrue);
      expect(pathPatternMatches('/work/acme/**', '/work/other'), isFalse);
    });

    test('dots in patterns are literal', () {
      expect(pathPatternMatches('/work/a.b', '/work/a.b'), isTrue);
      expect(pathPatternMatches('/work/a.b', '/work/axb'), isFalse);
    });
  });

  group('ModelRolesRetryPolicy.backoffFor', () {
    test('exponential with cap and jitter bounds', () {
      const policy = ModelRolesRetryPolicy();
      // jitter 1.0 → full nominal value
      expect(policy.backoffFor(1, 1.0), const Duration(milliseconds: 500));
      expect(policy.backoffFor(2, 1.0), const Duration(seconds: 1));
      expect(policy.backoffFor(3, 1.0), const Duration(seconds: 2));
      expect(policy.backoffFor(4, 1.0), const Duration(seconds: 4));
      expect(policy.backoffFor(5, 1.0), const Duration(seconds: 8));
      expect(policy.backoffFor(9, 1.0), const Duration(seconds: 8));
      // jitter 0.0 → 75% of nominal
      expect(policy.backoffFor(1, 0.0), const Duration(milliseconds: 375));
    });
  });
}
