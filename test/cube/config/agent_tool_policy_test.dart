import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

CubeSpec parse(String spec) => CubeSpec.fromYaml(
  loadYaml('apiVersion: fa/v1\nkind: Cube\nmetadata: {name: t}\n$spec'),
);

void main() {
  group('CubeAgentToolPolicy', () {
    test('an absent section keeps every tool and the cache key', () {
      final spec = parse('spec: {}');
      expect(spec.agentTools.restricts, isFalse);
      expect(spec.agentTools.permits('web_search'), isTrue);
      expect(
        (spec.toCanonicalMap()['spec']! as Map).containsKey('agentTools'),
        isFalse,
      );
    });

    test('allow narrows, deny wins, a trailing * is a prefix', () {
      final policy = parse(
        'spec: {agentTools: {allow: [read, "mcp*"], deny: [mcp:evil]}}',
      ).agentTools;
      expect(policy.permits('read'), isTrue);
      expect(policy.permits('mcp'), isTrue);
      expect(policy.permits('mcp:evil'), isFalse);
      expect(policy.permits('write'), isFalse);
      expect(policy.toCanonicalMap(), {
        'allow': ['mcp*', 'read'],
        'deny': ['mcp:evil'],
      });
    });

    test('deny alone subtracts from the full surface', () {
      final policy = parse('spec: {agentTools: {deny: [task]}}').agentTools;
      expect(policy.permits('task'), isFalse);
      expect(policy.permits('read'), isTrue);
    });

    test('schema problems are loud', () {
      expect(
        () => parse('spec: {agentTools: {only: [read]}}'),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => parse('spec: {agentTools: [read]}'),
        throwsA(isA<ConfigException>()),
      );
    });
  });

  group('preset agent tool levels', () {
    CubeAgentToolPolicy level(String id) =>
        CubePresets.maybeSpec(name: id, cwd: '/w')!.agentTools;

    test('L1 keeps local work and own-session recall only', () {
      final l1 = level('l1-full');
      for (final id in ['read', 'write', 'bash', 'session_search', 'ask']) {
        expect(l1.permits(id), isTrue, reason: id);
      }
      for (final id in [
        'web_search',
        'task',
        'mcp',
        'memory',
        'config',
        'bash_job',
        'compact_expand',
        'obligations',
        'checkpoint',
      ]) {
        expect(l1.permits(id), isFalse, reason: id);
      }
    });

    test('L2 adds web and subagents, L3 everything', () {
      expect(level('l2').permits('web_search'), isTrue);
      expect(level('l2').permits('task'), isTrue);
      expect(level('l2').permits('mcp'), isFalse);
      expect(level('l3-core').permits('mcp'), isTrue);
    });
  });

  test('the resolver stamps the absolute manifest path', () async {
    final env = MemoryExecutionEnv(cwd: '/proj');
    await env.writeFile(
      '/proj/.fah/cubes/demo.yaml',
      'apiVersion: fa/v1\nkind: Cube\nmetadata: {name: demo}\n',
    );
    final byName = await CubeResolver.resolve(env: env, name: 'demo');
    expect(byName!.sourcePath, '/proj/.fah/cubes/demo.yaml');
    final byPath = await CubeResolver.resolve(
      env: env,
      path: './.fah/cubes/demo.yaml',
    );
    expect(byPath!.sourcePath, '/proj/.fah/cubes/demo.yaml');
    final preset = await CubeResolver.resolve(env: env, name: 'l1');
    expect(preset!.sourcePath, isNull);
    expect(
      byName.withHostProtections(const []).filesystem.protectedMounts.single,
      isA<CubeMount>().having(
        (m) => m.access,
        'access',
        CubePathAccess.readOnly,
      ),
    );
  });
}
