import 'package:fa/services/jsr_custom_tool_executor.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('JSR custom tool executes through the host fetch bridge', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final product = FaProductConfig.fromJson({
        'productId': 'aiin',
        'displayName': 'AIIN',
        'apiEndpoint': 'https://api.example/v1',
        'hostConnection': {
          'name': 'AIIN',
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {
            'storage': 'localStorage',
            'key': 'aiin_agent_session',
          },
          'defaultModel': 'aiin/test',
        },
        'customTools': [
          {
            'name': 'aiin_tools',
            'description': 'AIIN tools',
            'module': 'assets/custom_tools/aiin_tools.js',
            'parameters': {'type': 'object'},
          },
        ],
      });
      final client = MockClient((request) async {
        expect(request.headers['Accept'], 'application/json');
        if (request.url.path.endsWith('/audio/speech')) {
          return http.Response.bytes(
            [1, 2, 3],
            200,
            headers: {'content-type': 'audio/mpeg'},
          );
        }
        expect(request.url, Uri.parse('https://api.example/v1/models'));
        return http.Response('{"models":[{"alias":"aiin/test"}]}', 200);
      });
      final executor = JsrCustomToolExecutor(
        productConfig: product,
        toolConfig: product.customTools.single,
        client: client,
        sourceLoader: (_) async => r'''
globalThis.customToolExecute = function(args) {
  var url = args.operation === 'speech'
    ? 'https://api.example/v1/audio/speech'
    : 'https://api.example/v1/models';
  return jsr.fetchJson(url, {
    headers: {Accept: 'application/json'}
  }).then(function(data) {
    if (args.operation === 'speech') return data;
    return {first: data.models[0].alias, operation: args.operation};
  });
};
''',
      );
      addTearDown(executor.dispose);

      final result = await executor.execute(const {
        'operation': 'list_models',
      }, null);
      expect(result, {'first': 'aiin/test', 'operation': 'list_models'});

      final speech = await executor.execute(const {
        'operation': 'speech',
      }, null);
      expect(speech, {'__binary': true, 'mime': 'audio/mpeg', 'data': 'AQID'});
    });
  });
}
