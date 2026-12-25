import 'package:flutter_agent_harness/src/config/config_service.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:test/test.dart';

const _global = '/home/.fah/config.yaml';

Future<ConfigCheckReport> _checkVoice(
  String? voiceYaml, {
  bool scalar = false,
}) async {
  final env = MemoryExecutionEnv(cwd: '/work');
  final yaml = voiceYaml == null
      ? 'provider: openai-completions\nmodel: m\n'
      : scalar
      ? 'provider: openai-completions\nmodel: m\nvoice: $voiceYaml'
      : 'provider: openai-completions\nmodel: m\nvoice:\n$voiceYaml';
  await env.writeFile(_global, yaml);
  return ConfigService(env: env, homeDir: '/home').check();
}

void main() {
  group('voice section validation', () {
    test('absent or empty voice section is accepted', () async {
      expect((await _checkVoice(null)).ok, isTrue);
      expect((await _checkVoice('  contextWindowCap: null\n')).ok, isTrue);
    });

    test('valid contextWindowCap passes', () async {
      expect((await _checkVoice('  contextWindowCap: 200000\n')).ok, isTrue);
      expect((await _checkVoice('  contextWindowCap: 16384\n')).ok, isTrue);
    });

    test('non-map voice section is rejected with the label', () async {
      final report = await _checkVoice('42', scalar: true);
      expect(report.ok, isFalse);
      expect(report.errors.join('\n'), contains('voice section must be a map'));
    });

    test('contextWindowCap below the minimum is rejected', () async {
      final report = await _checkVoice('  contextWindowCap: 100\n');
      expect(report.ok, isFalse);
      expect(
        report.errors.join('\n'),
        contains('contextWindowCap must be an integer >= 16384'),
      );
    });

    test('non-integer contextWindowCap is rejected', () async {
      final report = await _checkVoice('  contextWindowCap: big\n');
      expect(report.ok, isFalse);
      expect(
        report.errors.join('\n'),
        contains('contextWindowCap must be an integer >= 16384'),
      );
    });
  });
}
