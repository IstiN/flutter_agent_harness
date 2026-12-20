// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Per-model `llms.txt` documentation lookup (issue #347): a read-tier tool
/// that fetches the public markdown API documentation for a media model so
/// the LLM sees the real request fields, enums and examples before passing
/// provider-specific `parameters` to generate_image / generate_video /
/// speak. Works with the AIIN proxy (`{root}/models/{alias}/llms.txt`) and
/// with direct OpenRouter endpoints (`https://openrouter.ai/{model}/llms.txt`).
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../agent/agent_loop.dart' show ToolExecutionResult;
import '../agent/agent_tool.dart';
import '../approval/approval.dart';

/// Tool name for the per-model llms.txt documentation reader.
const modelDocsToolName = 'model_docs';

/// Media slots the tool can resolve a default model/base URL for.
enum ModelDocsCategory {
  /// Video generation slot (`videoGeneration`).
  video('video'),

  /// Image generation slot (`imageGeneration`).
  image('image'),

  /// Text-to-speech slot (`audioTts`).
  speech('speech'),

  /// Music generation slot (`musicGeneration`).
  music('music');

  const ModelDocsCategory(this.wireName);

  /// Stable name used in the tool argument enum.
  final String wireName;

  /// Parses the tool argument, defaulting to [video].
  static ModelDocsCategory parse(String? raw) {
    final value = (raw ?? '').trim().toLowerCase();
    return ModelDocsCategory.values.firstWhere(
      (category) => category.wireName == value,
      orElse: () => ModelDocsCategory.video,
    );
  }
}

/// Resolved endpoint target for an llms.txt fetch.
final class ModelDocsTarget {
  /// Creates a target. [apiKey] is optional — the docs endpoints are public.
  const ModelDocsTarget({
    required this.baseUrl,
    required this.modelId,
    this.apiKey = '',
  });

  /// Configured endpoint base URL (e.g. `https://api.aiin.by/v1`).
  final String baseUrl;

  /// Model id or alias whose docs are requested.
  final String modelId;

  /// Bearer token sent when present (harmless on public docs endpoints).
  final String apiKey;
}

/// Resolves a target for [category]; null when the slot is not configured.
typedef ModelDocsTargetResolver =
    Future<ModelDocsTarget?> Function(
      ModelDocsCategory category,
      String? modelOverride,
    );

/// Candidate public llms.txt URLs for [baseUrl] and [modelId], in preference
/// order. AIIN serves `/models/{alias}/llms.txt` (and the `/v1` twin);
/// OpenRouter serves it at the site root `/{model}/llms.txt`.
List<Uri> mediaModelDocsUrls(String baseUrl, String modelId) {
  final model = modelId.trim().replaceAll(RegExp(r'^/+|/+$'), '');
  if (model.isEmpty) return const [];
  var root = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  if (root.endsWith('/v1')) {
    root = root.substring(0, root.length - 3);
  }
  final urls = <Uri>[];
  void add(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri != null && !urls.contains(uri)) urls.add(uri);
  }

  final host = Uri.tryParse(root)?.host ?? '';
  if (host.contains('openrouter.ai')) {
    add('https://openrouter.ai/$model/llms.txt');
  }
  if (root.isNotEmpty) {
    add('$root/models/$model/llms.txt');
    add('$root/v1/models/$model/llms.txt');
    add('$root/$model/llms.txt');
  }
  return urls;
}

/// Fetched doc text plus the URL that answered.
final class ModelDocsResult {
  /// Creates a result.
  const ModelDocsResult({required this.text, required this.url});

  /// Markdown llms.txt body.
  final String text;

  /// Winning URL.
  final Uri url;
}

/// In-memory `llms.txt` cache (TTL 30 minutes) shared by tool calls so a
/// session does not refetch docs on every generation.
final class ModelDocsCache {
  /// Creates a cache; [ttl] and [now] are injectable for tests.
  ModelDocsCache({
    this.ttl = const Duration(minutes: 30),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// How long a fetched document stays fresh.
  final Duration ttl;
  final DateTime Function() _now;
  final Map<String, ({ModelDocsResult result, DateTime at})> _entries = {};

  /// Returns a cached document when fresh.
  ModelDocsResult? peek(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (_now().difference(entry.at) > ttl) {
      _entries.remove(key);
      return null;
    }
    return entry.result;
  }

  /// Stores [result] under [key].
  void put(String key, ModelDocsResult result) {
    _entries[key] = (result: result, at: _now());
  }

  /// Clears the cache.
  void clear() => _entries.clear();
}

/// Fetches per-model llms.txt docs with a small in-memory cache and
/// deterministic candidate-URL fallback.
final class ModelDocsFetcher {
  /// Creates a fetcher; [client] is injectable for tests.
  ModelDocsFetcher({http.Client? client, ModelDocsCache? cache})
    : _client = client ?? http.Client(),
      cache = cache ?? ModelDocsCache();

  final http.Client _client;

  /// The cache backing this fetcher.
  final ModelDocsCache cache;

  /// Fetches docs for [target]; returns null when every candidate URL misses
  /// or fails (unsupported model / docs unavailable — a no-op for the tools).
  Future<ModelDocsResult?> fetch(ModelDocsTarget target) async {
    final urls = mediaModelDocsUrls(target.baseUrl, target.modelId);
    if (urls.isEmpty) return null;
    final key = '${target.baseUrl.trim()}|${target.modelId.trim()}';
    final cached = cache.peek(key);
    if (cached != null) return cached;
    for (final url in urls) {
      final result = await _tryGet(url, target.apiKey);
      if (result != null) {
        cache.put(key, result);
        return result;
      }
    }
    return null;
  }

  Future<ModelDocsResult?> _tryGet(Uri url, String apiKey) async {
    try {
      final headers = <String, String>{
        'accept': 'text/plain, text/markdown, */*',
        if (apiKey.trim().isNotEmpty)
          'authorization': 'Bearer ${apiKey.trim()}',
      };
      final response = await _client
          .get(url, headers: headers)
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      final text = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (text.trim().isEmpty) return null;
      return ModelDocsResult(
        text: text.length > 24000 ? '${text.substring(0, 24000)}…' : text,
        url: url,
      );
    } on Object {
      return null;
    }
  }
}

/// Builds the `model_docs` [AgentTool] bound to [resolve].
AgentTool modelDocsTool({
  required ModelDocsTargetResolver resolve,
  http.Client? httpClient,
  ModelDocsFetcher? fetcher,
}) {
  final docsFetcher = fetcher ?? ModelDocsFetcher(client: httpClient);
  return AgentTool(
    name: modelDocsToolName,
    label: modelDocsToolName,
    tier: ApprovalTier.read,
    description:
        'Fetch a model\'s llms.txt API documentation — supported request '
        'fields, allowed enum values, pricing and curl examples — before '
        'calling generate_video / generate_image / speak with custom '
        '`parameters`. Example: for Seedance call model_docs(model: '
        '"bytedance/seedance-2.0-mini", category: "video") to learn '
        'duration, resolution, aspect_ratio, frame_images, generate_audio, '
        'input_references and seed values. Works for AIIN aliases '
        '(https://api.aiin.by/models/{alias}/llms.txt) and direct '
        'OpenRouter models (https://openrouter.ai/{model}/llms.txt); an '
        'unsupported model simply returns a short no-docs note.',
    parameters: const {
      'type': 'object',
      'properties': {
        'category': {
          'type': 'string',
          'enum': ['video', 'image', 'speech', 'music'],
          'description':
              'Media slot used to resolve the endpoint and default model '
              '(default: video)',
        },
        'model': {
          'type': 'string',
          'description':
              'Optional model id/alias override (e.g. '
              '"bytedance/seedance-2.0-mini"); default: the configured slot '
              'model',
        },
      },
    },
    execute: (arguments, cancelToken, onUpdate) async {
      cancelToken?.throwIfCancelled();
      final category = ModelDocsCategory.parse(
        arguments['category']?.toString(),
      );
      final override = arguments['model']?.toString();
      final target = await resolve(category, override);
      cancelToken?.throwIfCancelled();
      if (target == null) {
        return ToolExecutionResult.text(
          'No endpoint configured for the ${category.wireName} slot, so '
          'there is no model or base URL to fetch llms.txt for.',
        );
      }
      final result = await docsFetcher.fetch(target);
      cancelToken?.throwIfCancelled();
      if (result == null) {
        final tried = mediaModelDocsUrls(
          target.baseUrl,
          target.modelId,
        ).map((uri) => uri.toString()).join(', ');
        return ToolExecutionResult.text(
          'No llms.txt documentation found for model "${target.modelId}" '
          '(tried: $tried). The model may be unsupported or the docs '
          'endpoint was unavailable.',
        );
      }
      return ToolExecutionResult.text(
        'llms.txt for ${target.modelId} (${result.url}):\n\n${result.text}',
      );
    },
  );
}
