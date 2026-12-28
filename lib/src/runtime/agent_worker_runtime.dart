/// Background runtime hosting [Agent]s, sessions, pure-Dart tools,
/// persistence, compaction, approvals/ask and the sandbox shell, and
/// projecting every agent event into ready-to-render [AgentViewModel]
/// snapshots (Phase 3).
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
import '../agent/agent_tool.dart';
import '../agent/tool_registry.dart';
import '../approval/approval.dart';
import '../approval/approval_hook.dart';
import '../cancel_token.dart';
import '../compaction/compaction.dart';
import '../compaction/token_estimation.dart';
import '../context.dart';
import '../env/execution_env.dart';
import '../env/memory_execution_env.dart';
import '../event_stream.dart';
import '../hashline/hashline.dart';
import '../model.dart';
import '../model_roles/provider_catalog.dart' show providerStreamFunction;
import '../session/session_repo.dart';
import '../session/session_storage.dart';
import '../session/session_tree.dart';
import '../tools/ask_tool.dart';
import '../tools/builtin_tools.dart';
import '../tools/shell_jobs.dart';
import '../types.dart';
import '../web_search/web_search.dart';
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
        ..push(
          ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial),
        )
        ..push(DoneEvent(reason: StopReason.toolUse, message: partial))
        ..end(partial);
      return;
    }

    final chunks = turn?['chunks'] is List
        ? [for (final c in turn!['chunks']! as List) '$c']
        : <String>[
            if (turn?['text'] != null)
              '${turn!['text']}'
            else
              'echo: ${_lastUserText(context)}',
          ];
    final delayMs = (turn?['delayMs'] as num?)?.toInt() ?? _chunkDelayMs;

    final partialText = StringBuffer();
    stream
      ..push(StartEvent(partial: _message(const [])))
      ..push(TextStartEvent(contentIndex: 0, partial: _message(const [])));

    for (final chunk in chunks) {
      if (cancelToken?.isCancelled == true) {
        final aborted = _message([
          TextContent(text: partialText.toString()),
        ], stopReason: StopReason.aborted);
        stream
          ..push(ErrorEvent(reason: StopReason.aborted, error: aborted))
          ..end(aborted);
        return;
      }
      partialText.write(chunk);
      stream.push(
        TextDeltaEvent(
          contentIndex: 0,
          delta: chunk,
          partial: _message([TextContent(text: partialText.toString())]),
        ),
      );
      if (delayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
    }

    final finalText = partialText.toString();
    final done = _message([TextContent(text: finalText)]);
    stream
      ..push(TextEndEvent(contentIndex: 0, content: finalText, partial: done))
      ..push(DoneEvent(reason: StopReason.stop, message: done))
      ..end(done);
  }

  static String _lastUserText(Context context) {
    for (var i = context.messages.length - 1; i >= 0; i--) {
      final msg = context.messages[i];
      if (msg is UserMessage) {
        return userMessageText(msg.content);
      }
    }
    return '';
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

ApprovalMode _approvalModeFromName(Object? raw) => ApprovalMode.values
    .firstWhere((mode) => mode.name == raw, orElse: () => ApprovalMode.yolo);

final class _RuntimeSession {
  _RuntimeSession(this.id, this.agent, this.approval, {this.store})
    : projector = AgentViewProjector(sessionId: id);

  final String id;
  final Agent agent;
  final ApprovalManager approval;
  final AgentViewProjector projector;
  Session? store;
  Future<void> _persistTail = Future<void>.value();

  Future<void> enqueuePersist(Future<void> Function() task) {
    final next = _persistTail.then((_) => task());
    _persistTail = next.catchError((Object _) {});
    return next;
  }
}

final class _PendingInteraction {
  _PendingInteraction(this.view)
    : completer = Completer<Map<String, Object?>>();

  final AgentPendingInteractionView view;
  final Completer<Map<String, Object?>> completer;
}

/// Hosts agents, full pure-Dart tool registry, JSONL session persistence,
/// context compaction, approvals/ask RPC, and projects prepared view models.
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
  }) : _config = Map<String, Object?>.of(config),
       _extraExecutor = toolExecutor,
       _extraTools = List<Tool>.of(tools),
       _streamFunction = streamFunction ?? runtimeStreamFunctionFor(config),
       _approvalMode = _approvalModeFromName(config['approvalMode']),
       _approvalTools = {
         for (final name in (config['approvalTools'] as List?) ?? const [])
           '$name',
       },
       _alwaysAllowedTools = {
         for (final name in (config['alwaysAllowedTools'] as List?) ?? const [])
           '$name',
       },
       _autoCompact = config['autoCompact'] == true,
       _includeEcho = config['includeEcho'] != false {
    _model = modelFromRuntimeConfig(_config) ?? defaultRuntimeModel;
    final coalesceMs = (_config['coalesceMs'] as num?)?.toInt() ?? 32;
    _coalescer = AgentViewCoalescer(
      build: () => _current.projector.build(),
      emit: _emitView,
      window: Duration(milliseconds: coalesceMs.clamp(0, 1000)),
    );
    _initSessionRepo();
    _rebuildToolRegistry();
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
  ApprovalMode _approvalMode;
  final Set<String> _approvalTools;
  final Set<String> _alwaysAllowedTools;
  final bool _autoCompact;
  final bool _includeEcho;

  /// Sandbox owned by the runtime (web `MemoryExecutionEnv`, native disk).
  final ExecutionEnv? env;

  /// Shell owned by the runtime (web `MemoryShell`, native host shell).
  final Shell? shell;

  /// Optional Drive runtime sharing this worker (unified worker, Phase 3b).
  final DriveWorkerRuntime? _drive;

  final _hashlines = HashlineSnapshotStore();
  ShellJobRegistry? _shellJobs;
  late ToolRegistry _registry;
  JsonlSessionRepo? _sessionRepo;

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

  /// Names of tools currently registered in the runtime.
  List<String> get registeredToolNames => [
    ..._registry.names,
    for (final tool in _extraTools)
      if (!_registry.contains(tool.name)) tool.name,
  ];

  void _initSessionRepo() {
    final sandbox = env;
    if (sandbox == null) return;
    final configuredRoot = _config['sessionsRoot'];
    final persist = _config['persistSessions'] == true;
    if (configuredRoot is String && configuredRoot.isNotEmpty) {
      _sessionRepo = JsonlSessionRepo(
        fs: sandbox,
        sessionsRoot: configuredRoot,
      );
    } else if (persist) {
      _sessionRepo = JsonlSessionRepo(
        fs: sandbox,
        sessionsRoot: '/.fah/sessions',
      );
    }
  }

  WebSearchConfig? _webSearchConfigFrom(Map<String, Object?> config) {
    final raw = config['webSearch'];
    if (raw is! Map) return null;
    final m = raw.cast<String, Object?>();
    final hostSearchUrl = m['hostSearchUrl'] as String?;
    final hostFetchUrl = m['hostFetchUrl'] as String?;
    final hostBearerToken = m['hostBearerToken'] as String?;
    if (hostSearchUrl == null && hostFetchUrl == null && m['enabled'] != true) {
      return null;
    }
    return WebSearchConfig(
      hostSearchUrl: hostSearchUrl == null ? null : Uri.tryParse(hostSearchUrl),
      hostFetchUrl: hostFetchUrl == null ? null : Uri.tryParse(hostFetchUrl),
      hostBearerToken: hostBearerToken == null ? null : () => hostBearerToken,
    );
  }

  void _rebuildToolRegistry() {
    final registry = ToolRegistry();
    final sandbox = env;

    if (sandbox != null) {
      _shellJobs ??= ShellJobRegistry(env: sandbox);
      registry.registerAll(
        builtinTools(
          sandbox,
          snapshots: _hashlines,
          shellJobs: _shellJobs,
          webSearch: _webSearchConfigFrom(_config),
          model: () => _model,
        ),
      );
    } else if (shell != null) {
      registry.register(
        AgentTool(
          name: 'bash',
          description: 'Runs a shell command in the sandbox.',
          parameters: const {
            'type': 'object',
            'properties': {
              'command': {'type': 'string'},
            },
            'required': ['command'],
          },
          tier: ApprovalTier.exec,
          execute: (args, cancelToken, onUpdate) async {
            final result = await shell!.exec(
              '${args['command'] ?? ''}',
              options: ShellExecOptions(cancelToken: cancelToken),
            );
            return switch (result) {
              Ok(:final value) => ToolExecutionResult.text(
                '${value.stdout}${value.stderr}',
              ),
              Err(:final error) => ToolExecutionResult.text('$error'),
            };
          },
        ),
      );
    }

    // Structured ask tool over host-RPC.
    registry.register(
      askTool(
        callback: (questions, {cancelToken}) => _runAskViaHost(questions),
      ),
    );

    // Optional echo tool (kept for tests / smoke checks).
    if (_includeEcho) {
      registry.register(
        AgentTool(
          name: 'echo',
          description: 'Returns its text argument.',
          parameters: const {'type': 'object'},
          tier: ApprovalTier.read,
          execute: (args, cancelToken, onUpdate) async =>
              ToolExecutionResult.text('${args['text'] ?? ''}'),
        ),
      );
    }

    // Host plugin tools (Flutter plugins: calendar, contacts, health, etc.).
    _registerHostTools(
      registry,
      _config['pluginTools'],
      kind: null,
      defaultDescriptionSuffix: '(host plugin)',
    );

    // Host JS extension tools (flutter_js / custom tools).
    _registerHostTools(
      registry,
      _config['jsExtensionTools'],
      kind: hostJsExtensionKind,
      defaultDescriptionSuffix: '(host JS extension)',
    );

    _registry = registry;
  }

  void _registerHostTools(
    ToolRegistry registry,
    Object? rawList, {
    required String? kind,
    required String defaultDescriptionSuffix,
  }) {
    if (rawList is! List) return;
    for (final entry in rawList) {
      String name;
      String description;
      Map<String, dynamic> parameters;
      var tier = ApprovalTier.exec;
      if (entry is String && entry.isNotEmpty) {
        name = entry;
        description = '$name $defaultDescriptionSuffix';
        parameters = const {'type': 'object'};
      } else if (entry is Map) {
        final m = entry.cast<String, Object?>();
        name = '${m['name'] ?? ''}';
        if (name.isEmpty) continue;
        description =
            '${m['description'] ?? '$name $defaultDescriptionSuffix'}';
        parameters = m['parameters'] is Map
            ? (m['parameters']! as Map).cast<String, dynamic>()
            : const {'type': 'object'};
        final tierName = m['tier'];
        if (tierName is String) {
          tier = ApprovalTier.values.firstWhere(
            (t) => t.name == tierName,
            orElse: () => ApprovalTier.exec,
          );
        }
      } else {
        continue;
      }
      registry.register(
        AgentTool(
          name: name,
          description: description,
          parameters: parameters,
          tier: tier,
          execute: (args, cancelToken, onUpdate) async {
            final result = await _host(
              RuntimeHostService.pluginTool,
              hostPluginToolMethod,
              {'tool': name, 'args': args, 'kind': ?kind},
            );
            if (!result.isOk) {
              throw StateError(result.error?.message ?? 'host tool failed');
            }
            return ToolExecutionResult.text('${result.result['text'] ?? ''}');
          },
        ),
      );
    }
  }

  List<Tool> _allTools() => [
    ..._registry.tools,
    for (final tool in _extraTools)
      if (!_registry.contains(tool.name)) tool,
  ];

  ApprovalManager _buildApprovalManager() {
    final overrides = <String, ApprovalPolicy>{
      for (final name in _approvalTools) name: ApprovalPolicy.prompt,
    };
    return ApprovalManager(
      mode: _approvalMode,
      overrides: overrides,
      alwaysAllow: _alwaysAllowedTools,
      prompt: (request) async {
        final decision = await requestInteraction(
          kind: 'approval',
          title: 'Allow ${request.toolName}?',
          body: formatAgentToolSummary(
            request.toolName,
            request.arguments.cast<String, Object?>(),
          ),
          extra: {
            'toolName': request.toolName,
            'tier': request.tier.name,
            'arguments': request.arguments,
            'reason': request.reason,
          },
        );
        final updatedMode = decision['approvalMode'];
        if (updatedMode is String && updatedMode.isNotEmpty) {
          _approvalMode = _approvalModeFromName(updatedMode);
          for (final session in _sessions.values) {
            session.approval.mode = _approvalMode;
          }
        }
        final decisionName = decision['decision'];
        if (decisionName == 'approveAlways') {
          _alwaysAllowedTools.add(request.toolName);
          for (final session in _sessions.values) {
            session.approval.allowAlways(request.toolName);
          }
          return ApprovalDecision.approveAlways;
        }
        if (decisionName == 'approveOnce') {
          return ApprovalDecision.approveOnce;
        }
        if (decisionName == 'deny') {
          return ApprovalDecision.deny;
        }
        return decision['approved'] == true
            ? ApprovalDecision.approveOnce
            : ApprovalDecision.deny;
      },
    );
  }

  Future<List<AskAnswer>?> _runAskViaHost(List<AskQuestion> questions) async {
    final encodedQuestions = [
      for (final q in questions)
        {
          'question': q.question,
          'multiSelect': q.multiSelect,
          if (q.recommended != null) 'recommended': q.recommended,
          'options': [
            for (final o in q.options)
              {
                'label': o.label,
                if (o.description != null) 'description': o.description,
              },
          ],
        },
    ];
    final firstQuestion = questions.isNotEmpty
        ? questions.first.question
        : 'Question';
    final response = await requestInteraction(
      kind: 'ask',
      title: firstQuestion,
      body: questions.map((q) => q.question).join('\n'),
      extra: {'questions': encodedQuestions},
    );
    if (response['cancelled'] == true) return null;
    final rawAnswers = response['answers'];
    if (rawAnswers is List) {
      return [
        for (final entry in rawAnswers)
          if (entry is Map)
            AskAnswer(
              selected: [
                for (final s in (entry['selected'] as List?) ?? const []) '$s',
              ],
              freeText: entry['freeText'] as String?,
            )
          else
            AskAnswer.text('$entry'),
      ];
    }
    final single = response['answer'];
    if (single == null) return null;
    return [AskAnswer.text('$single')];
  }

  /// Requests a fresh auth token from the host (e.g. `ensureFreshJwt()`).
  Future<String?> requestAuthToken({String? provider}) async {
    final result = await _host(
      RuntimeHostService.token,
      hostAuthGetTokenMethod,
      {'provider': ?provider},
    );
    if (!result.isOk) return null;
    final token = result.result['token'];
    return token is String && token.isNotEmpty ? token : null;
  }

  _RuntimeSession _createSession(String id, {Session? store}) {
    final approval = _buildApprovalManager();
    final agent = Agent(
      model: _model,
      systemPrompt: _config['systemPrompt'] as String? ?? '',
      streamFunction: _streamFunction,
      tools: _allTools(),
      toolExecutor: _executeTool,
    );
    attachApproval(agent, approval);
    final session = _RuntimeSession(id, agent, approval, store: store);
    agent.subscribe((event, _) {
      session.projector.applyEvent(event);
      if (event is MessageEndEvent && session.store != null) {
        final msg = event.message;
        unawaited(
          session.enqueuePersist(() async {
            await session.store?.appendMessage(msg);
          }),
        );
      }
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

  Future<Session?> _ensurePersistedStore(_RuntimeSession session) async {
    final existing = session.store;
    if (existing != null) return existing;
    final repo = _sessionRepo;
    if (repo == null) return null;
    final created = await repo.create(
      JsonlSessionCreateOptions(cwd: env?.cwd ?? '/', id: session.id),
    );
    session.store = created;
    return created;
  }

  Future<ToolExecutionResult> _executeTool(
    ToolCall call,
    CancelToken? cancelToken,
    ToolUpdateCallback? onUpdate,
  ) async {
    if (_registry.contains(call.name)) {
      return _registry.executor(call, cancelToken, onUpdate);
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
    Map<String, Object?> extra = const {},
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
        {'id': id, 'kind': kind, 'title': title, 'body': body, ...extra},
      );
      if (pending.completer.isCompleted) return;
      if (result.isOk && result.result['deferred'] != true) {
        pending.completer.complete(result.result);
      } else if (!result.isOk && result.error?.code == 'unsupported') {
        // No host UI: keep waiting for an explicit agent.approve / askResponse.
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

  late final Map<
    String,
    Future<Map<String, Object?>> Function(Map<String, Object?> params)
  >
  _methodHandlers = {
    runtimePingMethod: _handlePing,
    agentToolsMethod: _handleTools,
    agentPromptMethod: _handlePrompt,
    agentSteerMethod: _handleSteer,
    agentCancelMethod: _handleCancel,
    agentNewSessionMethod: _handleNewSession,
    agentSwitchSessionMethod: _handleSwitchSession,
    agentListSessionsMethod: _handleListSessions,
    agentDeleteSessionMethod: _handleDeleteSession,
    agentCompactMethod: _handleCompact,
    agentApproveMethod: _handleApprove,
    agentAskResponseMethod: _handleAskResponse,
    agentSnapshotMethod: _handleSnapshot,
    agentConfigureMethod: _handleConfigure,
    agentDriveStatusMethod: _handleDriveStatus,
    agentShellMethod: _handleShell,
    agentFsReadMethod: _handleFsRead,
    agentFsWriteMethod: _handleFsWrite,
    agentFsDeleteMethod: _handleFsDelete,
    agentFsListMethod: _handleFsList,
  };

  Future<Map<String, Object?>> _dispatch(
    String method,
    Map<String, Object?> params,
  ) async {
    final handler = _methodHandlers[method];
    if (handler == null) {
      throw _RuntimeRequestError('unsupported', 'unknown method: $method');
    }
    return handler(params);
  }

  Future<Map<String, Object?>> _handlePing(Map<String, Object?> params) async {
    return {
      'ok': true,
      'protocol': runtimeProtocolVersion,
      'sessions': _sessions.keys.toList(),
      'ownsSandbox': env != null,
      'ownsShell': shell != null || env != null,
      'ownsDrive': _drive != null,
      'persistsSessions': _sessionRepo != null,
      'toolCount': registeredToolNames.length,
    };
  }

  Future<Map<String, Object?>> _handleTools(Map<String, Object?> params) async {
    return {'tools': registeredToolNames};
  }

  Future<Map<String, Object?>> _handlePrompt(
    Map<String, Object?> params,
  ) async {
    final session = _sessionFor(params);
    final text = '${params['text'] ?? ''}';
    if (session.agent.state.isStreaming) {
      session.agent.steer(UserMessage.text(text));
      return {'accepted': 'steer', 'sessionId': session.id};
    }
    await _ensurePersistedStore(session);
    final beforeCount = session.agent.state.messages.length;
    await session.agent.prompt(text);
    await session.agent.waitForIdle();
    await session._persistTail;
    if (_autoCompact) {
      await _maybeAutoCompact(session);
    }
    if (identical(session, _current)) _coalescer.flush();
    final produced = session.agent.state.messages.length > beforeCount
        ? [
            for (final msg in session.agent.state.messages.skip(beforeCount))
              msg.toJson(),
          ]
        : const <Map<String, Object?>>[];
    return {
      'accepted': 'prompt',
      'sessionId': session.id,
      'view': _viewOf(session).toMap(),
      'newMessages': produced,
    };
  }

  Future<Map<String, Object?>> _handleSteer(Map<String, Object?> params) async {
    final session = _sessionFor(params);
    session.agent.steer(UserMessage.text('${params['text'] ?? ''}'));
    return {'accepted': 'steer', 'sessionId': session.id};
  }

  Future<Map<String, Object?>> _handleCancel(
    Map<String, Object?> params,
  ) async {
    final session = _sessionFor(params);
    session.agent.abort();
    for (final pending in List.of(_pending.values)) {
      if (!pending.completer.isCompleted) {
        pending.completer.complete({
          'approved': false,
          'decision': 'deny',
          'cancelled': true,
        });
      }
    }
    return {'cancelled': true, 'sessionId': session.id};
  }

  Future<Map<String, Object?>> _handleNewSession(
    Map<String, Object?> params,
  ) async {
    final requested = params['sessionId'];
    final id = requested is String && requested.isNotEmpty
        ? requested
        : 'session-${++_sessionSeq}';
    if (!_sessions.containsKey(id)) {
      Session? store;
      final repo = _sessionRepo;
      if (repo != null) {
        store = await repo.create(
          JsonlSessionCreateOptions(cwd: env?.cwd ?? '/', id: id),
        );
      }
      _sessions[id] = _createSession(id, store: store);
    }
    _currentId = id;
    _refreshSessions();
    _coalescer.flush();
    return {'sessionId': id, 'view': _viewOf(_current).toMap()};
  }

  Future<Map<String, Object?>> _handleSwitchSession(
    Map<String, Object?> params,
  ) async {
    final id = params['sessionId'];
    if (id is! String || id.isEmpty) {
      throw _RuntimeRequestError('invalid', 'sessionId is required');
    }
    if (!_sessions.containsKey(id)) {
      final loaded = await _tryLoadPersistedSession(id);
      if (!loaded) {
        throw _RuntimeRequestError('not_found', 'unknown session: $id');
      }
    }
    _currentId = id;
    _refreshSessions();
    _coalescer.flush();
    return {'sessionId': id, 'view': _viewOf(_current).toMap()};
  }

  Future<Map<String, Object?>> _handleListSessions(
    Map<String, Object?> params,
  ) async {
    return await _listSessions();
  }

  Future<Map<String, Object?>> _handleDeleteSession(
    Map<String, Object?> params,
  ) async {
    final id = params['sessionId'];
    if (id is! String || id.isEmpty) {
      throw _RuntimeRequestError('invalid', 'sessionId is required');
    }
    return await _deleteSession(id);
  }

  Future<Map<String, Object?>> _handleCompact(
    Map<String, Object?> params,
  ) async {
    final session = _sessionFor(params);
    return await _compactSession(
      session,
      customInstructions: params['customInstructions'] as String?,
      keepRecentTokens: (params['keepRecentTokens'] as num?)?.toInt(),
    );
  }

  Future<Map<String, Object?>> _handleApprove(
    Map<String, Object?> params,
  ) async {
    final id = '${params['id'] ?? ''}';
    final pending = _pending[id];
    if (pending == null) {
      throw _RuntimeRequestError('not_found', 'no pending approval: $id');
    }
    if (!pending.completer.isCompleted) {
      pending.completer.complete({
        'approved': params['approved'] == true,
        if (params['decision'] != null) 'decision': params['decision'],
      });
    }
    return {'resolved': true, 'id': id};
  }

  Future<Map<String, Object?>> _handleAskResponse(
    Map<String, Object?> params,
  ) async {
    final id = '${params['id'] ?? ''}';
    final pending = _pending[id];
    if (pending == null) {
      throw _RuntimeRequestError('not_found', 'no pending ask: $id');
    }
    if (!pending.completer.isCompleted) {
      pending.completer.complete({
        if (params.containsKey('answer')) 'answer': params['answer'],
        if (params.containsKey('answers')) 'answers': params['answers'],
        if (params['cancelled'] == true) 'cancelled': true,
      });
    }
    return {'resolved': true, 'id': id};
  }

  Future<Map<String, Object?>> _handleSnapshot(
    Map<String, Object?> params,
  ) async {
    return {'view': _viewOf(_current).toMap()};
  }

  Future<Map<String, Object?>> _handleConfigure(
    Map<String, Object?> params,
  ) async {
    _configureProviderAndModel(params);
    _configureApprovals(params);
    _configureTools(params);
    _configureHistory(params);
    return {
      'configured': true,
      'model': _model.id,
      'tools': registeredToolNames,
    };
  }

  void _configureProviderAndModel(Map<String, Object?> params) {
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
    if (params['systemPrompt'] is String) {
      final prompt = params['systemPrompt']! as String;
      _config['systemPrompt'] = prompt;
      for (final session in _sessions.values) {
        session.agent.state.systemPrompt = prompt;
      }
    }
  }

  void _configureApprovals(Map<String, Object?> params) {
    if (params['approvalMode'] is String) {
      _approvalMode = _approvalModeFromName(params['approvalMode']);
      for (final session in _sessions.values) {
        session.approval.mode = _approvalMode;
      }
    }
    if (params['alwaysAllowedTools'] is List) {
      for (final raw in params['alwaysAllowedTools']! as List) {
        final name = '$raw';
        if (name.isEmpty) continue;
        _alwaysAllowedTools.add(name);
        for (final session in _sessions.values) {
          session.approval.allowAlways(name);
        }
      }
    }
  }

  void _configureTools(Map<String, Object?> params) {
    var toolsChanged = false;
    if (params.containsKey('pluginTools')) {
      _config['pluginTools'] = params['pluginTools'];
      toolsChanged = true;
    }
    if (params.containsKey('jsExtensionTools')) {
      _config['jsExtensionTools'] = params['jsExtensionTools'];
      toolsChanged = true;
    }
    if (params.containsKey('webSearch')) {
      _config['webSearch'] = params['webSearch'];
      toolsChanged = true;
    }
    if (toolsChanged) {
      _rebuildToolRegistry();
      final all = _allTools();
      for (final session in _sessions.values) {
        session.agent.state.tools = all;
      }
    }
  }

  void _configureHistory(Map<String, Object?> params) {
    if (params['history'] is List) {
      final target = _sessionFor(params);
      if (!target.agent.state.isStreaming) {
        final loaded = <Message>[];
        for (final raw in params['history']! as List) {
          if (raw is Map) {
            try {
              loaded.add(messageFromJson(raw.cast<String, dynamic>()));
            } on FormatException {
              // Ignore malformed entries.
            }
          }
        }
        target.agent.state.messages = loaded;
        target.projector.loadMessages(loaded);
        if (identical(target, _current)) {
          _coalescer.schedule();
        }
      }
    }
  }

  Future<Map<String, Object?>> _handleDriveStatus(
    Map<String, Object?> params,
  ) async {
    _driveStatus = AgentDriveStatusView.fromMap(params);
    _refreshSessions();
    _coalescer.schedule();
    return {'ok': true};
  }

  Future<Map<String, Object?>> _handleShell(Map<String, Object?> params) async {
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
      Err(:final error) => {'exitCode': -1, 'stdout': '', 'stderr': '$error'},
    };
  }

  Future<Map<String, Object?>> _handleFsRead(
    Map<String, Object?> params,
  ) async {
    final sandbox = env;
    if (sandbox == null) {
      throw _RuntimeRequestError('unsupported', 'no sandbox in runtime');
    }
    final path = '${params['path'] ?? ''}';
    final result = await sandbox.readTextFile(path);
    return switch (result) {
      Ok(:final value) => {'path': path, 'content': value},
      Err(:final error) => throw _RuntimeRequestError('fs', '$error'),
    };
  }

  Future<Map<String, Object?>> _handleFsWrite(
    Map<String, Object?> params,
  ) async {
    final sandbox = env;
    if (sandbox == null) {
      throw _RuntimeRequestError('unsupported', 'no sandbox in runtime');
    }
    final path = '${params['path'] ?? ''}';
    final content = '${params['content'] ?? ''}';
    final result = await sandbox.writeFile(path, content);
    return switch (result) {
      Ok() => {'path': path, 'ok': true},
      Err(:final error) => throw _RuntimeRequestError('fs', '$error'),
    };
  }

  Future<Map<String, Object?>> _handleFsDelete(
    Map<String, Object?> params,
  ) async {
    final sandbox = env;
    if (sandbox == null) {
      throw _RuntimeRequestError('unsupported', 'no sandbox in runtime');
    }
    final path = '${params['path'] ?? ''}';
    final result = await sandbox.remove(path);
    return switch (result) {
      Ok() => {'path': path, 'ok': true},
      Err(:final error) => throw _RuntimeRequestError('fs', '$error'),
    };
  }

  Future<Map<String, Object?>> _handleFsList(
    Map<String, Object?> params,
  ) async {
    final sandbox = env;
    if (sandbox == null) {
      throw _RuntimeRequestError('unsupported', 'no sandbox in runtime');
    }
    final path = '${params['path'] ?? '.'}';
    final result = await sandbox.listDir(path);
    return switch (result) {
      Ok(:final value) => {
        'path': path,
        'entries': [
          for (final e in value)
            {
              'name': e.name,
              'path': e.path,
              'isDirectory': e.kind == FileKind.directory,
              'isFile': e.kind == FileKind.file,
            },
        ],
      },
      Err(:final error) => throw _RuntimeRequestError('fs', '$error'),
    };
  }

  Future<bool> _tryLoadPersistedSession(String id) async {
    final repo = _sessionRepo;
    if (repo == null) return false;
    final list = await repo.list();
    SessionMetadata? match;
    for (final meta in list) {
      if (meta.id == id) {
        match = meta;
        break;
      }
    }
    if (match == null) return false;
    final store = await repo.open(match);
    final messages = await store.buildContextMessages();
    final session = _createSession(id, store: store);
    session.agent.state.messages = messages;
    session.projector.loadMessages(messages);
    _sessions[id] = session;
    return true;
  }

  Future<Map<String, Object?>> _listSessions() async {
    final seen = <String, Map<String, Object?>>{};
    final repo = _sessionRepo;
    if (repo != null) {
      final persisted = await repo.list();
      for (final meta in persisted) {
        seen[meta.id] = {
          'id': meta.id,
          'cwd': meta.cwd,
          'path': meta.path,
          'createdAtMs': meta.createdAt.millisecondsSinceEpoch,
          if (meta.lastUpdatedAt != null)
            'lastUpdatedAtMs': meta.lastUpdatedAt!.millisecondsSinceEpoch,
          'persisted': true,
          'active': meta.id == _currentId,
        };
      }
    }
    for (final id in _sessions.keys) {
      seen.putIfAbsent(
        id,
        () => {
          'id': id,
          'cwd': env?.cwd ?? '/',
          'persisted': _sessions[id]?.store != null,
          'active': id == _currentId,
        },
      );
    }
    return {'activeSessionId': _currentId, 'sessions': seen.values.toList()};
  }

  Future<Map<String, Object?>> _deleteSession(String id) async {
    final existing = _sessions.remove(id);
    existing?.agent.abort();
    final repo = _sessionRepo;
    if (repo != null) {
      final list = await repo.list();
      for (final meta in list) {
        if (meta.id == id) {
          await repo.delete(meta, actor: 'agent-worker-runtime');
          break;
        }
      }
    }
    if (_sessions.isEmpty) {
      _sessions['main'] = _createSession('main');
    }
    if (_currentId == id) {
      _currentId = _sessions.keys.first;
    }
    _refreshSessions();
    _coalescer.flush();
    return {
      'deleted': true,
      'sessionId': id,
      'activeSessionId': _currentId,
      'view': _viewOf(_current).toMap(),
    };
  }

  Future<Map<String, Object?>> _compactSession(
    _RuntimeSession session, {
    String? customInstructions,
    int? keepRecentTokens,
  }) async {
    await session._persistTail;
    var store = session.store;
    if (store == null) {
      final tempRepo = JsonlSessionRepo(
        fs: MemoryExecutionEnv(cwd: '/'),
        sessionsRoot: '/.tmp-compact',
      );
      store = await tempRepo.create(
        JsonlSessionCreateOptions(cwd: '/', id: session.id),
      );
      for (final msg in session.agent.state.messages) {
        await store.appendMessage(msg);
      }
    }
    final settings = keepRecentTokens != null
        ? CompactionSettings(
            enabled: true,
            reserveTokens: defaultCompactionSettings.reserveTokens,
            keepRecentTokens: keepRecentTokens,
          )
        : defaultCompactionSettings;
    final manager = CompactionManager(
      summarize: streamFunctionSummarizer(_streamFunction, _model),
      settings: settings,
    );
    final record = await manager.compactSession(
      store,
      customInstructions: customInstructions,
    );
    if (record == null) {
      return {'compacted': false, 'reason': 'nothing_to_compact'};
    }
    final messages = await store.buildContextMessages();
    session.agent.state.messages = messages;
    session.projector.loadMessages(messages);
    _refreshSessions();
    if (identical(session, _current)) _coalescer.flush();
    return {
      'compacted': true,
      'tokensBefore': record.tokensBefore,
      'summary': record.summary,
      'messageCount': messages.length,
      'view': _viewOf(session).toMap(),
    };
  }

  Future<void> _maybeAutoCompact(_RuntimeSession session) async {
    final estimate = estimateContextTokens(session.agent.state.messages);
    if (!shouldCompact(
      estimate.tokens,
      _model.contextWindow,
      defaultCompactionSettings,
    )) {
      return;
    }
    try {
      await _compactSession(session);
    } on Object {
      // Auto-compaction is best-effort and must never break a settled prompt.
    }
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
        pending.completer.complete({
          'approved': false,
          'decision': 'deny',
          'cancelled': true,
        });
      }
    }
  }
}

final class _RuntimeRequestError implements Exception {
  _RuntimeRequestError(this.code, this.message);

  final String code;
  final String message;
}
