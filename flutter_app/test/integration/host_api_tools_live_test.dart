@Tags(['integration', 'network'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:fa/services/host_api_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'live AIIN Swagger stays parseable with the core tool surface',
    () async {
      final uri = Uri.parse('https://api.aiin.by/billing/swagger/doc.json');
      final client = HttpClient();
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 20));
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      expect(response.statusCode, 200);
      final body = await response.transform(utf8.decoder).join();
      client.close();
      final profile = FaProductConfig.fromJson({
        'productId': 'ain',
        'displayName': 'AIIN Agent',
        'apiEndpoint': 'https://api.aiin.by/v1',
        'featureFlags': <String>[],
        'hostConnection': {
          'name': 'AIIN',
          'baseUrl': 'https://api.aiin.by/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'session'},
          'defaultModel': 'ain/aiin_flash',
          'tools': {
            'namespace': 'ain',
            'swaggerUrl': uri.toString(),
            'excludePaths': [
              '/v1/chat/completions',
              '/v1/completions',
              '/v1/messages',
              '/v1/embeddings',
              '/v1/images/generations',
              '/v1/video/generations',
              '/v1/video/generations/{jobId}',
              '/v1/video/generations/{jobId}/content',
              '/v1/media',
              '/v1/media/{id}',
              '/v1/payments/webpay/notify',
              '/v1/payments/webpay/form/{order}',
              '/v1/purchase',
            ],
          },
        },
      });
      final operations = parseHostApiOperations(
        document: jsonDecode(body) as Map<String, Object?>,
        connection: profile.hostConnection!,
      );
      final names = operations.map((operation) => operation.name).toSet();
      expect(
        names,
        containsAll([
          'hostapi.ain.get_balance',
          'hostapi.ain.get_keys',
          'hostapi.ain.post_keys',
          'hostapi.ain.get_payments',
          'hostapi.ain.get_transactions',
          'hostapi.ain.get_models',
        ]),
      );
      expect(names, isNot(contains('hostapi.ain.post_chat_completions')));
      expect(names, isNot(contains('hostapi.ain.post_payments_webpay_notify')));
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
