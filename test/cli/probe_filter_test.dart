import 'package:flutter_agent_harness/src/model_roles/provider_catalog.dart';
import 'package:test/test.dart';

void main() {
  test('filter probe', () {
    // ignore: avoid_print
    print('enabled(openai)=${providerEnabledInBuild('openai')}');
    // ignore: avoid_print
    print('enabled(anthropic)=${providerEnabledInBuild('anthropic')}');
    providerFilterEnvOverride = 'anthropic';
    // ignore: avoid_print
    print('with override: enabled(openai)=${providerEnabledInBuild('openai')}');
    providerFilterEnvOverride = null;
    // ignore: avoid_print
    print('names=${enabledProviders().take(8).toList()}');
  });
}
