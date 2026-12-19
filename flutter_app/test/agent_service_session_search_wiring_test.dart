import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

const _model = Model(
  id: 'text-only-main',
  name: 'text-only-main',
  api: 'openai-completions',
  provider: 'openai-completions',
  baseUrl: 'https://example.test/v1',
  input: ['text'],
  contextWindow: 100000,
  maxTokens: 4096,
);

AgentConfig _config() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'text-only-main',
  baseUrl: 'https://example.test/v1',
  apiKey: 'test-key',
);

String _text(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((b) => b.text).join('\n');

AssistantMessage _assistant(ToolCall call) => AssistantMessage(
  content: [call],
  api: 'test-api',
  provider: 'test-provider',
  model: 'test-model',
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

Future<String> _redactedToolText(
  AgentService service,
  ToolCall call,
  ToolExecutionResult result,
) async {
  final after = await service.agent.afterToolCall?.call(
    AfterToolCallContext(
      assistantMessage: _assistant(call),
      toolCall: call,
      result: result,
      isError: false,
      context: const Context(messages: []),
    ),
    null,
  );
  return (after?.content ?? result.content)
      .whereType<TextContent>()
      .map((b) => b.text)
      .join('\n');
}

Future<ToolExecutionResult> _search(
  AgentService service,
  Map<String, dynamic> arguments,
) => service.agent.toolExecutor(
  ToolCall(id: 'search', name: 'session_search', arguments: arguments),
  null,
  null,
);

Future<SessionMetadata> _seedA(JsonlSessionRepo repo) async {
  final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
  final hiddenId = await session.appendMessage(
    UserMessage.text('archive-alpha: session-search-secret must stay masked'),
  );
  final checkpointTail = await session.appendMessage(
    UserMessage.text('checkpointed decision: keep the archive bounded'),
  );
  await session.appendCompactCheckpoint(
    firstRecordId: hiddenId,
    lastRecordId: checkpointTail,
    text: 'compacted earlier decision',
    coversRecordIds: [hiddenId, checkpointTail],
    flattenedRecordIds: const [],
  );
  await session.appendHiddenRange(recordIds: [hiddenId]);
  return session.getMetadata();
}

Future<SessionMetadata> _seedB(JsonlSessionRepo repo) async {
  final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
  await session.appendMessage(UserMessage.text('archive-beta: second session'));
  for (var i = 0; i < 3; i++) {
    await session.appendMessage(UserMessage.text('capped marker $i'));
  }
  return session.getMetadata();
}

void main() {
  test(
    'session_search executes over the live archive after session switches',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final seedRepo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final a = await _seedA(seedRepo);
      final b = await _seedB(seedRepo);
      final service = await AgentService.create(
        config: _config(),
        env: env,
        sessionsRoot: '/sessions',
        watchExternalSessions: false,
        parseExecutor: null,
      );
      addTearDown(service.dispose);

      expect(
        service.agent.state.tools.map((tool) => tool.name),
        contains('session_search'),
      );
      final noSession = await _search(service, const {
        'query': 'archive-alpha',
      });
      expect(_text(noSession), contains('session_search unavailable'));
      expect(_text(noSession), contains('nothing was searched'));
      expect(
        await seedRepo.list(),
        hasLength(2),
        reason: 'search creates no file',
      );

      await service.loadSession(a);
      final map = await _search(service, const {'mode': 'map'});
      expect(_text(map), contains('hidden: 1 hidden_range record(s)'));
      service.registerRedactionSecret(
        'TEST_SESSION_KEY',
        'session-search-secret',
      );
      final hidden = await _search(service, const {
        'query': 'archive-alpha',
        'scope': 'tree',
      });
      expect(_text(hidden), contains('archive-alpha'));
      expect(_text(hidden), contains('1 hit(s)'));
      final redacted = await _redactedToolText(
        service,
        const ToolCall(
          id: 'search',
          name: 'session_search',
          arguments: {'query': 'archive-alpha', 'scope': 'tree'},
        ),
        hidden,
      );
      expect(redacted, isNot(contains('session-search-secret')));

      await service.loadSession(b);
      final oldSession = await _search(service, const {
        'query': 'archive-alpha',
        'scope': 'tree',
      });
      expect(_text(oldSession), contains('no records match'));
      final current = await _search(service, const {'query': 'archive-beta'});
      expect(_text(current), contains('archive-beta'));

      final firstPage = await _search(service, const {
        'query': 'capped marker',
        'maxHits': 1,
      });
      expect(_text(firstPage), contains('1 hit(s)'));
      expect(_text(firstPage), contains('capped marker 0'));
      final continuation = RegExp(
        r'"continuation": (\d+)',
      ).firstMatch(_text(firstPage))?.group(1);
      expect(continuation, isNotNull);
      final secondPage = await _search(service, {
        'query': 'capped marker',
        'maxHits': 1,
        'continuation': int.parse(continuation!),
      });
      expect(_text(secondPage), contains('capped marker 1'));
      expect(_text(secondPage), isNot(contains('capped marker 0')));
    },
  );

  test(
    'the callback searches a non-ranged web-style filesystem fallback',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final seedRepo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final a = await _seedA(seedRepo);
      final fallbackRepo = JsonlSessionRepo(
        fs: _NonRangedFs(env),
        sessionsRoot: '/sessions',
      );
      final service = AgentService(
        agent: Agent(
          model: _model,
          toolRegistry: ToolRegistry(const []),
          streamFunction: (model, context, {cancelToken}) =>
              throw UnsupportedError('not used'),
        ),
        env: env,
        repo: fallbackRepo,
        sessionsRoot: '/sessions',
        watchExternalSessions: false,
      );
      addTearDown(service.dispose);
      await service.loadSession(a);

      final outcome = await service.searchSessionArchive(
        SessionSearchQuery.fromArgs(const {
          'query': 'archive-alpha',
          'scope': 'tree',
        }),
      );
      expect(outcome.unavailableReason, isEmpty);
      expect(outcome.hits, hasLength(1));
      expect(outcome.hits.single.preview, contains('archive-alpha'));
    },
  );
}

/// A browser-shaped file surface: plain whole-file reads, deliberately no
/// [RangedReadFileSystem], forces session_search's bounded fallback scanner.
final class _NonRangedFs implements FileSystem {
  _NonRangedFs(this._inner);

  final FileSystem _inner;

  @override
  String get cwd => _inner.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _inner.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _inner.joinPath(parts);

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _inner.readTextFile(path);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _inner.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _inner.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(String path, Uint8List b) =>
      _inner.writeBinaryFile(path, b);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _inner.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _inner.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _inner.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _inner.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _inner.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _inner.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _inner.remove(path, recursive: recursive, force: force);
}
