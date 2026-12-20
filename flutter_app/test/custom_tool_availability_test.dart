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

AgentTool _customTool({void Function()? onExecute}) => AgentTool(
  name: 'aiin_tools',
  description: 'AIN account and model operations',
  parameters: const {'type': 'object'},
  execute: (args, cancelToken, onUpdate) async {
    onExecute?.call();
    return ToolExecutionResult.text('{"ok":true}');
  },
);

void main() {
  late ToolRegistry registry;
  late Agent agent;
  late AgentToolAvailability availability;

  void fixture({ToolsConfig config = const ToolsConfig()}) {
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
      tools: const [],
      onDevice: false,
      registry: registry,
      rebuildPrompt: () {},
      initialConfig: config,
    );
  }

  test(
    'aiin_tools stays deferred until others mounts its full schema',
    () async {
      fixture();
      var executions = 0;
      availability.registerLateTools([
        _customTool(onExecute: () => executions++),
      ], availabilityId: 'aiin_tools');

      expect(availability.hasLateFamily('aiin_tools'), isTrue);
      expect(
        availability.availability['aiin_tools']!.capabilityPresent,
        isTrue,
      );
      expect(registry.contains('aiin_tools'), isFalse);
      expect(registry.contains(othersToolName), isTrue);

      final mounted = await registry
          .lookup(othersToolName)!
          .execute(
            const {'tool_name': 'aiin_tools'},
            CancelTokenSource().token,
            null,
          );
      expect(
        (mounted.content.single as TextContent).text,
        contains('Loaded `aiin_tools`'),
      );
      expect(registry.contains('aiin_tools'), isTrue);

      await agent.toolExecutor(
        ToolCall(id: '1', name: 'aiin_tools', arguments: const {}),
        CancelTokenSource().token,
        null,
      );
      expect(executions, 1);
    },
  );

  test(
    'a persisted aiin_tools disable hides and tombstones the tool',
    () async {
      fixture(config: const ToolsConfig(tools: {'aiin_tools': false}));
      var executions = 0;
      availability.registerLateTools([
        _customTool(onExecute: () => executions++),
      ], availabilityId: 'aiin_tools');

      expect(availability.availability['aiin_tools']!.enabled, isFalse);
      expect(registry.contains(othersToolName), isFalse);
      final result = await agent.toolExecutor(
        ToolCall(id: '1', name: 'aiin_tools', arguments: const {}),
        CancelTokenSource().token,
        null,
      );
      expect((result.content.single as TextContent).text, contains('disabled'));
      expect(executions, 0);
    },
  );
}
