// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Injectable host-Swagger bootstrap: a 15-minute positive document cache,
/// no negative caching, and an idempotent registration callback for every
/// AgentService clone. Kept AgentService-free so its network/lifecycle
/// branches have direct unit coverage.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fa/services/host_api_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

typedef HostApiRegister = void Function(List<AgentTool> tools);
typedef HostApiLog = void Function(String message);

final class HostApiBootstrap {
  HostApiBootstrap({http.Client? client, DateTime Function()? now})
    : _client = client ?? http.Client(),
      _now = now ?? DateTime.now;

  final http.Client _client;
  final DateTime Function() _now;
  final _cache =
      <Uri, ({DateTime fetchedAt, Future<Map<Object?, Object?>> document})>{};
  static const _ttl = Duration(minutes: 15);

  /// Installs the declared family unless it is absent, empty or disposed.
  /// Errors are contained and logged without URL/body/credential details.
  Future<void> install(
    FaProductConfig product, {
    required HostApiRegister register,
    required bool Function() disposed,
    required HostApiLog log,
  }) async {
    final config = product.hostConnection?.tools;
    if (config == null) return;
    try {
      final document = await swaggerDocument(config);
      if (disposed()) return;
      final tools = hostApiToolsFromSwagger(
        document: document,
        productConfig: product,
        client: _client,
      );
      if (tools.isEmpty || disposed()) return;
      register(tools);
      log('${config.namespace}: ${tools.length} Swagger tools installed');
    } on Object catch (error) {
      log(
        '${config.namespace}: Swagger tools unavailable '
        '(${error.runtimeType})',
      );
    }
  }

  /// Returns a shared fresh document. Failed fetches are evicted immediately
  /// so the next clone can retry instead of inheriting a 15-minute outage.
  Future<Map<Object?, Object?>> swaggerDocument(HostToolsConfig config) async {
    var entry = _cache[config.swaggerUrl];
    if (entry == null || _now().difference(entry.fetchedAt) >= _ttl) {
      entry = (fetchedAt: _now(), document: _fetchSwagger(config.swaggerUrl));
      _cache[config.swaggerUrl] = entry;
    }
    try {
      return await entry.document;
    } on Object {
      if (identical(_cache[config.swaggerUrl], entry)) {
        _cache.remove(config.swaggerUrl);
      }
      rethrow;
    }
  }

  Future<Map<Object?, Object?>> _fetchSwagger(Uri uri) async {
    final response = await _client
        .get(uri, headers: const {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw StateError('Swagger HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) throw const FormatException('Swagger object');
    return decoded;
  }
}
