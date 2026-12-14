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
      'get': {'operationId': 'listUserItems'},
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
}
