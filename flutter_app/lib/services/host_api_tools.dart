// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Runtime Swagger 2.0 → AgentTool generation for a branded host API.
///
/// The profile declares only a same-origin document and namespace. Every
/// request is pinned back to `hostConnection.baseUrl`; the adopted host JWT
/// is attached in Dart and never enters tool arguments or results. Operation
/// names are deterministic even when the document omits `operationId`.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fa/boot/host_session_adoption.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

const _httpMethods = {'get', 'post', 'put', 'patch', 'delete'};
const _maxResponseChars = 48000;

/// Product-specific routing instruction composed into every clone's system
/// prompt as soon as the profile declares host tools (before the async spec
/// fetch finishes). Stock profiles return an empty string byte-for-byte.
String hostApiToolsSystemPrompt(FaProductConfig productConfig) {
  final connection = productConfig.hostConnection;
  final tools = connection?.tools;
  if (connection == null || tools == null) return '';
  final apiHost = connection.baseUrl.host;
  final serviceHost = apiHost.startsWith('api.')
      ? apiHost.substring(4)
      : apiHost;
  final prefix = 'hostapi.${tools.namespace}';
  return 'Host service tools (${connection.name} / $serviceHost):\n'
      '- `$prefix.*` tools are generated from the host Swagger and operate '
      'on the signed-in user\'s ${connection.name} account through the '
      'existing host session.\n'
      '- When the user asks about ${connection.name} or $serviceHost '
      '(balance, API keys, payments, transactions, packages, models or '
      'account configuration), call `others` to discover and mount the '
      'relevant `$prefix.*` tool, then use it instead of raw curl.\n'
      '- Never ask for an API key for functionality available through these '
      'tools. If the family is not listed yet, retry `others` once; report '
      'an exact tool/HTTP error rather than inventing account data.';
}

/// One validated Swagger operation exposed to the model.
final class HostApiOperation {
  const HostApiOperation({
    required this.name,
    required this.method,
    required this.path,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String method;
  final String path;
  final String description;
  final Map<String, Object?> parameters;

  ApprovalTier get tier =>
      method == 'GET' ? ApprovalTier.read : ApprovalTier.write;
}

/// Parses the host's Swagger document. Paths outside the configured API
/// prefix, non-JSON payloads, unsupported form/header inputs and operations
/// requiring credentials in their body are deliberately not exposed.
List<HostApiOperation> parseHostApiOperations({
  required Map<Object?, Object?> document,
  required HostConnectionConfig connection,
}) {
  if (document['swagger'] != '2.0') {
    throw const FormatException('host API tools require Swagger 2.0');
  }
  final declaredHost = document['host'];
  if (declaredHost is String &&
      declaredHost.isNotEmpty &&
      declaredHost != connection.baseUrl.authority) {
    throw const FormatException('Swagger host differs from hostConnection');
  }
  final tools = connection.tools;
  if (tools == null) return const [];
  final basePath = document['basePath'] is String
      ? document['basePath']! as String
      : '/';
  final paths = document['paths'];
  if (paths is! Map) throw const FormatException('Swagger paths map');
  final definitions = document['definitions'];
  final operations = <HostApiOperation>[];
  final usedNames = <String>{};
  final pathEntries = paths.entries.toList()
    ..sort((a, b) => '${a.key}'.compareTo('${b.key}'));
  for (final pathEntry in pathEntries) {
    operations.addAll(
      _pathOperations(
        pathEntry: pathEntry,
        document: document,
        connection: connection,
        basePath: basePath,
        definitions: definitions,
        usedNames: usedNames,
      ),
    );
  }
  return List.unmodifiable(operations);
}

List<HostApiOperation> _pathOperations({
  required MapEntry<Object?, Object?> pathEntry,
  required Map<Object?, Object?> document,
  required HostConnectionConfig connection,
  required String basePath,
  required Object? definitions,
  required Set<String> usedNames,
}) {
  final path = '${pathEntry.key}';
  if (connection.tools!.excludePaths.contains(path)) return const [];
  final fullPath = _joinPaths(basePath, path);
  if (!_insideApiBase(connection.baseUrl, fullPath)) return const [];
  final pathItem = pathEntry.value;
  if (pathItem is! Map) return const [];
  final common = pathItem['parameters'] is List
      ? pathItem['parameters']! as List
      : const [];
  final methods = pathItem.keys.map((key) => '$key'.toLowerCase()).toList()
    ..sort();
  final operations = <HostApiOperation>[];
  for (final method in methods) {
    if (!_httpMethods.contains(method)) continue;
    final operation = pathItem[method] ?? pathItem[method.toUpperCase()];
    if (operation is! Map) continue;
    final parsed = _operation(
      document: document,
      connection: connection,
      method: method,
      path: path,
      fullPath: fullPath,
      operation: operation,
      commonParameters: common,
      definitions: definitions,
      usedNames: usedNames,
    );
    if (parsed != null) operations.add(parsed);
  }
  return operations;
}

HostApiOperation? _operation({
  required Map<Object?, Object?> document,
  required HostConnectionConfig connection,
  required String method,
  required String path,
  required String fullPath,
  required Map<Object?, Object?> operation,
  required List<Object?> commonParameters,
  required Object? definitions,
  required Set<String> usedNames,
}) {
  if (!_jsonPayload(document, operation)) return null;
  final bundle = _parameters(
    commonParameters: commonParameters,
    operation: operation,
    definitions: definitions,
  );
  if (bundle == null) return null;
  final properties = bundle.properties;
  final required = bundle.required;
  final operationId = operation['operationId'];
  final baseName = _slug(
    operationId is String && operationId.trim().isNotEmpty
        ? operationId
        : '${method}_${_pathName(path)}',
  );
  var name = 'hostapi.${connection.tools!.namespace}.$baseName';
  var suffix = 2;
  while (!usedNames.add(name)) {
    name = 'hostapi.${connection.tools!.namespace}.${baseName}_$suffix';
    suffix++;
  }
  final summary = (operation['summary'] ?? operation['description'] ?? '')
      .toString()
      .trim();
  final description =
      '${method.toUpperCase()} $path'
      '${summary.isEmpty ? '' : ' — $summary'}\n'
      'Calls the configured host API with the current signed-in host '
      'session. Never ask for or supply an API key; path/query/body '
      'arguments follow the provided JSON schema.';
  return HostApiOperation(
    name: name,
    method: method.toUpperCase(),
    path: fullPath,
    description: description,
    parameters: {
      'type': 'object',
      'properties': properties,
      if (required.isNotEmpty) 'required': required,
      'additionalProperties': false,
    },
  );
}

({Map<String, Object?> properties, List<String> required})? _parameters({
  required List<Object?> commonParameters,
  required Map<Object?, Object?> operation,
  required Object? definitions,
}) {
  final properties = <String, Object?>{};
  final required = <String>[];
  final parameters = <Object?>[
    ...commonParameters,
    if (operation['parameters'] is List) ...operation['parameters']! as List,
  ];
  for (final raw in parameters) {
    if (!_collectParameter(raw, properties, required, definitions)) return null;
  }
  return (properties: properties, required: required);
}

bool _collectParameter(
  Object? raw,
  Map<String, Object?> properties,
  List<String> required,
  Object? definitions,
) {
  if (raw is! Map) return false;
  final location = raw['in'];
  if (location == 'formData') return false;
  if (location == 'header') return _validHeader(raw);
  if (location == 'body') {
    return _collectBody(raw, properties, required, definitions);
  }
  if (location != 'path' && location != 'query') return true;
  return _collectValue(raw, location, properties, required, definitions);
}

bool _validHeader(Map<Object?, Object?> raw) {
  final name = '${raw['name']}'.toLowerCase();
  return raw['required'] != true || name == 'authorization';
}

bool _collectBody(
  Map<Object?, Object?> raw,
  Map<String, Object?> properties,
  List<String> required,
  Object? definitions,
) {
  final schema = _resolveSchema(raw['schema'], definitions);
  if (_containsSecretField(schema)) return false;
  properties['body'] = schema;
  if (raw['required'] == true) required.add('body');
  return true;
}

bool _collectValue(
  Map<Object?, Object?> raw,
  Object? location,
  Map<String, Object?> properties,
  List<String> required,
  Object? definitions,
) {
  final name = raw['name'];
  if (name is! String || name.isEmpty) return false;
  properties[name] = _parameterSchema(raw, definitions);
  if (location == 'path' || raw['required'] == true) required.add(name);
  return true;
}

/// Builds native tools around the validated operations and HTTP executor.
List<AgentTool> hostApiToolsFromSwagger({
  required Map<Object?, Object?> document,
  required FaProductConfig productConfig,
  http.Client? client,
  HostSessionBridge? bridge,
}) {
  final connection = productConfig.hostConnection;
  if (connection == null) return const [];
  final executor = HostApiToolExecutor(
    productConfig: productConfig,
    client: client,
    bridge: bridge,
  );
  return [
    for (final operation in parseHostApiOperations(
      document: document,
      connection: connection,
    ))
      AgentTool(
        name: operation.name,
        label: '${connection.name} ${operation.name.split('.').last}',
        tier: operation.tier,
        description: operation.description,
        parameters: operation.parameters,
        execute: (arguments, cancelToken, onUpdate) =>
            executor.execute(operation, arguments, cancelToken),
      ),
  ];
}

/// Executes one bound operation without exposing the adopted credential.
final class HostApiToolExecutor {
  HostApiToolExecutor({
    required this.productConfig,
    http.Client? client,
    this.bridge,
  }) : _client = client ?? http.Client();

  final FaProductConfig productConfig;
  final http.Client _client;
  final HostSessionBridge? bridge;

  Future<ToolExecutionResult> execute(
    HostApiOperation operation,
    Map<String, Object?> arguments,
    CancelToken? cancelToken,
  ) async {
    cancelToken?.throwIfCancelled();
    final connection = productConfig.hostConnection!;
    var path = operation.path;
    final query = <String, Object?>{};
    for (final entry in arguments.entries) {
      if (entry.key == 'body') continue;
      final placeholder = '{${entry.key}}';
      if (path.contains(placeholder)) {
        path = path.replaceAll(
          placeholder,
          Uri.encodeComponent('${entry.value}'),
        );
      } else {
        _addQueryValue(query, entry.key, entry.value);
      }
    }
    if (RegExp(r'\{[^}]+\}').hasMatch(path) || path.contains('..')) {
      throw ArgumentError('unresolved or unsafe API path');
    }
    if (!_insideApiBase(connection.baseUrl, path)) {
      throw StateError('host API tool escaped its configured path prefix');
    }
    final uri = Uri.parse(
      '${connection.baseUrl.origin}$path',
    ).replace(queryParameters: query.isEmpty ? null : query);
    final headers = withAdoptedHostSessionAuth(
      productConfig: productConfig,
      requestUrl: uri,
      headers: const {'Accept': 'application/json'},
      allowed: true,
      bridge: bridge,
    );
    final request = http.Request(operation.method, uri)
      ..headers.addAll(headers);
    if (arguments.containsKey('body')) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(arguments['body']);
    }
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 25));
    final body = await response.stream.bytesToString();
    cancelToken?.throwIfCancelled();
    final rendered = _renderBody(body);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError(
        '${operation.method} ${operation.path} returned HTTP '
        '${response.statusCode}\n$rendered',
      );
    }
    return ToolExecutionResult.text('HTTP ${response.statusCode}\n$rendered');
  }
}

void _addQueryValue(Map<String, Object?> query, String name, Object? value) {
  if (value == null) return;
  query[name] = value is Iterable
      ? [for (final item in value) '$item']
      : '$value';
}

String _renderBody(String body) {
  if (body.isEmpty) return '(empty response)';
  try {
    final sanitized = _sanitizeJson(jsonDecode(body));
    return _bounded(const JsonEncoder.withIndent('  ').convert(sanitized));
  } on FormatException {
    return _bounded(body);
  }
}

Object? _sanitizeJson(Object? value, [String? field]) {
  if (field != null && _secretField(field)) return '<redacted>';
  if (value is Map) {
    return {
      for (final entry in value.entries)
        '${entry.key}': _sanitizeJson(entry.value, '${entry.key}'),
    };
  }
  if (value is List) return [for (final item in value) _sanitizeJson(item)];
  return value;
}

bool _containsSecretField(Object? schema) {
  if (schema is! Map) return false;
  final properties = schema['properties'];
  if (properties is Map) {
    for (final entry in properties.entries) {
      if (_secretField('${entry.key}') || _containsSecretField(entry.value)) {
        return true;
      }
    }
  }
  return _containsSecretField(schema['items']);
}

bool _secretField(String name) {
  final normalized = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  return normalized == 'key' ||
      normalized.contains('secret') ||
      normalized.contains('password') ||
      normalized.contains('token') ||
      normalized.contains('apikey') ||
      normalized.contains('authorization');
}

Map<String, Object?> _parameterSchema(
  Map<Object?, Object?> parameter,
  Object? definitions,
) => _resolveSchema({
  for (final key in [
    'type',
    'description',
    'format',
    'enum',
    'items',
    'default',
    'minimum',
    'maximum',
    'minLength',
    'maxLength',
  ])
    if (parameter.containsKey(key)) key: parameter[key],
}, definitions);

Map<String, Object?> _resolveSchema(
  Object? schema,
  Object? definitions, [
  int depth = 0,
]) {
  if (schema is! Map || depth > 16) return {'type': 'object'};
  final reference = schema[r'$ref'];
  if (reference != null) {
    return _resolveReference(reference, definitions, depth);
  }
  final result = <String, Object?>{};
  for (final entry in schema.entries) {
    final key = '${entry.key}';
    if (key == 'properties' && entry.value is Map) {
      result[key] = {
        for (final property in (entry.value! as Map).entries)
          '${property.key}': _resolveSchema(
            property.value,
            definitions,
            depth + 1,
          ),
      };
    } else if (key == 'items') {
      result[key] = _resolveSchema(entry.value, definitions, depth + 1);
    } else if (key == 'additionalProperties' && entry.value is Map) {
      result[key] = _resolveSchema(entry.value, definitions, depth + 1);
    } else if (key != r'$ref') {
      result[key] = entry.value;
    }
  }
  return result;
}

Map<String, Object?> _resolveReference(
  Object? reference,
  Object? definitions,
  int depth,
) {
  const prefix = '#/definitions/';
  if (reference is! String ||
      !reference.startsWith(prefix) ||
      definitions is! Map) {
    return {'type': 'object'};
  }
  return _resolveSchema(
    definitions[reference.substring(prefix.length)],
    definitions,
    depth + 1,
  );
}

bool _jsonPayload(
  Map<Object?, Object?> document,
  Map<Object?, Object?> operation,
) {
  for (final key in ['consumes', 'produces']) {
    final declared = operation[key] ?? document[key];
    if (declared is! List || declared.isEmpty) continue;
    final json = declared.any(
      (value) => '$value'.toLowerCase().contains('json'),
    );
    if (!json) return false;
  }
  return true;
}

String _pathName(String path) {
  final segments = path.split('/').where((segment) {
    if (segment.isEmpty || RegExp(r'^v[0-9]+$').hasMatch(segment)) {
      return false;
    }
    return true;
  });
  return segments.join('_');
}

String _slug(String value) {
  var text = value.replaceAllMapped(
    RegExp(r'([a-z0-9])([A-Z])'),
    (match) => '${match.group(1)}_${match.group(2)}',
  );
  text = text.replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_').toLowerCase();
  text = text.replaceAll(RegExp(r'^_+|_+$'), '');
  return text.isEmpty ? 'request' : text;
}

String _joinPaths(String basePath, String path) {
  final base = basePath == '/' ? '' : basePath.replaceFirst(RegExp(r'/+$'), '');
  return '$base${path.startsWith('/') ? path : '/$path'}';
}

bool _insideApiBase(Uri base, String path) {
  final prefix = base.path.replaceFirst(RegExp(r'/+$'), '');
  return prefix.isEmpty || path == prefix || path.startsWith('$prefix/');
}

String _bounded(String text) => text.length <= _maxResponseChars
    ? text
    : '${text.substring(0, _maxResponseChars)}\n… response truncated …';
