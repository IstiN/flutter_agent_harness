import 'package:fa/services/agent_tool_availability.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

const _model = Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

AgentTool _hostTool(
  String namespace,
  String operation, {
  void Function()? onExecute,
}) {
  final name = 'hostapi.$namespace.$operation';
  return AgentTool(
    name: name,
    description: '$operation through $namespace\nlonger documentation',
    parameters: const {'type': 'object', 'properties': <String, Object?>{}},
    execute: (args, cancelToken, onUpdate) async {
      onExecute?.call();
      return ToolExecutionResult.text('$name ok');
    },
  );
}

AgentTool _wiredTool(String name) => AgentTool(
  name: name,
  description: '$name documentation',
  parameters: const {'type': 'object', 'properties': <String, Object?>{}},
  execute: (args, cancelToken, onUpdate) async =>
      ToolExecutionResult.text('$name ok'),
);

final class _Fixture {
  _Fixture({
    ToolsConfig initialConfig = const ToolsConfig(),
    AgentLoadMode loadMode = AgentLoadMode.defaultMode,
    List<AgentTool> tools = const [],
  }) {
    registry = ToolRegistry([]);
    agent = Agent(
      model: _model,
      toolRegistry: registry,
      streamFunction: (model, context, {cancelToken}) {
        final stream = AssistantMessageEventStream();
        stream.end();
        return stream;
      },
    );
    availability = AgentToolAvailability(
      agent: agent,
      tools: tools,
      onDevice: false,
      registry: registry,
      rebuildPrompt: () {},
      initialConfig: initialConfig,
      loadMode: loadMode,
    );
  }

  late final ToolRegistry registry;
  late final Agent agent;
  late final AgentToolAvailability availability;
}

String _text(ToolExecutionResult result) =>
    (result.content.single as TextContent).text;

void main() {
  test('late registration preserves disabled wired tools for re-enable', () {
    final fixture = _Fixture(
      tools: [_wiredTool('web_search')],
      initialConfig: const ToolsConfig(
        tools: <String, bool>{'web_search': false},
      ),
    );
    expect(fixture.registry.contains('web_search'), isFalse);

    fixture.availability.registerLateTools([_hostTool('acme', 'get_balance')]);
    expect(
      fixture.availability.availability['web_search']!.capabilityPresent,
      isTrue,
    );

    fixture.availability.setEnabled('web_search', true);
    expect(fixture.availability.availability['web_search']!.enabled, isTrue);
    expect(fixture.registry.contains('web_search'), isTrue);
  });

  test(
    'late registration preserves deferred wired tools for mounting',
    () async {
      final fixture = _Fixture(tools: [_wiredTool('memory_list')]);
      expect(fixture.registry.contains('memory_list'), isFalse);

      fixture.availability.registerLateTools([
        _hostTool('acme', 'get_balance'),
      ]);
      expect(
        fixture.availability.availability['memory']!.capabilityPresent,
        isTrue,
      );

      await fixture.registry
          .lookup(othersToolName)!
          .execute(
            const {'tool_name': 'memory_list'},
            CancelTokenSource().token,
            null,
          );
      expect(fixture.registry.contains('memory_list'), isTrue);
    },
  );

  test(
    'late host API tools are projected, discovered and mounted by family',
    () async {
      final fixture = _Fixture();
      var executions = 0;
      fixture.availability.registerLateTools([
        _hostTool('acme', 'get_balance', onExecute: () => executions++),
        _hostTool('acme', 'post_keys'),
      ]);

      expect(fixture.availability.hasLateFamily('acme'), isTrue);
      expect(
        fixture.availability.availability['acme']!.capabilityPresent,
        isTrue,
      );
      expect(fixture.availability.availability['acme']!.enabled, isTrue);
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isFalse);
      expect(fixture.registry.contains('hostapi.acme.post_keys'), isFalse);
      expect(fixture.registry.contains(othersToolName), isTrue);

      // Rebuilding for another namespace must not forget the hidden originals.
      fixture.availability.registerLateTools([
        _hostTool('billing', 'get_status'),
      ]);
      expect(
        fixture.availability.availability['acme']!.capabilityPresent,
        isTrue,
      );
      expect(fixture.availability.availability['billing']!.enabled, isTrue);
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isFalse);
      expect(fixture.registry.contains('hostapi.billing.get_status'), isFalse);

      final listing = await fixture.registry
          .lookup(othersToolName)!
          .execute({}, CancelTokenSource().token, null);
      expect(_text(listing), contains('hostapi.acme.get_balance'));
      expect(_text(listing), contains('hostapi.acme.post_keys'));

      final mounted = await fixture.registry
          .lookup(othersToolName)!
          .execute(
            {'tool_name': 'hostapi.acme.get_balance'},
            CancelTokenSource().token,
            null,
          );
      expect(_text(mounted), startsWith('Loaded `hostapi.acme.get_balance`'));
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isTrue);
      expect(fixture.registry.contains('hostapi.acme.post_keys'), isTrue);

      final result = await fixture.agent.toolExecutor(
        ToolCall(
          id: 'call-1',
          name: 'hostapi.acme.get_balance',
          arguments: const {},
        ),
        CancelTokenSource().token,
        null,
      );
      expect(_text(result), 'hostapi.acme.get_balance ok');
      expect(executions, 1);
    },
  );

  test(
    'a persisted namespace false hides and tombstones the late family',
    () async {
      final fixture = _Fixture(
        initialConfig: const ToolsConfig(tools: {'acme': false}),
      );
      var executions = 0;
      fixture.availability.registerLateTools([
        _hostTool('acme', 'get_balance', onExecute: () => executions++),
      ]);

      final resolved = fixture.availability.availability['acme']!;
      expect(resolved.capabilityPresent, isTrue);
      expect(resolved.enabled, isFalse);
      expect(resolved.reason, 'disabled by runtime');
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isFalse);
      expect(fixture.registry.contains(othersToolName), isFalse);

      final result = await fixture.agent.toolExecutor(
        ToolCall(
          id: 'call-1',
          name: 'hostapi.acme.get_balance',
          arguments: const {},
        ),
        CancelTokenSource().token,
        null,
      );
      expect(_text(result), contains('is disabled'));
      expect(executions, 0);

      expect(fixture.availability.setEnabled('acme', true), isTrue);
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isTrue);
    },
  );

  for (final mode in [AgentLoadMode.omp, AgentLoadMode.pi]) {
    test('late host API tools obey ${mode.label} load mode', () {
      final fixture = _Fixture(loadMode: mode);
      fixture.availability.registerLateTools([
        _hostTool('acme', 'get_balance'),
      ]);

      expect(fixture.availability.availability['acme']!.enabled, isTrue);
      expect(fixture.registry.contains('hostapi.acme.get_balance'), isFalse);
      expect(
        fixture.registry.contains(othersToolName),
        mode == AgentLoadMode.omp,
      );
    });
  }
}
