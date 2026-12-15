import 'dart:convert';

import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/services/host_api_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final class _Bridge implements HostSessionBridge {
  @override
  String? read(String key) => key == 'access' ? '"host-jwt"' : null;

  @override
  void write({
    required String accessKey,
    required String refreshKey,
    required String access,
    required String refresh,
  }) {}
}

FaProductConfig _product() => FaProductConfig.fromJson({
  'productId': 'ain',
  'displayName': 'AIIN Agent',
  'apiEndpoint': 'https://api.ain.example/v1',
  'featureFlags': <String>[],
  'hostConnection': {
    'name': 'AIIN',
    'baseUrl': 'https://api.ain.example/v1',
    'sessionBridge': {'storage': 'localStorage', 'key': 'session'},
    'sessionAdopt': {
      'storage': 'localStorage',
      'accessKey': 'access',
      'refreshKey': 'refresh',
    },
    'defaultModel': 'ain/aiin_flash',
    'tools': {
      'namespace': 'ain',
      'swaggerUrl': 'https://api.ain.example/billing/swagger/doc.json',
      'excludePaths': ['/v1/chat/completions'],
    },
  },
});

Map<String, Object?> _swagger() => {
  'swagger': '2.0',
  'host': 'api.ain.example',
  'basePath': '/',
  'produces': ['application/json'],
  'definitions': {
    'CreateKey': {
      'type': 'object',
      'additionalProperties': false,
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    'SecretSettings': {
      'type': 'object',
      'properties': {
        'secretKey': {'type': 'string'},
      },
    },
  },
  'paths': {
    '/health': {
      'get': {'summary': 'Outside the configured v1 prefix'},
    },
    '/v1/balance': {
      'get': {'summary': 'Get caller balance'},
    },
    '/v1/keys': {
      'post': {
        'summary': 'Create key',
        'parameters': [
          {
            'in': 'body',
            'name': 'body',
            'required': true,
            'schema': {r'$ref': '#/definitions/CreateKey'},
          },
        ],
      },
    },
    '/v1/keys/{id}': {
      'delete': {
        'parameters': [
          {'in': 'path', 'name': 'id', 'type': 'string', 'required': true},
        ],
      },
    },
    '/v1/items': {
      'get': {
        'operationId': 'listUserItems',
        'parameters': [
          {'in': 'query', 'name': 'verbose', 'type': 'boolean'},
        ],
      },
    },
    '/v1/chat/completions': {
      'post': {'summary': 'Excluded proxy'},
    },
    '/v1/media/{id}': {
      'get': {
        'produces': ['application/octet-stream'],
        'parameters': [
          {'in': 'path', 'name': 'id', 'type': 'string', 'required': true},
        ],
      },
    },
    '/v1/admin/webpay': {
      'put': {
        'parameters': [
          {
            'in': 'body',
            'name': 'body',
            'schema': {r'$ref': '#/definitions/SecretSettings'},
          },
        ],
      },
    },
  },
};

void main() {
  test('generates deterministic names, schemas and approval tiers', () {
    final operations = parseHostApiOperations(
      document: _swagger(),
      connection: _product().hostConnection!,
    );
    final byName = {for (final op in operations) op.name: op};
    expect(
      byName.keys,
      containsAll([
        'hostapi.ain.get_balance',
        'hostapi.ain.post_keys',
        'hostapi.ain.delete_keys_id',
        'hostapi.ain.list_user_items',
      ]),
    );
    expect(byName.keys, isNot(contains('hostapi.ain.get_health')));
    expect(byName.keys, isNot(contains('hostapi.ain.get_media_id')));
    expect(byName.keys, isNot(contains('hostapi.ain.put_admin_webpay')));
    expect(byName.keys, isNot(contains('hostapi.ain.post_chat_completions')));
    expect(byName['hostapi.ain.get_balance']!.tier, ApprovalTier.read);
    expect(byName['hostapi.ain.post_keys']!.tier, ApprovalTier.write);
    final body =
        byName['hostapi.ain.post_keys']!.parameters['properties']
            as Map<String, Object?>;
    final bodySchema = body['body']! as Map<String, Object?>;
    expect(bodySchema['additionalProperties'], isFalse);
    expect(byName['hostapi.ain.post_keys']!.parameters['required'], ['body']);
  });

  test('system prompt routes host-service questions through Swagger tools', () {
    final prompt = hostApiToolsSystemPrompt(_product());
    expect(prompt, contains('hostapi.ain'));
    expect(prompt, contains('ain.example'));
    expect(prompt, contains('`others`'));
    expect(prompt, contains('Never ask for an API key'));
    expect(hostApiToolsSystemPrompt(FaProductConfig.stock), isEmpty);
  });

  test('rejects a Swagger host outside the configured API origin', () {
    final document = _swagger()..['host'] = 'evil.example';
    expect(
      () => parseHostApiOperations(
        document: document,
        connection: _product().hostConnection!,
      ),
      throwsFormatException,
    );
  });

  test(
    'executes with adopted auth and redacts secret response fields',
    () async {
      late http.Request captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode({'balance_micro_byn': 500970000, 'key': 'new-secret'}),
          200,
        );
      });
      final tools = hostApiToolsFromSwagger(
        document: _swagger(),
        productConfig: _product(),
        client: client,
        bridge: _Bridge(),
      );
      final balance = tools.singleWhere(
        (tool) => tool.name == 'hostapi.ain.get_balance',
      );
      final result = await balance.execute(const {}, null, null);
      expect(captured.headers['Authorization'], 'Bearer host-jwt');
      expect(captured.url.origin, 'https://api.ain.example');
      expect(captured.url.path, '/v1/balance');
      final text = (result.content.single as TextContent).text;
      expect(text, contains('500970000'));
      expect(text, isNot(contains('new-secret')));
      expect(text, contains('<redacted>'));
    },
  );

  test('binds path parameters and JSON request bodies', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return http.Response('{}', 200);
    });
    final tools = hostApiToolsFromSwagger(
      document: _swagger(),
      productConfig: _product(),
      client: client,
      bridge: _Bridge(),
    );
    final delete = tools.singleWhere(
      (tool) => tool.name == 'hostapi.ain.delete_keys_id',
    );
    await delete.execute(const {'id': 'a b'}, null, null);
    expect(captured.url.toString(), contains('/v1/keys/a%20b'));
    expect(captured.headers['Authorization'], 'Bearer host-jwt');
  });

  test('binds JSON bodies and query parameters', () async {
    final requests = <http.Request>[];
    final tools = hostApiToolsFromSwagger(
      document: _swagger(),
      productConfig: _product(),
      client: MockClient((request) async {
        requests.add(request);
        return http.Response('{}', 200);
      }),
      bridge: _Bridge(),
    );
    await tools
        .singleWhere((tool) => tool.name == 'hostapi.ain.post_keys')
        .execute(
          const {
            'body': {'name': 'test-key'},
          },
          null,
          null,
        );
    expect(requests.single.body, jsonEncode({'name': 'test-key'}));
    expect(requests.single.headers['Content-Type'], 'application/json');
    await tools
        .singleWhere((tool) => tool.name == 'hostapi.ain.list_user_items')
        .execute(const {'verbose': true}, null, null);
    expect(requests.last.url.queryParameters['verbose'], 'true');
  });

  test('renders empty and plain-text success responses', () async {
    final bodies = ['', 'plain response'];
    final tools = hostApiToolsFromSwagger(
      document: _swagger(),
      productConfig: _product(),
      client: MockClient(
        (request) async => http.Response(bodies.removeAt(0), 200),
      ),
      bridge: _Bridge(),
    );
    final balance = tools.singleWhere(
      (tool) => tool.name == 'hostapi.ain.get_balance',
    );
    final empty = await balance.execute(const {}, null, null);
    expect(
      (empty.content.single as TextContent).text,
      contains('(empty response)'),
    );
    final plain = await balance.execute(const {}, null, null);
    expect(
      (plain.content.single as TextContent).text,
      contains('plain response'),
    );
  });

  test('HTTP errors are typed and redact response secrets', () async {
    final tools = hostApiToolsFromSwagger(
      document: _swagger(),
      productConfig: _product(),
      client: MockClient(
        (request) async =>
            http.Response('{"error":"denied","token":"secret"}', 403),
      ),
      bridge: _Bridge(),
    );
    final balance = tools.singleWhere(
      (tool) => tool.name == 'hostapi.ain.get_balance',
    );
    await expectLater(
      balance.execute(const {}, null, null),
      throwsA(
        isA<StateError>()
            .having((error) => error.message, 'message', contains('HTTP 403'))
            .having(
              (error) => error.message,
              'redacted',
              contains('<redacted>'),
            )
            .having(
              (error) => error.message,
              'secret',
              isNot(contains('secret')),
            ),
      ),
    );
  });

  test('executor refuses unresolved path placeholders', () async {
    final executor = HostApiToolExecutor(
      productConfig: _product(),
      client: MockClient((request) async => http.Response('{}', 200)),
      bridge: _Bridge(),
    );
    const operation = HostApiOperation(
      name: 'hostapi.ain.delete_keys_id',
      method: 'DELETE',
      path: '/v1/keys/{id}',
      description: 'delete',
      parameters: {'type': 'object'},
    );
    await expectLater(
      executor.execute(operation, const {}, null),
      throwsArgumentError,
    );
  });
}
