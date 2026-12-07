// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/foundation.dart';

/// Owns incremental transcript state outside the AgentService God library.
/// Local and relay hosts share this controller; their interface and
/// ChangeNotifier hooks stay as thin wrappers on AgentService itself.
final class AgentServiceDeltaController {
  final FaChatDeltaPublisher _publisher = FaChatDeltaPublisher();
  int _loadGeneration = 0;
  String? _sessionIdentity;
  bool _tailUpdate = false;

  int get revision => _publisher.revision;
  Stream<FaChatDelta> get deltas => _publisher.deltas;
  int get debugRowReads => _publisher.debugLastPublishRowReads;
  int get debugRowCopies => _publisher.debugLastPublishRowCopies;

  void initialize(
    List<FaChatMessage> messages, {
    required String? sessionIdentity,
  }) {
    _publisher.initialize(messages);
    _sessionIdentity = sessionIdentity;
  }

  void armTailUpdate() => _tailUpdate = true;

  void publish(
    List<FaChatMessage> messages, {
    required String? sessionIdentity,
    required int loadGeneration,
  }) {
    final tailUpdate = _tailUpdate;
    _tailUpdate = false;
    final reset =
        _loadGeneration != loadGeneration ||
        _sessionIdentity != sessionIdentity;
    _loadGeneration = loadGeneration;
    _sessionIdentity = sessionIdentity;
    _publisher.publish(messages, reset: reset, tailUpdate: tailUpdate);
  }

  Future<void> close() => _publisher.close();
}

/// Host lifecycle/test seams kept out of the facade without a part library.
extension AgentServiceDeltaDebug on AgentService {
  @visibleForTesting
  int get debugLastDeltaRowReads => deltaController.debugRowReads;

  @visibleForTesting
  int get debugLastDeltaRowCopies => deltaController.debugRowCopies;

  /// Captures the constructor's initial rows before any open chat surface.
  void initializeDeltas() {
    deltaController.initialize(
      messages,
      sessionIdentity: liveSessionId ?? sessionId,
    );
  }

  /// Stops late events without blocking the host's synchronous dispose.
  void disposeDeltas() => unawaited(deltaController.close());
}
