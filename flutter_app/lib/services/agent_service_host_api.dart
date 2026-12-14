// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Late installation of the product's Swagger-generated host API family.
/// Every AgentService clone installs the same parsed document into its own
/// registry; the shared short-lived cache prevents a session-opening storm
/// from downloading the same Swagger once per clone.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/host_api_tools.dart';
import 'package:fa/services/product_config_loader.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

final _installs = Expando<Future<void>>();
final _http = http.Client();
final _specCache =
    <Uri, ({DateTime fetchedAt, Future<Map<Object?, Object?>> document})>{};
const _specTtl = Duration(minutes: 15);

extension AgentServiceHostApi on AgentService {
  /// Starts the best-effort install. Stock profiles return synchronously and
  /// perform no network I/O. The availability gate owns enablement after the
  /// late family arrives, including a persisted `ain: false` user toggle.
  void startHostApiTools() {
    final connection = loadInjectedProductConfig().hostConnection;
    if (connection?.tools == null || disposed) return;
    if (toolsAvailability.hasLateFamily(connection!.tools!.namespace)) return;
    _installs[this] ??= _installHostApiTools();
  }

  Future<void> _installHostApiTools() async {
    final product = loadInjectedProductConfig();
    final toolsConfig = product.hostConnection?.tools;
    if (toolsConfig == null) return;
    try {
      final document = await _swaggerDocument(toolsConfig);
      if (disposed) return;
      final tools = hostApiToolsFromSwagger(
        document: document,
        productConfig: product,
        client: _http,
      );
      if (tools.isEmpty || disposed) return;
      toolsAvailability.registerLateTools(tools);
      toolsAvailability.setAbsentReasonOverride(toolsConfig.namespace, null);
      AppLog.i(
        'host-api',
        '${toolsConfig.namespace}: ${tools.length} Swagger tools installed',
      );
    } on Object catch (error) {
      // Content-free diagnostics: no URL query, credential or response body.
      AppLog.i(
        'host-api',
        '${toolsConfig.namespace}: Swagger tools unavailable '
            '(${error.runtimeType})',
      );
    }
  }
}

Future<Map<Object?, Object?>> _swaggerDocument(HostToolsConfig config) async {
  var entry = _specCache[config.swaggerUrl];
  if (entry == null || DateTime.now().difference(entry.fetchedAt) >= _specTtl) {
    entry = (
      fetchedAt: DateTime.now(),
      document: _fetchSwagger(config.swaggerUrl),
    );
    _specCache[config.swaggerUrl] = entry;
  }
  try {
    return await entry.document;
  } on Object {
    // A transient outage must not become a 15-minute negative cache.
    if (identical(_specCache[config.swaggerUrl], entry)) {
      _specCache.remove(config.swaggerUrl);
    }
    rethrow;
  }
}

Future<Map<Object?, Object?>> _fetchSwagger(Uri uri) async {
  final response = await _http
      .get(uri, headers: const {'Accept': 'application/json'})
      .timeout(const Duration(seconds: 20));
  if (response.statusCode != 200) {
    throw StateError('Swagger HTTP ${response.statusCode}');
  }
  final decoded = jsonDecode(response.body);
  if (decoded is! Map) throw const FormatException('Swagger object');
  return decoded;
}
