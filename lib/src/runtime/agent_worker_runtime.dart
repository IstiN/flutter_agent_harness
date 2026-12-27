/// Background runtime hosting [Agent]s, sessions, pure-Dart tools and the
/// sandbox shell, and projecting every agent event into ready-to-render
/// [AgentViewModel] snapshots (Phase 3).
///
/// The same runtime runs inline (tests, fallback), in an `Isolate.spawn`
/// worker on Android, iOS, macOS, Windows and Linux, and in the compiled
/// Dart Web Worker on Web. Following the android_xcore principle, parsing
/// and formatting happen here; the host receives coalesced prepared views.
///
/// Pure Dart: no Flutter imports.
library;

import 'dart:async';

import '../agent/agent.dart';
import '../agent/agent_loop.dart';
import '../cancel_token.dart';
import '../context.dart';
import '../env/execution_env.dart';
import '../event_stream.dart';
import '../model.dart';
import '../model_roles/provider_catalog.dart'
    show providerStreamFunction;
import '../types.dart';
import 'agent_runtime_protocol.dart';
import 'agent_view_model.dart';
import 'drive_worker_runtime.dart' show DriveWorkerRuntime;
import 'runtime_protocol.dart';

/// Calls a host service from the runtime.
typedef AgentHostCallSender =
    Future<RuntimeHostResult> Function(RuntimeHostCall call);

/// Emits a runtime event to the host.
typedef AgentRuntimeEventEmitter = void Function(RuntimeEvent event);

/// Creates the provider stream function for a runtime.
typedef AgentStreamFunctionFactory =
    StreamFunction Function(Map<String, Object?> config);

/// Default model used when the config does not name one.
const Model defaultRuntimeModel = Model(
  id: 'runtime-model',
  api: 'openai-completions',
  provider: 'runtime',
  baseUrl: 'https://runtime.invalid',
  contextWindow: 128000,
  maxTokens: 4096,
);

/// Scripted / echo provider used by tests, smoke checks and as a safe
/// placeholder until a host wires a real provider into the runtime.
///
/// Config:
/// * `turns`: list of `{text, chunks?, delayMs?, tool?: {id, name, args}}`
///   replayed in order; when exhausted (or absent) the provider echoes the
///   last user message as `echo: <text>`.
/// * `chunkDelayMs`: delay between streamed chunks.
final class ScriptedRuntimeProvider {
  ScriptedRuntimeProvider(Map<String, Object?> config)
    : _turns = [
        for (final turn in (config['turns'] as List?) ?? const [])
          (turn as Map).cast<String, Object?>(),
      ],
      _chunkDelayMs = (config['chunkDelayMs'] as num?)?.toInt() ?? 0;

  final List<Map<String, Object?>> _turns;
  final int _chunkDelayMs;
  int calls = 0;

  AssistantMessage _message(
    List<ContentBlock> content, {
    StopReason stopReason = StopReason.stop,
  }) => AssistantMessage(
    content: content,
    api: defaultRuntimeModel.api,
    provider: defaultRuntimeModel.provider,
    model: defaultRuntimeModel.id,
    usage: Usage.zero,
    stopReason: stopReason,
    timestamp: DateTime.now(),
  );

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    calls++;
    final stream = AssistantMessageEventStream();
    Map<String, Object?>? turn;
    if (_turns.isNotEmpty) turn = _turns.removeAt(0);
    unawaited(_play(stream, turn, context, cancelToken));
    return stream;
  }

  Future<void> _play(
    AssistantMessageEventStream stream,
    Map<String, Object?>? turn,
    Context context,
    CancelToken? cancelToken,
  ) async {
    final tool = turn?['tool'];
    if (tool is Map) {
      final call = ToolCall(
        id: '${tool['id'] ?? 'call-$calls'}',
        name: '${tool['name'] ?? 'echo'}',
        arguments: tool['args'] is Map
            ? (tool['args']! as Map).cast<String, dynamic>()
            : <String, dynamic>{},
      );
      final partial = _message([call], stopReason: StopReason.toolUse);
      stream
        ..push(StartEvent(partial: _message(const [])))
        ..push(ToolCallStartEvent(contentIndex: 0, partial: _message(const [])))
        ..push(ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial))
        ..push(DoneEvent(reason: StopReason.toolUse, message: partial));
      stream.end();
      return;
    }
    String text;
    if (turn != null && turn['text'] is String) {
      text = turn['text']! as String;
    } else {
      var last = '';
      for (final message in context.messages.reversed) {
        if (message is UserMessage) {
          last = message.content is String
              ? message.content as String
              : '${message.content}';
          break;
        }
      }
      text = 'echo: $last';
    }
    final chunks = turn?['chunks'] is List
        ? [for (final chunk in turn!['chunks']! as List) '$chunk']
        : _split(text);
    final delay = (turn?['delayMs'] as num?)?.toInt() ?? _chunkDelayMs;
    stream.push(StartEvent(partial: _message(const [])));
    stream.push(TextStartEvent(contentIndex: 0, partial: _message(const [])));
    final buffer = StringBuffer();
    for (final chunk in chunks) {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      if (cancelToken?.isCancelled ?? false) {
        final partial = _message([
          TextContent(text: buffer.toString()),
        ], stopReason: StopReason.aborted);
        stream.push(DoneEvent(reason: StopReason.aborted, message: partial));
        stream.end();
        return;
      }
      buffer.write(chunk);
      stream.push(
        TextDeltaEvent(
          contentIndex: 0,
          delta: chunk,
          partial: _message([TextContent(text: buffer.toString())]),
        ),
      );
    }
    stream.push(
      DoneEvent(
        reason: StopReason.stop,
        message: _message([TextContent(text: buffer.toString())]),
      ),
    );
    stream.end();
  }

  static List<String> _split(String text) {
    if (text.isEmpty) return const [''];
    final chunks = <String>[];
    for (var i = 0; i < text.length; i += 4) {
      chunks.add(text.substring(i, i + 4 > text.length ? text.length : i + 4));
    }
    return chunks;
  }
}


/// Builds a [Model] from runtime config `model` map, or null.
Model? modelFromRuntimeConfig(Map<String, Object?> config) {
  final raw = config['model'];
  if (raw is! Map) return null;
  final m = raw.cast<String, Object?>();
  return Model(
    id: '${m['id'] ?? 'runtime-model'}',
    api: '${m['api'] ?? 'openai-completions'}',
    provider: '${m['provider'] ?? 'runtime'}',
    baseUrl: '${m['baseUrl'] ?? 'https://runtime.invalid'}',
    contextWindow: (m['contextWindow'] as num?)?.toInt() ?? 128000,
    maxTokens: (m['maxTokens'] as num?)?.toInt() ?? 4096,
  );
}

/// Provider stream for a runtime config. `providerKind` + `apiKey` select a
/// real HTTP provider adapter (pure Dart, runs inside the worker); otherwise
/// the scripted/echo provider is used (tests, smoke checks).
StreamFunction runtimeStreamFunctionFor(Map<String, Object?> config) {
  final kind = config['providerKind'];
  if (kind is String && kind.isNotEmpty && kind != 'scripted') {
    final key = config['apiKey'];
    return providerStreamFunction(kind, key is String ? key : '');
  }
  return scriptedRuntimeStreamFunction(config);
}

StreamFunction scriptedRuntimeStreamFunction(Map<String, Object?> config) =>
    ScriptedRuntimeProvider(config).call;

final class _RuntimeSession {
  _RuntimeSession(this.id, this.agent)
    : projector = AgentViewProjector(sessionId: id);

  final String id;
  final Agent agent;
  final AgentViewProjector projector;
}

final class _PendingInteraction {
  _PendingInteraction(this.view) : completer = Completer<Map<String, Object?>>();

  final AgentPendingInteractionView view;
  final Completer<Map<String, Object?>> completer;
}

/// Hosts agents and projects prepared view models.
final class AgentWorkerRuntime {
  AgentWorkerRuntime({
    required this._emit,
    this._callHost,
    Map<String, Object?> config = const {},
    StreamFunction? streamFunction,
    this.env,
    this.shell,
    this._drive,
    ToolExecutor? toolExecutor,
    List<Tool> tools = const [],
  }) : _config = config,
       _extraExecutor = toolExecutor,
       _extraTools = tools,
       _streamFunction =
           streamFunction ?? runtimeStreamFunctionFor(config),
       _approvalTools = {
         for (final name in (config['approvalTools'] as List?) ?? const [])
           '$name',
       },
       _pluginTools = {
         for (final name in (config['pluginTools'] as List?) ?? const [])
           '$name',
       } {
    _model = modelFromRuntimeConfig(_config) ?? defaultRuntimeModel;
    final coalesceMs = (config['coalesceMs'] as num?)?.toInt() ?? 32;
    _coalescer = AgentViewCoalescer(
      build: () => _current.projector.build(),
      emit: _emitView,
      window: Duration(milliseconds: coalesceMs.clamp(0, 1000)),
    );
    _sessions['main'] = _createSession('main');
    _currentId = 'main';
  }

  final AgentRuntimeEventEmitter _emit;
  final AgentHostCallSender? _callHost;
  final Map<String, Object?> _config;
  StreamFunction _streamFunction;
  Model _model = defaultRuntimeModel;
  final ToolExecutor? _extraExecutor;
  final List<Tool> _extraTools;
  final Set<String> _approvalTools;
  final Set<String> _pluginTools;

  /// Sandbox owned by the runtime (web `MemoryExecutionEnv`, native disk).
  final ExecutionEnv? env;

  /// Shell owned by the runtime (web `MemoryShell`, native host shell).
  final Shell? shell;

  /// Optional Drive runtime sharing this worker (unified worker, Phase 3b).
  final DriveWorkerRuntime? _drive;

  late final AgentViewCoalescer _coalescer;
  final _sessions = <String, _RuntimeSession>{};
  late String _currentId;
  final _pending = <String, _PendingInteraction>{};
  AgentDriveStatusView? _driveStatus;
  int _interactionSeq = 0;
  int _sessionSeq = 1;
  int _hostCallSeq = 0;

  _RuntimeSession get _current => _sessions[_currentId]!;

  /// Number of coalesced view emissions (diagnostics / tests).
  int get viewEmissions => _coalescer.emissions;

  _RuntimeSession _createSession(String id) {
    final agent = Agent(
      model: _model,
      systemPrompt: _config['systemPrompt'] as String? ?? '',
      streamFunction: _streamFunction,
      tools: [
        const Tool(
          name: 'echo',
          description: 'Returns its text argument.',
          parameters: {'type': 'object'},
        ),
        if (shell != null || env != null)
          const Tool(
            name: 'bash',
            description: 'Runs a shell command in the sandbox.',
            parameters: {'type': 'object'},
          ),
        for (final name in _pluginTools)
          Tool(
            name: name,
            description: '$name (host plugin)',
            parameters: const {'type': 'object'},
          ),
        ..._extraTools,
      ],
      toolExecutor: _executeTool,
    );
    final session = _RuntimeSession(id, agent);
    agent.subscribe((event, _) {
      session.projector.applyEvent(event);
      if (identical(session, _sessions[_currentId])) {
        if (event is AgentSettledEvent) {
          _coalescer.schedule();
          _coalescer.flush();
        } else {
          _coalescer.schedule();
        }
      }
    });
    return session;
  }

  Future<ToolExecutionResult> _executeTool(
    ToolCall call,
    CancelToken? cancelToken,
    ToolUpdateCallback? onUpdate,
  ) async {
    if (_approvalTools.contains(call.name)) {
      final decision = await requestInteraction(
        kind: 'approval',
        title: 'Allow ${call.name}?',
        body: formatAgentToolSummary(
          call.name,
          call.arguments.cast<String, Object?>(),
        ),
      );
      if (decision['approved'] != true) {
        return ToolExecutionResult.text('Denied by the user');
      }
    }
    switch (call.name) {
      case 'echo':
        return ToolExecutionResult.text('${call.arguments['text'] ?? ''}');
      case 'bash':
        final runner = shell ?? env;
        if (runner == null) {
          return ToolExecutionResult.text('No shell in this runtime');
        }
        final result = await runner.exec('${call.arguments['command'] ?? ''}');
        return switch (result) {
          Ok(:final value) => ToolExecutionResult.text(
            '${value.stdout}${value.stderr}',
          ),
          Err(:final error) => ToolExecutionResult.text('$error'),
        };
    }
    if (_pluginTools.contains(call.name)) {
      final result = await _host(
        RuntimeHostService.pluginTool,
        hostPluginToolMethod,
        {'tool': call.name, 'args': call.arguments},
      );
      if (!result.isOk) {
        throw StateError(result.error?.message ?? 'plugin tool failed');
      }
      return ToolExecutionResult.text('${result.result['text'] ?? ''}');
    }
    final extra = _extraExecutor;
    if (extra != null) return extra(call, cancelToken, onUpdate);
    throw StateError('Unknown tool: ${call.name}');
  }

  Future<RuntimeHostResult> _host(
    RuntimeHostService service,
    String method,
    Map<String, Object?> args,
  ) async {
    final sender = _callHost;
    final call = RuntimeHostCall(
      id: ++_hostCallSeq,
      service: service,
      method: method,
      args: args,
    );
    if (sender == null) {
      return RuntimeHostResult.failure(
        id: call.id,
        error: const RuntimeError(
          code: 'unsupported',
          message: 'no host connected',
        ),
      );
    }
    return sender(call);
  }

  /// Shows an approval / ask prompt. The host may answer the host call
  /// directly, or reply `{deferred: true}` and answer later with
  /// `agent.approve` / `agent.askResponse`.
  Future<Map<String, Object?>> requestInteraction({
    required String kind,
    required String title,
    required String body,
  }) async {
    final id = 'interaction-${++_interactionSeq}';
    final pending = _PendingInteraction(
      AgentPendingInteractionView(id: id, kind: kind, title: title, body: body),
    );
    _pending[id] = pending;
    _syncPending();
    unawaited(() async {
      final result = await _host(
        RuntimeHostService.interaction,
        kind == 'ask' ? hostAskMethod : hostApprovalMethod,
        {'id': id, 'kind': kind, 'title': title, 'body': body},
      );
      if (pending.completer.isCompleted) return;
      if (result.isOk && result.result['deferred'] != true) {
        pending.completer.complete(result.result);
      } else if (!result.isOk && result.error?.code == 'unsupported') {
        // No host UI: keep waiting for an explicit agent.approve.
      }
    }());
    try {
      return await pending.completer.future;
    } finally {
      _pending.remove(id);
      _syncPending();
    }
  }

  void _syncPending() {
    for (final session in _sessions.values) {
      session.projector.pendingInteractions = [
        for (final pending in _pending.values) pending.view,
      ];
    }
    _coalescer.schedule();
  }

  void _emitView(AgentViewModel next, AgentViewModel? previous) {
    if (previous == null ||
        previous.sessionId != next.sessionId ||
        next.revision <= previous.revision) {
      _emit(
        RuntimeEvent(
          topic: agentViewTopic,
          data: {'type': 'snapshot', 'view': next.toMap()},
        ),
      );
      return;
    }
    _emit(
      RuntimeEvent(
        topic: agentViewTopic,
        data: AgentViewDelta.between(previous, next).toMap(),
      ),
    );
  }

  AgentViewModel currentView() {
    _refreshSessions();
    return _current.projector.build();
  }

  void _refreshSessions() {
    final ids = _sessions.keys.toList();
    for (final session in _sessions.values) {
      session.projector
        ..sessionIds = ids
        ..driveStatus = _driveStatus;
    }
  }

  _RuntimeSession _sessionFor(Map<String, Object?> params) {
    final id = params['sessionId'];
    if (id is String && _sessions.containsKey(id)) return _sessions[id]!;
    return _current;
  }

  /// Handles one request. Drive methods are delegated to the shared Drive
  /// runtime when this worker owns one.
  Future<RuntimeResponse> handle(RuntimeRequest request) async {
    try {
      if (request.method.startsWith('drive.')) {
        final drive = _drive;
        if (drive == null) {
          return RuntimeResponse.failure(
            id: request.id,
            error: const RuntimeError(
              code: 'unsupported',
              message: 'this runtime does not host Drive sync',
            ),
          );
        }
        return await drive.handle(request);
      }
      final result = await _dispatch(request.method, request.params);
      return RuntimeResponse.ok(id: request.id, result: result);
    } on _RuntimeRequestError catch (error) {
      return RuntimeResponse.failure(
        id: request.id,
        error: RuntimeError(code: error.code, message: error.message),
      );
    } on Object catch (error) {
      return RuntimeResponse.failure(
        id: request.id,
        error: RuntimeError(code: 'runtime', message: '$error'),
      );
    }
  }

  Future<Map<String, Object?>> _dispatch(
    String method,
    Map<String, Object?> params,
  ) async {
    switch (method) {
      case runtimePingMethod:
        return {
          'ok': true,
          'protocol': runtimeProtocolVersion,
          'sessions': _sessions.keys.toList(),
          'ownsSandbox': env != null,
          'ownsShell': shell != null,
          'ownsDrive': _drive != null,
        };
      case agentPromptMethod:
        final session = _sessionFor(params);
        final text = '${params['text'] ?? ''}';
        if (session.agent.state.isStreaming) {
          session.agent.steer(UserMessage.text(text));
          return {'accepted': 'steer', 'sessionId': session.id};
        }
        await session.agent.prompt(text);
        await session.agent.waitForIdle();
        if (identical(session, _current)) _coalescer.flush();
        return {
          'accepted': 'prompt',
          'sessionId': session.id,
          'view': _viewOf(session).toMap(),
        };
      case agentSteerMethod:
        final session = _sessionFor(params);
        final text = '${params['text'] ?? ''}';
        if (session.agent.state.isStreaming) {
          session.agent.steer(UserMessage.text(text));
          return {'accepted': 'steer'};
        }
        unawaited(session.agent.prompt(text));
        return {'accepted': 'prompt'};
      case agentCancelMethod:
        final session = _sessionFor(params);
        session.agent.abort();
        for (final pending in _pending.values.toList()) {
          if (!pending.completer.isCompleted) {
            pending.completer.complete({'approved': false, 'cancelled': true});
          }
        }
        return {'cancelled': true};
      case agentNewSessionMethod:
        final id = params['sessionId'] is String
            ? params['sessionId']! as String
            : 'session-${++_sessionSeq}';
        _sessions.putIfAbsent(id, () => _createSession(id));
        _currentId = id;
        _refreshSessions();
        _coalescer.schedule();
        _coalescer.flush();
        return {'sessionId': id, 'view': currentView().toMap()};
      case agentSwitchSessionMethod:
        final id = params['sessionId'];
        if (id is! String || !_sessions.containsKey(id)) {
          throw _RuntimeRequestError('notFound', 'unknown session: $id');
        }
        _currentId = id;
        _refreshSessions();
        _coalescer.schedule();
        _coalescer.flush();
        return {'sessionId': id, 'view': currentView().toMap()};
      case agentApproveMethod:
      case agentAskResponseMethod:
        final id = params['id'];
        final pending = id is String ? _pending[id] : null;
        if (pending == null) {
          throw _RuntimeRequestError('notFound', 'no pending interaction $id');
        }
        if (!pending.completer.isCompleted) {
          pending.completer.complete(
            method == agentApproveMethod
                ? {'approved': params['approved'] == true}
                : {'answer': params['answer']},
          );
        }
        return {'resolved': true};
      case agentSnapshotMethod:
        _coalescer.flush();
        return {'view': currentView().toMap()};
      case agentConfigureMethod:
        final kind = params['providerKind'];
        if (kind is String && kind.isNotEmpty) {
          _streamFunction = runtimeStreamFunctionFor(params);
          for (final session in _sessions.values) {
            session.agent.streamFunction = _streamFunction;
          }
        }
        final model = modelFromRuntimeConfig(params);
        if (model != null) {
          _model = model;
          for (final session in _sessions.values) {
            session.agent.state.model = model;
          }
        }
        return {'configured': true, 'model': _model.id};
      case agentDriveStatusMethod:
        _driveStatus = AgentDriveStatusView.fromMap(params);
        _refreshSessions();
        _coalescer.schedule();
        return {'ok': true};
      case agentShellMethod:
        final runner = shell ?? env;
        if (runner == null) {
          throw _RuntimeRequestError('unsupported', 'no shell in this runtime');
        }
        final result = await runner.exec('${params['command'] ?? ''}');
        return switch (result) {
          Ok(:final value) => {
            'exitCode': value.exitCode,
            'stdout': value.stdout,
            'stderr': value.stderr,
          },
          Err(:final error) => {
            'exitCode': -1,
            'stdout': '',
            'stderr': '$error',
          },
        };
    }
    throw _RuntimeRequestError('unsupported', 'unknown method: $method');
  }

  AgentViewModel _viewOf(_RuntimeSession session) {
    _refreshSessions();
    return session.projector.build();
  }

  void close() {
    _coalescer.close();
    for (final session in _sessions.values) {
      session.agent.abort();
    }
    for (final pending in _pending.values) {
      if (!pending.completer.isCompleted) {
        pending.completer.complete({'approved': false, 'cancelled': true});
      }
    }
  }
}

final class _RuntimeRequestError implements Exception {
  _RuntimeRequestError(this.code, this.message);

  final String code;
  final String message;
}
