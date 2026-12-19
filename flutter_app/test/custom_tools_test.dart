import 'package:fa/services/custom_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

FaProductConfig product() => FaProductConfig.fromJson({
  'productId': 'aiin',
  'displayName': 'AIIN',
  'customTools': [
    {
      'name': 'aiin_tools',
      'description': 'Read AIIN account data and call AIN API models.',
      'module': 'assets/custom_tools/aiin_tools.js',
      'discoveryHint':
          'Use for AIIN balance, per-key spend, keys, models and model calls.',
      'approvalTier': 'read',
      'parameters': {
        'type': 'object',
        'properties': {
          'operation': {
            'type': 'string',
            'enum': ['get_balance', 'list_models', 'call_model'],
          },
        },
        'required': ['operation'],
      },
    },
  ],
});

void main() {
  test('base prompt carries only the configured compact discovery hint', () {
    final prompt = customToolsSystemPrompt(product());
    expect(prompt, contains('`aiin_tools`'));
    expect(prompt, contains('others'));
    expect(prompt, isNot(contains('/v1/')));
    expect(customToolsSystemPrompt(FaProductConfig.stock), isEmpty);
  });

  test('binding preserves the on-demand schema and approval tier', () async {
    final binding = buildCustomToolBindings(
      product(),
      sourceLoader: (_) async => '',
    ).single;
    expect(binding.tool.name, 'aiin_tools');
    expect(binding.tool.tier, ApprovalTier.read);
    expect(binding.tool.parameters['required'], ['operation']);
    await binding.dispose();
  });
}
