/// The config service core (issue #29 S3): check/get/set/paths over the
/// user + project config pair on a [MemoryExecutionEnv], plus the pins that
/// keep the service's mirrored strict validators and top-level key set
/// honest against `cli_config.dart` (which the pure core cannot import).
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/src/cli/cli_config.dart';
import 'package:flutter_agent_harness/src/agent/stuck_tool.dart';
import 'package:flutter_agent_harness/src/agent/foreground_call_budget.dart';
import 'package:flutter_agent_harness/src/config/config_service.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/power_config.dart';
import 'package:flutter_agent_harness/src/exceptions.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const _globalConfig = '/home/.fah/config.yaml';
const _projectConfig = '/work/.fah/config.yaml';

const _validGlobal = '''
provider: openai-completions
model: openai/gpt-4o-mini
baseUrl: https://openrouter.ai/api/v1
mode: code
approvalMode: yolo
''';

const _validProject = '''
memory:
  projectPath: ./memory
tools:
  web_search: false
''';

const _commentedProject = '''
# my project config
memory:
  projectPath: ./old # committed with the repo
tools:
  web_search: false
''';

Matcher get throwsConfigException => throwsA(isA<ConfigException>());

/// Throws the first collected error as a failure with its message, so tests
/// can assert on named diagnostics.
Future<ConfigCheckReport> checkOrThrow(ConfigService service) async {
  final report = await service.check();
  expect(
    report.ok,
    isTrue,
    reason:
        'unexpected errors: '
        '${report.errors.map((e) => e.toString()).join('; ')}',
  );
  return report;
}

void main() {
  late MemoryExecutionEnv env;
  late ConfigService service;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    service = ConfigService(env: env, homeDir: '/home');
  });

  Future<String> read(String path) async {
    final result = await env.readTextFile(path);
    return result.valueOrNull ?? '';
  }

  group('check', () {
    test('absent files are fine — defaults apply', () async {
      final report = await service.check();
      expect(report.ok, isTrue);
      expect(report.notes.join('\n'), contains('global config absent'));
      expect(report.notes.join('\n'), contains('project config absent'));
    });

    test('valid global + project files pass clean', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await env.writeFile(_projectConfig, _validProject);
      final report = await checkOrThrow(service);
      expect(report.warnings, isEmpty);
    });

    test(
      'a broken strict section fails with a named diagnostic (AC7)',
      () async {
        await env.writeFile(
          _globalConfig,
          '$_validGlobal\nmcp:\n  servers:\n    fs: not-a-map\n',
        );
        final report = await service.check();
        expect(report.ok, isFalse);
        expect(
          report.errors.map((e) => e.toString()).join('\n'),
          allOf(contains(_globalConfig), contains('mcp')),
        );
      },
    );

    test('a broken project section fails with a named diagnostic', () async {
      await env.writeFile(_projectConfig, 'memory: 42\n');
      final report = await service.check();
      expect(
        report.errors.map((e) => e.toString()).join('\n'),
        allOf(contains(_projectConfig), contains('memory')),
      );
    });

    test('a yaml syntax error fails loudly', () async {
      await env.writeFile(_globalConfig, 'provider: [unclosed\n');
      final report = await service.check();
      expect(report.ok, isFalse);
      expect(
        report.errors.map((e) => e.message).join('\n'),
        contains('invalid yaml'),
      );
    });

    test('unknown top-level keys warn but do not fail', () async {
      await env.writeFile(_globalConfig, '$_validGlobal\nbogusKey: 1\n');
      final report = await checkOrThrow(service);
      expect(report.warnings.single.message, contains('bogusKey'));
    });

    // gh-241 follow-up #5b (parity with the app): `agent.contextWindowCap`
    // is the ONE `agent.*` key the project file is read for.
    test(
      'agent.contextWindowCap in the project file is READ, not dead config',
      () async {
        await env.writeFile(
          _globalConfig,
          '$_validGlobal\nagent:\n  contextWindowCap: 40000\n',
        );
        await env.writeFile(
          _projectConfig,
          '$_validProject\nagent:\n  contextWindowCap: 25000\n',
        );
        final report = await checkOrThrow(service);
        expect(
          report.warnings
              .map((w) => w.message)
              .where((m) => m.contains('dead config')),
          isEmpty,
        );
        final result = await service.get('agent.contextWindowCap');
        expect(result.found, isTrue);
        expect(result.display, '25000');
        expect(result.scope, 'project');
        expect(result.file, _projectConfig);
      },
    );

    test('every OTHER agent.* key in the project file still warns as dead '
        'config — by name', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await env.writeFile(
        _projectConfig,
        '$_validProject\nagent:\n  contextWindowCap: 25000\n'
        '  misuseBreaker: false\n',
      );
      final report = await checkOrThrow(service);
      final dead = report.warnings
          .map((w) => w.message)
          .where((m) => m.contains('dead config'))
          .toList();
      expect(dead, hasLength(1));
      expect(dead.single, contains('"agent.misuseBreaker"'));
      expect(dead.single, isNot(contains('"agent.contextWindowCap"')));
    });

    test(
      'fa config set agent.contextWindowCap --scope project writes the '
      'project file, validates it, and is the default scope for the key',
      () async {
        await env.writeFile(_globalConfig, _validGlobal);
        final explicit = await service.set(
          'agent.contextWindowCap',
          '25000',
          scope: ConfigScope.project,
        );
        expect(explicit.scope, 'project');
        expect(explicit.file, _projectConfig);
        expect(
          (await env.readTextFile(_projectConfig)).getOrThrow(),
          contains('contextWindowCap: 25000'),
        );
        // Same validation as the user key: not a positive-enough integer.
        await expectLater(
          service.set(
            'agent.contextWindowCap',
            '0',
            scope: ConfigScope.project,
          ),
          throwsConfigException,
        );
        // Other agent.* keys stay user-only.
        await expectLater(
          service.set(
            'agent.misuseBreaker',
            'false',
            scope: ConfigScope.project,
          ),
          throwsConfigException,
        );
        final defaulted = await service.set('agent.contextWindowCap', '20000');
        expect(defaulted.scope, 'project');
        expect(defaulted.newDisplay, '20000');
        final stored = (await env.readTextFile(_projectConfig)).getOrThrow();
        expect(stored, contains('contextWindowCap: 20000'));
        expect(stored, isNot(contains('contextWindowCap: 25000')));
      },
    );

    test(
      'global-only sections in the project file warn as dead config',
      () async {
        await env.writeFile(_projectConfig, '$_validProject\nprovider: zai\n');
        final report = await checkOrThrow(service);
        expect(
          report.warnings.map((w) => w.message).join('\n'),
          contains('dead config'),
        );
      },
    );
    // gh-2411 rework review (spills): the project file participates in the
    // `spills:` section too — the app host has always read it
    // (loadProjectSpillsConfig ?? user section) and the self-settings doc
    // documents it; the check must not call a live section dead.
    test('spills in the project file is READ, not dead config', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nspills:\n  threshold: 4096\n',
      );
      await env.writeFile(
        _projectConfig,
        '$_validProject\nspills:\n  threshold: 1024\n',
      );
      final report = await checkOrThrow(service);
      expect(
        report.warnings
            .map((w) => w.message)
            .where((m) => m.contains('dead config')),
        isEmpty,
      );
      final result = await service.get('spills.threshold');
      expect(result.found, isTrue);
      expect(result.display, '1024');
      expect(result.scope, 'project');
      expect(result.file, _projectConfig);
    });

    test('fa config set spills.threshold defaults to the project scope and '
        'validates the value', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final defaulted = await service.set('spills.threshold', '2048');
      expect(defaulted.scope, 'project');
      expect(defaulted.file, _projectConfig);
      expect(
        (await env.readTextFile(_projectConfig)).getOrThrow(),
        contains('threshold: 2048'),
      );
      // The spills section parses TOLERANTLY by design (issue #678): a
      // mistyped scalar is a note at boot, never a failure — the write
      // must succeed exactly like the boot parse accepts it.
      final tolerant = await service.set('spills.threshold', 'many');
      expect(tolerant.scope, 'project');
    });

    test(
      'cwd == home: the project pass is skipped — one file, one pass (gh-1573)',
      () async {
        // Running with cwd == home resolves the project config to the same
        // file as the global config; the second pass must not re-validate
        // those bytes or flag user-only keys as dead config.
        final homeEnv = MemoryExecutionEnv(cwd: '/home');
        final homeService = ConfigService(env: homeEnv, homeDir: '/home');
        await homeEnv.writeFile(_globalConfig, _validGlobal);
        final report = await checkOrThrow(homeService);
        expect(
          report.warnings,
          isEmpty,
          reason: 'user-only keys in ~/.fah/config.yaml are not dead config',
        );
        expect(report.notes.join('\n'), contains('project config'));
      },
    );

    test(
      'trailing-slash HOME spelling still skips the project pass (gh-1573)',
      () async {
        // \$HOME can carry a trailing slash (some PAM setups); the
        // cwd == home guard must not silently miss that spelling — a
        // missed guard double-validates the same bytes and flags every
        // user-only key as dead config.
        final homeEnv = MemoryExecutionEnv(cwd: '/home');
        final homeService = ConfigService(env: homeEnv, homeDir: '/home/');
        await homeEnv.writeFile(_globalConfig, _validGlobal);
        final report = await checkOrThrow(homeService);
        expect(
          report.warnings,
          isEmpty,
          reason: 'user-only keys in ~/.fah/config.yaml are not dead config',
        );
        expect(
          report.notes.join('\n'),
          contains('project config resolves to the global file'),
        );
      },
    );

    test(
      'trailing-slash cwd spelling still skips the project pass (gh-1573)',
      () async {
        // The mirror shape: the env cwd carries the trailing slash.
        final homeEnv = MemoryExecutionEnv(cwd: '/home/');
        final homeService = ConfigService(env: homeEnv, homeDir: '/home');
        await homeEnv.writeFile(_globalConfig, _validGlobal);
        final report = await checkOrThrow(homeService);
        expect(
          report.warnings,
          isEmpty,
          reason: 'user-only keys in ~/.fah/config.yaml are not dead config',
        );
        expect(
          report.notes.join('\n'),
          contains('project config resolves to the global file'),
        );
      },
    );

    test('bad providerTimeouts and skills sections fail', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nproviderTimeouts:\n  bogus: 1\n',
      );
      var report = await service.check();
      expect(
        report.errors.map((e) => e.message).join('\n'),
        contains('providerTimeouts'),
      );

      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nskills:\n  access: sometimes\n',
      );
      report = await service.check();
      expect(
        report.errors.map((e) => e.message).join('\n'),
        contains('access'),
      );
    });

    test(
      'a tui.statusLine section boot accepts passes check (gh-1636)',
      () async {
        // `tui.statusLine` is a legitimate boot key (issue #805) — the
        // config-service mirror must agree, or every `fa config check` /
        // `fa config set` on a config carrying the status-line section
        // reports a phantom "unknown tui key" diagnostic.
        await env.writeFile(
          _globalConfig,
          '$_validGlobal\ntui:\n  statusLine:\n    preset: nerd\n',
        );
        final report = await checkOrThrow(service);
        expect(report.warnings, isEmpty);
      },
    );

    test('a bad tui.statusLine shape fails like boot parse (gh-1636)', () async {
      // The same drift, the other direction: once the mirror knows the
      // key it must also reject the shapes boot rejects — a non-map
      // section and an unknown statusLine key.
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\ntui:\n  statusLine: nerd\n',
      );
      var report = await service.check();
      expect(
        report.errors.map((e) => e.message).join('\n'),
        contains('statusLine'),
      );

      await env.writeFile(
        _globalConfig,
        '$_validGlobal\ntui:\n  statusLine:\n    preset: nerd\n    bogus: 1\n',
      );
      report = await service.check();
      expect(
        report.errors.map((e) => e.message).join('\n'),
        contains('statusLine'),
      );
    });

    test('a2a env tokens pass the structural check', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'a2a:\n'
        '  servers:\n'
        '    translator:\n'
        '      url: https://agents.example.com/translator\n'
        r'      token: ${A2A_TRANSLATOR_KEY}'
        '\n',
      );
      final report = await checkOrThrow(service);
      expect(report.warnings, isEmpty);
    });

    test('set passes on a file carrying a2a env tokens', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'a2a:\n'
        '  servers:\n'
        '    translator:\n'
        '      url: https://agents.example.com/translator\n'
        r'      token: ${A2A_TRANSLATOR_KEY}'
        '\n',
      );
      final result = await service.set('approvalMode', 'yolo');
      expect(result.newDisplay, 'yolo');
      expect(
        read(_globalConfig),
        completion(contains(r'${A2A_TRANSLATOR_KEY}')),
      );
    });
  });

  group('broken files degrade cleanly (never a raw YamlException)', () {
    test('check reports invalid yaml on the project file', () async {
      await env.writeFile(_projectConfig, 'memory: [unclosed\n');
      final report = await service.check();
      expect(
        report.errors.map((e) => e.toString()).join('\n'),
        allOf(contains(_projectConfig), contains('invalid yaml')),
      );
    });

    test('get answers "not set" on a broken file', () async {
      await env.writeFile(_globalConfig, 'memory: [unclosed\n');
      expect((await service.get('memory.projectPath')).found, isFalse);
    });

    test('set refuses to persist onto a broken file', () async {
      await env.writeFile(_globalConfig, 'model: [unclosed\n');
      await expectLater(service.set('provider', 'zai'), throwsConfigException);
      expect(read(_globalConfig), completion(contains('[unclosed')));
    });
  });

  group('get', () {
    test('project scope wins for the project-capable sections', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nmemory:\n  projectPath: ./user-memory\n',
      );
      await env.writeFile(_projectConfig, _validProject);
      final result = await service.get('memory.projectPath');
      expect(result.found, isTrue);
      expect(result.display, './memory');
      expect(result.scope, 'project');
      expect(result.file, _projectConfig);
    });

    test('global-only keys resolve from the user file', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final result = await service.get('provider');
      expect(result.found, isTrue);
      expect(result.display, 'openai-completions');
      expect(result.scope, 'global');
      expect(result.file, _globalConfig);
    });

    test('a key absent everywhere reports found=false', () async {
      final result = await service.get('memory.projectPath');
      expect(result.found, isFalse);
    });

    test('an unknown top-level key throws (typo protection)', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      expect(() => service.get('providr'), throwsConfigException);
    });

    test('the fabric section resolves and validates (issue #288)', () async {
      // `fabric:` is parsed by the runtime (CliConfig.fromYaml) but was
      // missing from the declared key set — `get` threw "unknown key".
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'fabric:\n'
        '  capabilities:\n'
        '    - name: yoclip.render\n'
        '      description: Render the open project\n',
      );
      final result = await service.get('fabric');
      expect(result.found, isTrue);
      expect(result.display, contains('yoclip.render'));
      // check() parses the section with the real FabricConfig parser.
      final report = await service.check();
      expect(report.ok, isTrue);
      expect(report.warnings, isEmpty);

      // ...and rejects what the parser rejects (unknown fabric key).
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nfabric:\n  bogus: true\n',
      );
      final bad = await service.check();
      expect(bad.ok, isFalse);
      expect(
        bad.errors.map((e) => e.message),
        contains('fabric: unknown "fabric" key: bogus'),
      );
    });
  });

  group('set', () {
    test('creates a minimal project file when asked (E1)', () async {
      final result = await service.set(
        'memory.projectPath',
        './memory',
        scope: ConfigScope.project,
      );
      expect(result.scope, 'project');
      expect(result.oldDisplay, '(absent)');
      expect(await read(_projectConfig), 'memory:\n  projectPath: ./memory\n');
      await checkOrThrow(service);
    });

    test('writes a top-level scalar to the user file', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final result = await service.set(
        'provider',
        'zai',
        scope: ConfigScope.global,
      );
      expect(result.file, _globalConfig);
      expect(result.oldDisplay, 'openai-completions');
      final text = await read(_globalConfig);
      expect(text, contains('provider: zai'));
      expect(text, contains('model: openai/gpt-4o-mini'));
    });

    test('sets tui.showCompactionDetails in the user file (gh-1636)', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final result = await service.set(
        'tui.showCompactionDetails',
        'true',
        scope: ConfigScope.global,
      );
      expect(result.oldDisplay, '(absent)');
      final text = await read(_globalConfig);
      expect(text, contains('showCompactionDetails: true'));
      final got = await service.get('tui.showCompactionDetails');
      expect(got.found, isTrue);
      expect(got.display, 'true');
      await checkOrThrow(service);
      // A bad value never persists.
      await expectLater(
        service.set('tui.showCompactionDetails', 'sometimes'),
        throwsA(isA<ConfigException>()),
      );
    });

    test('compaction.triggerRatio validates and persists (gh-2098)', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final result = await service.set(
        'compaction.triggerRatio',
        '0.75',
        scope: ConfigScope.global,
      );
      expect(result.file, _globalConfig);
      expect(await read(_globalConfig), contains('triggerRatio: 0.75'));
      await checkOrThrow(service);
      // Out-of-range and mistyped values never persist — the same strict
      // parser the boot uses runs BEFORE the write.
      for (final bad in ['0', '1', '1.5', 'most']) {
        await expectLater(
          service.set('compaction.triggerRatio', bad),
          throwsA(isA<ConfigException>()),
          reason: 'triggerRatio: $bad must be rejected',
        );
      }
      final text = await read(_globalConfig);
      expect(text, contains('triggerRatio: 0.75'));
    });

    test('rewrites only the touched line, comment included (E4)', () async {
      await env.writeFile(_projectConfig, _commentedProject);
      await service.set('memory.projectPath', './memory');
      expect(
        await read(_projectConfig),
        '# my project config\n'
        'memory:\n'
        '  projectPath: ./memory # committed with the repo\n'
        'tools:\n'
        '  web_search: false\n',
      );
    });

    test('inserts a missing key under an existing section', () async {
      await env.writeFile(_projectConfig, 'tools:\n  web_search: false\n');
      await service.set('tools.dap', 'false', scope: ConfigScope.project);
      final result = await service.get('tools.dap');
      expect(result.display, 'false');
      await checkOrThrow(service);
    });

    test('builds a nested mcp server entry in the user file', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nmcp:\n  servers:\n    fs:\n      url: https://old.example.com/mcp\n',
      );
      await service.set(
        'mcp.servers.fs.url',
        'https://example.com/mcp',
        scope: ConfigScope.global,
      );
      final result = await service.get('mcp.servers.fs.url');
      expect(result.display, 'https://example.com/mcp');
      await checkOrThrow(service);
    });

    test('writes a JSON list of provider entries as a yaml block (S4)', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await service.set(
        'customProviders',
        '[{"name":"mock","apiType":"openai","baseUrl":"http://127.0.0.1:9/v1",'
            '"modelId":"m1","keyName":"MOCK_KEY"}]',
        scope: ConfigScope.global,
      );
      final text = await read(_globalConfig);
      expect(
        text,
        contains(
          'customProviders:\n  - name: mock\n    apiType: openai\n'
          '    baseUrl: http://127.0.0.1:9/v1\n    modelId: m1\n'
          '    keyName: MOCK_KEY\n',
        ),
      );
      final result = await service.get('customProviders');
      // get reports the compact JSON round trip (feed it back into set).
      expect(
        result.display,
        '[{"name":"mock","apiType":"openai","baseUrl":"http://127.0.0.1:9/v1",'
        '"modelId":"m1","keyName":"MOCK_KEY"}]',
      );
      // The pre-write validation ran the REAL customProviders parser.
      await checkOrThrow(service);
    });

    test('replaces an existing provider block in place', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      const first =
          '[{"name":"a","apiType":"openai","baseUrl":"http://a/v1","modelId":"ma"}]';
      const second =
          '[{"name":"b","apiType":"anthropic","baseUrl":"http://b/v1","modelId":"mb"}]';
      await service.set('customProviders', first, scope: ConfigScope.global);
      await service.set('customProviders', second, scope: ConfigScope.global);
      final text = await read(_globalConfig);
      expect(text, contains('- name: b'));
      expect(text, isNot(contains('name: a')));
      // Unrelated content above and below the block survives untouched.
      expect(text, contains('provider: openai'));
      await checkOrThrow(service);
    });

    test('a block write keeps the key trailing comment and neighbors', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n# my providers\ncustomProviders: []\n# tail\n',
      );
      await service.set(
        'customProviders',
        '[{"name":"x","apiType":"openai","baseUrl":"http://x/v1","modelId":"mx"}]',
        scope: ConfigScope.global,
      );
      final text = await read(_globalConfig);
      expect(text, contains('# my providers\ncustomProviders:\n'));
      expect(text, endsWith('# tail\n'));
      await checkOrThrow(service);
    });

    test(
      'rejects a bad provider entry before writing (named diagnostic)',
      () async {
        await env.writeFile(_globalConfig, _validGlobal);
        await expectLater(
          service.set(
            'customProviders',
            '[{"name":"broken"}]',
            scope: ConfigScope.global,
          ),
          throwsConfigException,
        );
        expect(await read(_globalConfig), _validGlobal);
      },
    );

    test('empty JSON list renders flow [] and appends a fresh block', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await service.set('customProviders', '[]', scope: ConfigScope.global);
      expect(await read(_globalConfig), contains('customProviders: []\n'));
      await checkOrThrow(service);
    });

    test('rejects a wrong-typed value before writing anything (E3)', () async {
      await env.writeFile(_projectConfig, _validProject);
      await expectLater(
        service.set('tools.web_search', 'maybe', scope: ConfigScope.project),
        throwsConfigException,
      );
      expect(await read(_projectConfig), _validProject);
    });

    test('rejects descending into a scalar key', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await expectLater(
        service.set('provider.kind', 'x', scope: ConfigScope.global),
        throwsConfigException,
      );
    });

    test('refuses global-only keys at project scope with guidance', () async {
      await env.writeFile(_projectConfig, _validProject);
      await expectLater(
        service.set('provider', 'zai', scope: ConfigScope.project),
        throwsConfigException,
      );
    });

    test('resolves the default scope by cwd: project file wins', () async {
      await env.writeFile(_projectConfig, _validProject);
      final result = await service.set('memory.projectPath', './other');
      expect(result.scope, 'project');
    });

    test(
      'resolves the default scope to global without a project file',
      () async {
        await env.writeFile(_globalConfig, _validGlobal);
        final result = await service.set('mode', 'architect');
        expect(result.scope, 'global');
      },
    );

    test(
      'project-capable keys default to the project file, creating it (E1)',
      () async {
        await env.writeFile(_globalConfig, _validGlobal);
        final result = await service.set('tools.web_search', 'false');
        expect(result.scope, 'project');
        expect(await read(_projectConfig), 'tools:\n  web_search: false\n');
      },
    );

    test('set then get round-trips across scopes (AC8)', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      await env.writeFile(_projectConfig, _validProject);
      // The project memory section wins wholesale, userPath included.
      await service.set(
        'memory.userPath',
        '~/memory-store',
        scope: ConfigScope.project,
      );
      var result = await service.get('memory.userPath');
      expect(result.display, '~/memory-store');
      expect(result.scope, 'project');
      // The same key at global scope stays shadowed by the project section.
      await service.set(
        'memory.userPath',
        '~/user-store',
        scope: ConfigScope.global,
      );
      result = await service.get('memory.userPath');
      expect(result.display, '~/memory-store');
      expect(result.scope, 'project');
    });
  });

  group('paths', () {
    test('lists the config locations with existence', () async {
      await env.writeFile(_globalConfig, _validGlobal);
      final paths = await service.paths();
      final byLabel = {for (final p in paths) p.label: p};
      expect(byLabel['global config']!.exists, isTrue);
      expect(byLabel['global config']!.path, _globalConfig);
      expect(byLabel['project config']!.exists, isFalse);
      expect(byLabel.keys, containsAll(['project rules', 'dap config']));
    });

    test('reports the global scope honestly without a home (E11)', () async {
      final homeless = ConfigService(env: env);
      final paths = await homeless.paths();
      expect(paths.first.path, contains('no home directory'));
      final report = await homeless.check();
      expect(report.notes.join('\n'), contains('global scope unavailable'));
      await expectLater(
        homeless.set('provider', 'zai', scope: ConfigScope.global),
        throwsConfigException,
      );
    });
  });
  group('diagnostic dispatch', () {
    test('a non-map root is a named error, not a crash', () async {
      await env.writeFile(_globalConfig, '- just\n- a list\n');
      final report = await service.check();
      expect(
        report.errors.single.message,
        contains('config root must be a yaml map'),
      );
    });

    test('scalar keys must be non-empty strings', () async {
      await env.writeFile(_globalConfig, 'provider: 123\n');
      final report = await service.check();
      expect(
        report.errors.single.message,
        contains('provider: must be a non-empty string'),
      );
    });

    test('allowedTools must be a list when present', () async {
      await env.writeFile(_globalConfig, 'allowedTools: web_fetch\n');
      final report = await service.check();
      expect(
        report.errors.single.message,
        contains('allowedTools: must be a list of tool names'),
      );
    });

    test('the roles group parses once and accepts a valid chain', () async {
      await env.writeFile(
        _globalConfig,
        'roles:\n'
        '  default: [openrouter/anthropic/claude-sonnet-4]\n'
        'retry:\n'
        '  retriesPerEntry: 2\n',
      );
      final report = await service.check();
      expect(report.errors, isEmpty);
    });

    test(
      'an invalid roles entry fails with the triggering key named',
      () async {
        await env.writeFile(
          _globalConfig,
          'roles: [not, a, map]\n'
          'modelOverrides: []\n',
        );
        final report = await service.check();
        // The group parses once, but both group keys report the failure
        // under their own name.
        expect(report.errors, hasLength(2));
        expect(report.errors.first.message, contains('roles:'));
      },
    );

    test('every strict section reaches its validator via check', () async {
      // One valid document touching every strict-section validator, so
      // the dispatch map routes all of them through `check`.
      await env.writeFile(
        _globalConfig,
        'provider: openai-completions\n'
        'memory:\n  projectPath: ./memory\n'
        'cube:\n  enabled: true\n'
        'tools:\n  web_search: false\n'
        'mcp:\n  servers: {}\n'
        'redact:\n  enabled: true\n'
        'models:\n  custom: {}\n'
        'customProviders: []\n'
        'ttsr:\n  rules: []\n'
        'a2a:\n  servers: {}\n'
        'providerTimeouts:\n  connectTimeoutMs: 1000\n'
        'skills:\n  access: ask\n'
        'prompts:\n  bootstrap: hi\n'
        'images:\n  maxPerRequest: 20\n'
        'power:\n  sleepPrevention: display\n',
      );
      final report = await service.check();
      expect(
        report.errors,
        isEmpty,
        reason:
            'every section must parse: '
            '${report.errors.map((e) => e.message).join('; ')}',
      );
    });

    test(
      'providerTimeouts rejects unknown keys and non-positive ints',
      () async {
        await env.writeFile(_globalConfig, 'providerTimeouts:\n  bogus: 1\n');
        expect(
          (await service.check()).errors.single.message,
          contains('unknown "providerTimeouts" key: bogus'),
        );
        await env.writeFile(
          _globalConfig,
          'providerTimeouts:\n  connectTimeoutMs: 0\n',
        );
        expect(
          (await service.check()).errors.single.message,
          contains('must be a positive integer'),
        );
      },
    );

    test(
      'skills rejects bad access values, bad bools and unknown keys',
      () async {
        await env.writeFile(_globalConfig, 'skills:\n  access: sometimes\n');
        expect(
          (await service.check()).errors.single.message,
          contains('skills.access must be ask, granted or denied'),
        );
        await env.writeFile(
          _globalConfig,
          'skills:\n  disableShellExecution: yes-please\n',
        );
        expect(
          (await service.check()).errors.single.message,
          contains('skills.disableShellExecution must be a boolean'),
        );
        await env.writeFile(_globalConfig, 'skills:\n  bogus: 1\n');
        expect(
          (await service.check()).errors.single.message,
          // Per-skill keys are legal since issue #1151; only a bad value
          // shape is rejected now.
          contains('skills.bogus must be on/off'),
        );
      },
    );

    test('prompts must be a string-valued map', () async {
      await env.writeFile(_globalConfig, 'prompts:\n  bootstrap: [nope]\n');
      expect(
        (await service.check()).errors.single.message,
        contains('prompts.bootstrap must be a string'),
      );
    });

    test('images rejects unknown keys, bad bools and non-positive ints '
        '(issue #195 F1)', () async {
      await env.writeFile(_globalConfig, 'images:\n  bogus: 1\n');
      expect(
        (await service.check()).errors.single.message,
        contains('unknown "images" key: bogus'),
      );
      await env.writeFile(_globalConfig, 'images:\n  registry: "yes"\n');
      expect(
        (await service.check()).errors.single.message,
        contains('"images.registry" must be a boolean'),
      );
      await env.writeFile(_globalConfig, 'images:\n  maxBytesPerRequest: 0\n');
      expect(
        (await service.check()).errors.single.message,
        contains('"images.maxBytesPerRequest" must be a positive integer'),
      );
      await env.writeFile(_globalConfig, 'images:\n  maxPerRequest: 0\n');
      expect(
        (await service.check()).errors.single.message,
        contains('"images.maxPerRequest" must be a positive integer'),
      );
      await env.writeFile(_globalConfig, 'images:\n  maxPerRequest: -2\n');
      expect(
        (await service.check()).errors.single.message,
        contains('"images.maxPerRequest" must be a positive integer'),
      );
    });

    test('images.perModel validates strictly (issue #1750 AC7)', () async {
      // A valid section parses clean.
      await env.writeFile(
        _globalConfig,
        'images:\n  perModel:\n    gemini-4-argon: 10\n',
      );
      expect((await service.check()).errors, isEmpty);
      // A non-int value is rejected, naming the file's key.
      await env.writeFile(
        _globalConfig,
        'images:\n  perModel:\n    gemini-4-argon: "ten"\n',
      );
      expect(
        (await service.check()).errors.single.message,
        contains('"images.perModel.gemini-4-argon" must be a positive integer'),
      );
      // A negative value is rejected too.
      await env.writeFile(
        _globalConfig,
        'images:\n  perModel:\n    gemini-4-argon: -1\n',
      );
      expect(
        (await service.check()).errors.single.message,
        contains('"images.perModel.gemini-4-argon" must be a positive integer'),
      );
      // A non-map section is rejected.
      await env.writeFile(_globalConfig, 'images:\n  perModel: 10\n');
      expect(
        (await service.check()).errors.single.message,
        contains('"images.perModel" must be a map'),
      );
    });

    test('power rejects bad values and unknown keys (issue #325)', () async {
      await env.writeFile(
        _globalConfig,
        'power:\n  sleepPrevention: sometimes\n',
      );
      expect(
        (await service.check()).errors.single.message,
        contains(
          '"power.sleepPrevention" must be off, idle, display or '
          'system',
        ),
      );
      await env.writeFile(_globalConfig, 'power:\n  bogus: 1\n');
      expect(
        (await service.check()).errors.single.message,
        contains('unknown "power" key: bogus'),
      );
      // A good value is accepted and reads back.
      await env.writeFile(_globalConfig, 'power:\n  sleepPrevention: off\n');
      expect((await service.check()).errors, isEmpty);
      final get = await service.get('power.sleepPrevention');
      expect(get.found, isTrue);
      expect(get.display, 'off');
    });

    test('agent rejects unknown keys, non-ints and sub-reserve caps '
        '(issue #273)', () async {
      await env.writeFile(_globalConfig, 'agent:\n  bogus: 1\n');
      expect(
        (await service.check()).errors.single.message,
        contains('unknown "agent" key: bogus'),
      );
      await env.writeFile(_globalConfig, 'agent:\n  contextWindowCap: big\n');
      expect(
        (await service.check()).errors.single.message,
        contains('must be a positive integer'),
      );
      await env.writeFile(_globalConfig, 'agent:\n  contextWindowCap: 16383\n');
      expect(
        (await service.check()).errors.single.message,
        contains('at least 16384'),
      );
    });

    test('a valid agent section passes clean (issue #273)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nagent:\n  contextWindowCap: 256000\n',
      );
      final report = await checkOrThrow(service);
      expect(report.warnings, isEmpty);
    });

    test('images must be a map (issue #195 F1)', () async {
      await env.writeFile(_globalConfig, 'images: [a, b]\n');
      expect(
        (await service.check()).errors.single.message,
        contains('must be a map'),
      );
    });

    test('a valid images section passes clean (issue #195 F1)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\nimages:\n  registry: false\n  maxPerRequest: 8\n',
      );
      final report = await checkOrThrow(service);
      expect(report.warnings, isEmpty);
    });

    test('a valid output section passes clean (gh-1198)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\noutput:\n  streamThinking: true\n',
      );
      final report = await checkOrThrow(service);
      expect(report.warnings, isEmpty);
    });

    test('an unknown output key is a check error (gh-1198)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\noutput:\n  bogus: 1\n',
      );
      final report = await service.check();
      expect(report.errors, isNotEmpty);
      expect(report.ok, isFalse);
    });
  });

  group('applicationNote', () {
    test('models overrides apply live to the next model build (gh-1426)', () {
      // The caps flow reinstalls the process-wide override layer, re-syncs
      // the live ModelsConfig, and refreshes the roles resolver on every
      // write (E6 reload-after-write) — "next boot" would be a lie.
      final note = applicationNote('models');
      expect(note, contains('applies live'));
      expect(note, isNot(contains('next boot')));
    });

    test('unlisted sections stay at next boot', () {
      expect(applicationNote('bogus'), 'applies at next boot');
    });
  });

  group('pins against cli_config.dart', () {
    test('tui validation agrees with CliConfig.fromYaml (gh-1636)', () {
      // The gh-1636 opt-in must be writable through `fa config set` AND
      // boot-parse identically — the two mirrors accept exactly the same
      // shapes.
      final bad = loadYaml('tui:\n  showCompactionDetails: sure\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good = loadYaml('tui:\n  showCompactionDetails: true\n') as YamlMap;
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(CliConfig.fromYaml(good).tuiShowCompactionDetails, isTrue);
      // The emitter never renders the default, so the mirror's tolerance
      // of a theme-less section is what `fa config set` needs.
      final setShape = CliConfig(tuiShowCompactionDetails: true).toYaml();
      expect(setShape, contains('showCompactionDetails: true'));
      expect(
        () => CliConfig.fromYaml(loadYaml(setShape) as YamlMap),
        returnsNormally,
      );
      // statusLine (issue #805) is part of the same agreement: boot
      // accepts the section (and its strict inner shape) — and the
      // config-service tui validator delegates to this very parser, so
      // `fa config check`/`set` agree with boot on every shape.
      final statusLine =
          loadYaml('tui:\n  statusLine:\n    preset: nerd\n') as YamlMap;
      expect(() => CliConfig.fromYaml(statusLine), returnsNormally);
      for (final badStatusLine in [
        'tui:\n  statusLine: nerd\n',
        'tui:\n  statusLine:\n    preset: nerd\n    bogus: 1\n',
      ]) {
        expect(
          () => CliConfig.fromYaml(loadYaml(badStatusLine) as YamlMap),
          throwsConfigException,
          reason: 'boot must reject: $badStatusLine',
        );
      }
    });

    test('the output section validates identically (gh-1198)', () {
      final bad = loadYaml('output:\n  bogus: 1\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good = loadYaml('output:\n  streamThinking: true\n') as YamlMap;
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(CliConfig.fromYaml(good).streamThinking, isTrue);
    });

    test('the top-level key set matches what the CLI config reads', () {
      final bodies = [
        'lib/src/cli/cli_config.dart',
        'lib/src/model_roles/roles_config.dart',
        // The provider-queue resolver reads its section from both config
        // files at boot (issue #418).
        'lib/src/cli/startup.dart',
      ].map(File.new).map((file) => file.readAsStringSync());
      for (final key in configTopLevelKeys) {
        final found = bodies.any((body) => body.contains("'$key'"));
        expect(
          found,
          isTrue,
          reason: 'config key "$key" is not read by the CLI config parsers',
        );
      }
    });

    test('providerTimeouts validation agrees with CliConfig.fromYaml', () {
      final bad = loadYaml('providerTimeouts:\n  bogus: 1\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good =
          loadYaml('providerTimeouts:\n  connectTimeoutMs: 1000\n') as YamlMap;
      expect(() => CliConfig.fromYaml(good), returnsNormally);
    });

    test('skills validation agrees with CliConfig.fromYaml', () {
      final bad = loadYaml('skills:\n  access: sometimes\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good = loadYaml('skills:\n  access: ask\n') as YamlMap;
      expect(() => CliConfig.fromYaml(good), returnsNormally);
    });

    test('power validation agrees with CliConfig.fromYaml (issue #325)', () {
      final bad = loadYaml('power:\n  sleepPrevention: nap\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good = loadYaml('power:\n  sleepPrevention: system\n') as YamlMap;
      expect(
        CliConfig.fromYaml(good).powerSleepPrevention,
        PowerAssertionLevel.system,
      );
    });

    test('agent validation agrees with CliConfig.fromYaml (issue #273)', () {
      final bad = loadYaml('agent:\n  contextWindowCap: 16383\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      final good = loadYaml('agent:\n  contextWindowCap: 256000\n') as YamlMap;
      expect(() => CliConfig.fromYaml(good), returnsNormally);
    });

    test('agent validation agrees on the #729 raise path too', () {
      // A cap above the catalog window is the raise override: both the
      // shared validator and the boot parser accept it identically.
      final raised =
          loadYaml('agent:\n  contextWindowCap: 1000000\n') as YamlMap;
      final agentNode = raised['agent'] as YamlMap;
      expect(() => validateAgentSection(agentNode), returnsNormally);
      expect(() => CliConfig.fromYaml(raised), returnsNormally);
      expect(CliConfig.fromYaml(raised).contextWindowCap, 1000000);
    });

    test('agent validation agrees on the misuseBreaker kill switch '
        '(gh-1572)', () {
      // gh-1572 makes the emitter render `agent.misuseBreaker: false`;
      // the strict mirror must accept exactly what the boot parser
      // accepts, or `fa config check` false-fails on fa's own output and
      // the settings-hub agent upserts refuse to save.
      final bad = loadYaml('agent:\n  misuseBreaker: off\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      expect(() => validateAgentSection(bad['agent']), throwsConfigException);
      final good = loadYaml('agent:\n  misuseBreaker: false\n') as YamlMap;
      final agentNode = good['agent'] as YamlMap;
      expect(() => validateAgentSection(agentNode), returnsNormally);
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(CliConfig.fromYaml(good).misuseBreaker, isFalse);
    });

    test('agent validation agrees on the identicalCallExemptTools '
        'opt-out (gh-2465 rework)', () {
      // The gh-2461 abort text sends users to `agent.identicalCallExempt
      // Tools`; the strict mirror must accept exactly what the boot
      // parser accepts (a list of tool-name strings), or `fa config
      // check` false-fails on fa's own output.
      final badList =
          loadYaml('agent:\n  identicalCallExemptTools: watch\n') as YamlMap;
      expect(() => CliConfig.fromYaml(badList), throwsConfigException);
      expect(
        () => validateAgentSection(badList['agent']),
        throwsConfigException,
      );
      final badEntry =
          loadYaml('agent:\n  identicalCallExemptTools:\n    - 3\n') as YamlMap;
      expect(() => CliConfig.fromYaml(badEntry), throwsConfigException);
      expect(
        () => validateAgentSection(badEntry['agent']),
        throwsConfigException,
      );
      final good =
          loadYaml('agent:\n  identicalCallExemptTools:\n    - watch\n')
              as YamlMap;
      final agentNode = good['agent'] as YamlMap;
      expect(() => validateAgentSection(agentNode), returnsNormally);
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(CliConfig.fromYaml(good).identicalCallExemptTools, ['watch']);
    });

    test('agent validation agrees on the stuckTool section (gh-1054)', () {
      // The emitter renders `agent.stuckTool:` when configured; the
      // mirror validates it with the section's own strict parser so the
      // two can never disagree about a key again.
      final bad = loadYaml('agent:\n  stuckTool: 3\n') as YamlMap;
      expect(() => CliConfig.fromYaml(bad), throwsConfigException);
      expect(() => validateAgentSection(bad['agent']), throwsConfigException);
      final good =
          loadYaml('agent:\n  stuckTool:\n    floorSeconds: 90\n') as YamlMap;
      final agentNode = good['agent'] as YamlMap;
      expect(() => validateAgentSection(agentNode), returnsNormally);
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(
        CliConfig.fromYaml(good).stuckTool?.floor,
        const Duration(seconds: 90),
      );
    });

    test('agent validation agrees on the foregroundCall leaves (#1786)', () {
      // Same mirror discipline as stuckTool: each leaf validates through
      // ForegroundCallBudgetConfig.fromLeaves — the exact parser the
      // boot parser applies — so `fa config set` can never accept what
      // the boot rejects (and vice versa).
      final badSeconds =
          loadYaml('agent:\n  foregroundCallBudgetSeconds: 0\n') as YamlMap;
      expect(() => CliConfig.fromYaml(badSeconds), throwsConfigException);
      expect(
        () => validateAgentSection(badSeconds['agent']),
        throwsConfigException,
      );
      final badConvert =
          loadYaml('agent:\n  foregroundCallAutoConvert: maybe\n') as YamlMap;
      expect(() => CliConfig.fromYaml(badConvert), throwsConfigException);
      expect(
        () => validateAgentSection(badConvert['agent']),
        throwsConfigException,
      );
      final good =
          loadYaml(
                'agent:\n'
                '  foregroundCallBudgetSeconds: 300\n'
                '  foregroundCallAutoConvert: auto\n',
              )
              as YamlMap;
      final agentNode = good['agent'] as YamlMap;
      expect(() => validateAgentSection(agentNode), returnsNormally);
      expect(() => CliConfig.fromYaml(good), returnsNormally);
      expect(
        CliConfig.fromYaml(good).foregroundCall?.budget,
        const Duration(seconds: 300),
      );
      expect(CliConfig.fromYaml(good).foregroundCall?.autoConvert, isTrue);
    });

    test('everything the agent emitter renders passes the strict '
        'mirror validator', () {
      // Emitter↔validator parity, mechanically: every shape
      // `_agentSectionYaml` can render (cli_config.dart) must validate
      // (the same drift class the copyWith refactor closed for the
      // constructor — gh-1572 rework).
      final shapes = [
        CliConfig(contextWindowCap: 256000),
        CliConfig(agentLoadMode: 'pi'),
        CliConfig(misuseBreaker: false),
        CliConfig(identicalCallExemptTools: const ['watch', 'poll_status']),
        CliConfig(stuckTool: StuckToolConfig(floor: Duration(seconds: 90))),
        CliConfig(
          foregroundCall: ForegroundCallBudgetConfig(
            budget: Duration(seconds: 300),
            autoConvert: true,
          ),
        ),
        CliConfig(
          contextWindowCap: 256000,
          agentLoadMode: 'omp',
          misuseBreaker: false,
          stuckTool: const StuckToolConfig(),
        ),
      ];
      for (final config in shapes) {
        final doc = loadYaml(config.toYaml()) as YamlMap;
        final agentNode = doc['agent'];
        expect(
          agentNode,
          isA<YamlMap>(),
          reason: 'emitter: ${config.toYaml()}',
        );
        expect(
          () => validateAgentSection(agentNode),
          returnsNormally,
          reason:
              'the emitter wrote a section the validator rejects:\n'
              '${config.toYaml()}',
        );
      }
    });
  });
  group('host capability (AC11)', () {
    // The real web/iOS-container shape: no home directory (the global scope
    // is unreachable) and no process spawning.
    late MemoryExecutionEnv webEnv;
    late ConfigService webService;
    // A no-process host that still has a readable user file — pins the
    // stdio-vs-remote distinction itself.
    late MemoryExecutionEnv capEnv;
    late ConfigService capService;

    setUp(() {
      webEnv = MemoryExecutionEnv(cwd: '/work');
      webService = ConfigService(
        env: webEnv,
        homeDir: null,
        supportsProcesses: false,
      );
      capEnv = MemoryExecutionEnv(cwd: '/work');
      capService = ConfigService(
        env: capEnv,
        homeDir: '/home',
        supportsProcesses: false,
      );
    });

    const stdioNote =
        'mcp stdio server "fs" is not applicable on this host (no process '
        'spawning) — configure a remote server via `mcp.servers.fs.url` '
        'instead';

    test(
      'get of a stdio member answers not applicable, never dead config',
      () async {
        await webEnv.writeFile(
          _globalConfig,
          'mcp:\n  servers:\n    fs:\n      command: npx\n',
        );
        final result = await webService.get('mcp.servers.fs.command');
        expect(result.found, isFalse);
        expect(result.notApplicable, stdioNote);
        // The sibling args/env members are process-bound too.
        expect(
          (await webService.get('mcp.servers.fs.args')).notApplicable,
          stdioNote,
        );
      },
    );

    test('get of a whole stdio entry answers not applicable', () async {
      await capEnv.writeFile(
        _globalConfig,
        'mcp:\n  servers:\n    fs:\n      command: npx\n      args: [-y]\n',
      );
      final result = await capService.get('mcp.servers.fs');
      expect(result.notApplicable, stdioNote);
    });

    test('get of a remote server entry resolves normally', () async {
      await capEnv.writeFile(
        _globalConfig,
        'mcp:\n  servers:\n    web:\n      url: https://mcp.example\n',
      );
      final result = await capService.get('mcp.servers.web');
      expect(result.found, isTrue);
      expect(result.notApplicable, isNull);
      expect((await capService.get('mcp.servers.web.url')).found, isTrue);
    });

    test('global-scope writes answer honestly on a home-less host', () async {
      await expectLater(
        webService.set('provider', 'openai-completions'),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('global scope unavailable on this host'),
          ),
        ),
      );
    });

    test('set of a stdio entry is refused with the host reason', () async {
      await webEnv.writeFile(_globalConfig, 'mode: code\n');
      expect(
        () => webService.set('mcp.servers.fs.command', 'npx'),
        throwsA(
          isA<ConfigException>().having((e) => e.message, 'message', stdioNote),
        ),
      );
      expect(
        () => webService.set(
          'mcp.servers.fs',
          '{"command": "npx", "args": ["-y"]}',
        ),
        throwsConfigException,
      );
      // Nothing was written.
      expect((await webService.get('mcp.servers.fs.command')).found, isFalse);
    });

    test(
      'whole-section sets cannot smuggle stdio servers past the guard',
      () async {
        await webEnv.writeFile(_globalConfig, 'mode: code\n');
        // Path depth must not bypass the capability check: the CONTENT of
        // a whole-section write is inspected (issue #29 AC11/E13).
        await expectLater(
          webService.set('mcp', '{"servers":{"fs":{"command":"npx"}}}'),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              contains('mcp stdio server "fs" is not applicable'),
            ),
          ),
        );
        await expectLater(
          webService.set('mcp.servers', '{"fs":{"args":["-y"]}}'),
          throwsConfigException,
        );
        // Remote-only content passes the capability guard.
        await capService.set(
          'mcp.servers',
          '{"web":{"url":"https://mcp.example"}}',
        );
        expect(
          (await capService.get('mcp.servers.web.url')).display,
          'https://mcp.example',
        );
        // A scalar under mcp, and mcp-section content without servers,
        // are content the guard does not refuse.
        await capService.set('mcp.enabled', 'true');
        expect((await capService.get('mcp.enabled')).display, 'true');
        // Nothing dead was written by the refused sets.
        expect(
          (await webService.get('mcp.servers.fs.command')).notApplicable,
          stdioNote,
        );
      },
    );

    test('get of a whole section answers not applicable when it carries '
        'stdio entries', () async {
      await capEnv.writeFile(
        _globalConfig,
        'mcp:\n  servers:\n    fs:\n      command: npx\n',
      );
      expect(
        (await capService.get('mcp.servers')).notApplicable,
        contains('mcp stdio server "fs"'),
      );
      expect(
        (await capService.get('mcp')).notApplicable,
        contains('mcp stdio server "fs"'),
      );
    });

    test('set of a remote server entry succeeds on the same host', () async {
      final result = await capService.set(
        'mcp.servers.web',
        '{"url": "https://mcp.example", "transport": "streamable-http"}',
      );
      expect(result.scope, 'global');
      expect(
        (await capService.get('mcp.servers.web.url')).display,
        'https://mcp.example',
      );
    });

    test('check warns about existing stdio entries as dead config', () async {
      await capEnv.writeFile(
        _globalConfig,
        'mcp:\n  servers:\n    fs:\n      command: npx\n',
      );
      final report = await capService.check();
      expect(report.ok, isTrue); // a warning, not an error
      expect(
        report.warnings.single.message,
        contains('mcp stdio server "fs" cannot run on this host'),
      );
    });
    test(
      'the desktop default still resolves and writes stdio entries',
      () async {
        await env.writeFile(
          _globalConfig,
          'mcp:\n  servers:\n    fs:\n      command: npx\n',
        );
        expect((await service.get('mcp.servers.fs.command')).display, 'npx');
        final report = await checkOrThrow(service);
        expect(report.warnings, isEmpty);
      },
    );

    test('config tool get renders the not-applicable answer (config_tool_test '
        'covers the schema; this pins the AC11 wording end to end)', () async {
      await webEnv.writeFile(
        _globalConfig,
        'mcp:\n  servers:\n    fs:\n      command: npx\n',
      );
      final result = await webService.get('mcp.servers.fs.args');
      expect(result.notApplicable, contains('not applicable on this host'));
    });
  });

  group('compaction.* provenance — the winning layer (gh-2582 AC3)', () {
    test('an env var beats project and global and names its layer', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\ncompaction:\n  softRatio: 0.9\n',
      );
      await env.writeFile(
        _projectConfig,
        '$_validProject\ncompaction:\n  softRatio: 0.8\n',
      );
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {'FA_COMPACTION__SOFT_RATIO': '0.3'},
      );
      final result = await envService.get('compaction.softRatio');
      expect(result.found, isTrue);
      expect(result.display, '0.3');
      expect(result.scope, 'env');
      expect(result.file, contains('FA_COMPACTION__SOFT_RATIO'));
    });

    test('a queue head entry block beats the env channel', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'providersQueue:\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-5.3-flash\n'
        '      apiKeyEnv: ZAI_KEY\n'
        '      compaction:\n'
        '        softRatio: 0.3\n',
      );
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        // The entry's key resolves — a servable queue (gh-2582 review r2:
        // the reported entry is the SERVED one; the keyless case is the
        // skip test below).
        environment: const {
          'ZAI_KEY': 'key-one',
          'FA_COMPACTION__SOFT_RATIO': '0.5',
        },
      );
      final result = await envService.get('compaction.softRatio');
      expect(result.scope, 'queue');
      expect(result.display, '0.3');
    });

    test('the bare compaction key resolves the section — no crash '
        '(gh-2582 review r2: the RangeError on segments[1])', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\ncompaction:\n  softRatio: 0.9\n',
      );
      final result = await service.get('compaction');
      expect(result.found, isTrue);
      expect(result.scope, 'global');
      expect(result.display, contains('0.9'));
    });

    test('the bare compaction key with no section anywhere stays a clean '
        'not-set (the guard must not crash the file walk either)', () async {
      final result = await service.get('compaction');
      expect(result.found, isFalse);
    });

    test('a keyless head entry is skipped — the SERVED entry names the '
        'layer (gh-2582 review r2: head vs active-entry drift)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'providersQueue:\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-5.3-flash\n'
        '      apiKeyEnv: ZAI_KEY\n'
        '      compaction:\n'
        '        softRatio: 0.3\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-5.5\n'
        '      apiKeyEnv: ZAI_TWO_KEY\n'
        '      compaction:\n'
        '        softRatio: 0.5\n',
      );
      // The head's key env is absent (rotated out); only the second
      // entry serves. The env override must lose to the active entry's
      // wholesale block.
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {
          'ZAI_TWO_KEY': 'key-two',
          'FA_COMPACTION__SOFT_RATIO': '0.7',
        },
      );
      final result = await envService.get('compaction.softRatio');
      expect(result.scope, 'queue');
      expect(result.display, '0.5');
    });

    test('a ref entry in a file queue fails get the way it fails boot '
        '(gh-2582 review r2: get must not succeed on a queue the boot '
        'rejects)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'customProviders:\n'
        '  - name: kimi_me\n'
        '    apiType: openai-completions\n'
        '    baseUrl: https://kimi.test/v1\n'
        '    modelId: kimi-k2\n'
        '    keyName: KIMI_API_KEY\n'
        'providersQueue:\n'
        '  - ref: kimi_me\n',
      );
      await expectLater(
        service.get('compaction.softRatio'),
        throwsConfigException,
      );
    });

    test('an FA_PROVIDERS_QUEUE env queue names its scope and the active '
        'entry block (the env branch of the shared scope chain)', () async {
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: {
          'FA_PROVIDERS_QUEUE': jsonEncode([
            {
              'provider_type': 'zai',
              'provider_config': {
                'model': 'glm-5.3-flash',
                'apiKeyEnv': 'ZAI_KEY',
                'compaction': {'softRatio': 0.4},
              },
            },
          ]),
          'ZAI_KEY': 'key-one',
        },
      );
      final result = await envService.get('compaction.softRatio');
      expect(result.scope, 'queue');
      expect(result.display, '0.4');
      expect(result.file, 'FA_PROVIDERS_QUEUE env');
    });

    test(
      'a malformed FA_PROVIDERS_QUEUE fails get the way it fails boot',
      () async {
        final envService = ConfigService(
          env: env,
          homeDir: '/home',
          environment: const {'FA_PROVIDERS_QUEUE': '[{not json'},
        );
        await expectLater(
          envService.get('compaction.softRatio'),
          throwsConfigException,
        );
      },
    );

    test('the handOver knobs print their resolved numeric defaults '
        '(gh-2582 review r2: stable stdout for value parsers)', () async {
      expect(
        (await service.get('compaction.handOver.maxTokens')).display,
        '8192',
      );
      expect(
        (await service.get('compaction.handOver.hysteresisTurns')).display,
        '3',
      );
    });

    test(
      'project/global/file precedence unchanged without env and queue',
      () async {
        await env.writeFile(
          _globalConfig,
          '$_validGlobal\ncompaction:\n  softRatio: 0.9\n',
        );
        final result = await service.get('compaction.softRatio');
        expect(result.scope, 'global');
        expect(result.display, '0.9');
      },
    );

    test(
      'an unset knob reports the default layer with the default text',
      () async {
        final result = await service.get('compaction.softRatio');
        expect(result.found, isTrue);
        expect(result.scope, 'default');
        expect(result.display, contains('default'));
      },
    );

    test('the six knobs map to their env vars', () async {
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {
          'FA_COMPACTION__KEEP_RECENT_TOKENS': '30000',
          'FA_COMPACTION__HANDOVER__MAX_TOKENS': '4096',
        },
      );
      expect(
        (await envService.get('compaction.keepRecentTokens')).scope,
        'env',
      );
      expect(
        (await envService.get('compaction.keepRecentTokens')).display,
        '30000',
      );
      final handOver = await envService.get('compaction.handOver.maxTokens');
      expect(handOver.scope, 'env');
      expect(handOver.display, '4096');
    });

    test('a queue block answers every knob — the six-value read-back '
        '(the knob lookup is exercised per arm, not just softRatio)', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'providersQueue:\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-5.3-flash\n'
        '      apiKeyEnv: ZAI_KEY\n'
        '      compaction:\n'
        '        softRatio: 0.3\n'
        '        triggerRatio: 0.45\n'
        '        keepRecentTokens: 30000\n'
        '        handOver:\n'
        '          maxTokens: 4096\n'
        '          hysteresisTurns: 5\n',
      );
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {'ZAI_KEY': 'key-one'},
      );
      // triggerRatio+reserveTokens are mutually exclusive in ONE block
      // (CompactionTuning._validateExclusivity), so reserveTokens rides
      // outside — its knob arm still answers, queue-scoped, with the
      // default token (a present block owns every knob).
      final expected = <String, String>{
        'compaction.softRatio': '0.3',
        'compaction.triggerRatio': '0.45',
        'compaction.reserveTokens': 'default',
        'compaction.keepRecentTokens': '30000',
        'compaction.handOver.maxTokens': '4096',
        'compaction.handOver.hysteresisTurns': '5',
      };
      for (final entry in expected.entries) {
        final result = await envService.get(entry.key);
        expect(result.scope, 'queue', reason: entry.key);
        expect(result.display, entry.value, reason: entry.key);
        expect(result.file, 'user ~/.fah/config.yaml', reason: entry.key);
      }
    });

    test('a present block owns every knob WHOLESALE — a knob it omits '
        'prints the queue-scoped default, never a file/env layer', () async {
      await env.writeFile(
        _globalConfig,
        '$_validGlobal\n'
        'providersQueue:\n'
        '  - provider_type: zai\n'
        '    provider_config:\n'
        '      model: glm-5.3-flash\n'
        '      apiKeyEnv: ZAI_KEY\n'
        '      compaction:\n'
        '        softRatio: 0.3\n',
      );
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        // The env channel must LOSE to the block for every knob the block
        // carries — and stay silent (no fall-through) for one it omits.
        environment: const {
          'ZAI_KEY': 'key-one',
          'FA_COMPACTION__TRIGGER_RATIO': '0.5',
        },
      );
      final set = await envService.get('compaction.triggerRatio');
      expect(set.scope, 'queue');
      expect(set.display, 'default');
      expect(set.file, 'user ~/.fah/config.yaml');
    });

    test('a bad env value is a check ERROR naming the env var', () async {
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {'FA_COMPACTION__SOFT_RATIO': '1.5'},
      );
      final report = await envService.check();
      expect(report.ok, isFalse);
      expect(
        report.errors.any(
          (e) => e.message.contains('FA_COMPACTION__SOFT_RATIO'),
        ),
        isTrue,
      );
    });

    test('check lists the env-sourced keys (note lines)', () async {
      final envService = ConfigService(
        env: env,
        homeDir: '/home',
        environment: const {
          'FA_COMPACTION__SOFT_RATIO': '0.3',
          'FA_COMPACTION__KEEP_RECENT_TOKENS': '30000',
        },
      );
      final report = await envService.check();
      expect(report.ok, isTrue);
      expect(
        report.notes.any(
          (n) =>
              n.contains('compaction.softRatio') &&
              n.contains('FA_COMPACTION__SOFT_RATIO'),
        ),
        isTrue,
      );
      expect(
        report.notes.any(
          (n) =>
              n.contains('compaction.keepRecentTokens') &&
              n.contains('FA_COMPACTION__KEEP_RECENT_TOKENS'),
        ),
        isTrue,
      );
    });
  });
}
