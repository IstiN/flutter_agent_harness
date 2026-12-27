/// Thin host-side client for [AgentWorkerRuntime] over any
/// [RuntimeTransport] (inline, native `Isolate.spawn`, Web Worker).
///
/// The client never formats transcript rows: it applies the coalesced
/// prepared snapshots / deltas emitted by the runtime and exposes the
/// latest [AgentViewModel] to the UI.
///
/// Pure Dart: no Flutter imports.
library;

import 'dart:async';

import 'agent_runtime_protocol.dart';
import 'agent_view_model.dart';
import 'agent_worker_runtime.dart';
import 'inline_transport.dart';
import 'runtime_protocol.dart';
import 'runtime_transport.dart';

/// Failure reported by the background agent runtime.
final class AgentRuntimeException implements Exception {
  AgentRuntimeException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'AgentRuntimeException($code): $message';
}

/// Host-side client.
final class AgentRuntimeClient {
  AgentRuntimeClient({required this.transport})
    : _view = AgentViewModel.empty() {
    _subscription = transport.events.listen(_onEvent);
  }

  /// Runs [runtime] in the caller's isolate (tests and fallback).
  factory AgentRuntimeClient.inline(AgentWorkerRuntime Function(InlineTransport transport) build) {
    late final AgentWorkerRuntime runtime;
    final transport = InlineTransport(
      onRequest: (request) => runtime.handle(request),
    );
    runtime = build(transport);
    return AgentRuntimeClient(transport: transport)..runtime = runtime;
  }

  final RuntimeTransport transport;

  /// The inline runtime, when this client runs inline.
  AgentWorkerRuntime? runtime;

  late final StreamSubscription<RuntimeEvent> _subscription;
  final _views = StreamController<AgentViewModel>.broadcast();
  AgentViewModel _view;
  int _nextId = 0;

  /// Number of view events received (diagnostics / tests).
  int viewEvents = 0;

  /// Latest prepared view.
  AgentViewModel get view => _view;

  /// Prepared views, one per coalesced runtime emission.
  Stream<AgentViewModel> get views => _views.stream;

  void _onEvent(RuntimeEvent event) {
    if (event.topic != agentViewTopic) return;
    final data = event.data;
    try {
      if (data['type'] == 'delta') {
        final delta = AgentViewDelta.fromMap(data);
        if (delta.baseRevision != _view.revision) {
          unawaited(snapshot());
          return;
        }
        _view = delta.apply(_view);
      } else if (data['view'] is Map) {
        _view = AgentViewModel.fromMap(
          (data['view']! as Map).cast<String, Object?>(),
        );
      } else {
        return;
      }
    } on Object {
      unawaited(snapshot());
      return;
    }
    viewEvents++;
    if (!_views.isClosed) _views.add(_view);
  }

  Future<Map<String, Object?>> _request(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final response = await transport.send(
      RuntimeRequest(id: ++_nextId, method: method, params: params),
    );
    if (!response.isOk) {
      final error = response.error!;
      throw AgentRuntimeException(error.code, error.message);
    }
    return response.result;
  }

  Future<Map<String, Object?>> ping() => _request(runtimePingMethod);

  /// Sends a prompt and completes when the run settles.
  Future<Map<String, Object?>> prompt(String text, {String? sessionId}) =>
      _request(agentPromptMethod, {
        'text': text,
        'sessionId': ?sessionId,
      });

  Future<Map<String, Object?>> steer(String text, {String? sessionId}) =>
      _request(agentSteerMethod, {
        'text': text,
        'sessionId': ?sessionId,
      });

  Future<void> cancel({String? sessionId}) async {
    await _request(agentCancelMethod, {
      'sessionId': ?sessionId,
    });
  }

  Future<String> newSession({String? sessionId}) async {
    final result = await _request(agentNewSessionMethod, {
      'sessionId': ?sessionId,
    });
    return '${result['sessionId']}';
  }

  Future<void> switchSession(String sessionId) async {
    await _request(agentSwitchSessionMethod, {'sessionId': sessionId});
  }

  Future<void> approve(String id, {required bool approved}) async {
    await _request(agentApproveMethod, {'id': id, 'approved': approved});
  }

  Future<void> answerAsk(String id, Object? answer) async {
    await _request(agentAskResponseMethod, {'id': id, 'answer': answer});
  }

  /// Updates provider and model used by the runtime agents.
  Future<void> configure(Map<String, Object?> config) async {
    await _request(agentConfigureMethod, config);
  }

  /// Fetches the current prepared view and adopts it.
  Future<AgentViewModel> snapshot() async {
    final result = await _request(agentSnapshotMethod);
    if (result['view'] is Map) {
      final view = AgentViewModel.fromMap(
        (result['view']! as Map).cast<String, Object?>(),
      );
      if (view.revision >= _view.revision) {
        _view = view;
        if (!_views.isClosed) _views.add(_view);
      }
    }
    return _view;
  }

  Future<void> setDriveStatus(AgentDriveStatusView status) async {
    await _request(agentDriveStatusMethod, status.toMap());
  }

  Future<Map<String, Object?>> shell(String command) =>
      _request(agentShellMethod, {'command': command});

  /// Raw Drive request forwarded to the unified runtime.
  Future<Map<String, Object?>> drive(
    String method, [
    Map<String, Object?> params = const {},
  ]) => _request(method, params);

  Future<void> close() async {
    await _subscription.cancel();
    runtime?.close();
    await transport.close();
    await _views.close();
  }
}
