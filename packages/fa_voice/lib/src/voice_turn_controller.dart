/// Voice turn state machine: VAD, end-of-turn and barge-in cascade.
library;

import 'dart:async';
import 'dart:typed_data';

import 'end_of_turn_detector.dart';
import 'voice_activity_detector.dart';
import 'voice_audio.dart';

/// States of the live voice turn.
enum VoiceTurnState {
  /// Voice mode is off.
  idle,

  /// Microphone frames are being watched for speech.
  listening,

  /// An utterance was sent and the agent is working.
  thinking,

  /// Agent audio is playing; speech triggers barge-in.
  speaking,
}

/// Phases of one spoken turn: `listening → softEnded → answering → closed`.
///
/// [softEnded] is the speculative commit: the utterance is handed to STT/LLM
/// while the turn can still be reopened by resumed speech inside
/// [SmartTurnConfig.speculativeReopen]. Without a [TurnEndScorer] the
/// controller goes straight from [listening] to [answering] — the heuristic
/// timeline itself is unchanged (REG).
enum VoiceTurnPhase {
  /// The user is speaking (or the controller waits for speech).
  listening,

  /// The utterance was committed on a smart-turn score and may still reopen.
  softEnded,

  /// The turn is accepted: the agent is producing/playing its answer.
  answering,

  /// The turn finished; the next one starts in [listening].
  closed,
}

/// Base class for [VoiceTurnController] events.
sealed class VoiceTurnEvent {
  /// Creates an event.
  const VoiceTurnEvent();
}

/// Emitted when [VoiceTurnController.state] changes.
final class VoiceStateChangedEvent extends VoiceTurnEvent {
  /// Creates a state event.
  const VoiceStateChangedEvent(this.state);

  /// New state.
  final VoiceTurnState state;
}

/// Emitted when [VoiceTurnController.phase] changes.
final class VoicePhaseChangedEvent extends VoiceTurnEvent {
  /// Creates a phase event.
  const VoicePhaseChangedEvent(this.phase);

  /// New turn phase.
  final VoiceTurnPhase phase;
}

/// Emitted when resumed speech reopened a speculative soft-end.
///
/// Hosts must discard the speculative STT/LLM output of the reopened turn; the
/// utterance continues inside the same turn.
final class VoiceTurnReopenedEvent extends VoiceTurnEvent {
  /// Creates a reopen event.
  const VoiceTurnReopenedEvent();
}

/// Emitted when speech is confirmed after the VAD minimum duration.
final class VoiceSpeechStartedEvent extends VoiceTurnEvent {
  /// Creates a speech-start event.
  const VoiceSpeechStartedEvent();
}

/// Emitted when a complete spoken turn was captured and encoded as WAV.
final class VoiceUtteranceReadyEvent extends VoiceTurnEvent {
  /// Creates an utterance event.
  const VoiceUtteranceReadyEvent(this.wavBytes);

  /// WAV (PCM16) payload ready for STT.
  final Uint8List wavBytes;
}

/// Emitted when speech interrupts active agent audio.
final class VoiceBargeInEvent extends VoiceTurnEvent {
  /// Creates a barge-in event.
  const VoiceBargeInEvent();
}

/// Emitted after barge-in; listeners must clear queued/playing audio.
final class VoiceClearAudioBufferEvent extends VoiceTurnEvent {
  /// Creates a clear-buffer event.
  const VoiceClearAudioBufferEvent();
}

/// Deterministic voice turn controller.
///
/// The controller owns no wall clock: every [feedAudio] call carries its
/// timestamp, so tests and host audio edges share the same state machine.
final class VoiceTurnController {
  /// Creates a controller with optional injected detectors.
  ///
  /// Smart-turn endpointing is configured on the injected [EndOfTurnDetector]
  /// (`scorer:` + `smart:`); without a scorer the controller reproduces the
  /// silence heuristic exactly.
  VoiceTurnController({
    VoiceActivityDetector? vad,
    EndOfTurnDetector? endOfTurn,
  }) : _vad = vad ?? VoiceActivityDetector(),
       _endOfTurn = endOfTurn ?? EndOfTurnDetector();

  final VoiceActivityDetector _vad;
  final EndOfTurnDetector _endOfTurn;
  final StreamController<VoiceTurnEvent> _events =
      StreamController<VoiceTurnEvent>.broadcast(sync: true);
  final Set<void Function()> _cancelListeners = {};
  final List<Uint8List> _capture = [];
  var _state = VoiceTurnState.idle;
  var _phase = VoiceTurnPhase.listening;
  var _capturing = false;
  Duration? _lastNow;
  Duration? _softEndedAt;
  Duration? _gateUntil;
  List<Uint8List>? _speculativeAudio;

  /// Current turn state.
  VoiceTurnState get state => _state;

  /// Current turn phase (`listening → softEnded → answering → closed`).
  VoiceTurnPhase get phase => _phase;

  /// Whether the smart-turn (scorer-driven) endpointing path is active.
  bool get smartTurnActive => _endOfTurn.smartTurnActive;

  /// Whether agent audio output must be held right now.
  ///
  /// Only possible after a commit on an unconfirmed smart-turn score; the gate
  /// never outlives [SmartTurnConfig.maxWait] from the last speech frame.
  bool get outputGated {
    final until = _gateUntil;
    if (until == null) return false;
    final now = _lastNow;
    if (now == null) return true;
    return now < until;
  }

  /// Broadcast stream of turn events.
  Stream<VoiceTurnEvent> get events => _events.stream;

  /// Registers a callback invoked when barge-in cancels active work.
  void addCancelListener(void Function() listener) {
    _cancelListeners.add(listener);
  }

  /// Removes a previously registered cancel callback.
  void removeCancelListener(void Function() listener) {
    _cancelListeners.remove(listener);
  }

  /// Starts (or restarts) listening; resets detectors and capture.
  void startListening() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _clearReopenState();
    if (_phase == VoiceTurnPhase.answering ||
        _phase == VoiceTurnPhase.softEnded) {
      _setPhase(VoiceTurnPhase.closed);
    }
    _setPhase(VoiceTurnPhase.listening);
    _setState(VoiceTurnState.listening);
  }

  /// Marks the agent as thinking (after an utterance was sent).
  void markThinking() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _clearReopenState();
    if (_phase == VoiceTurnPhase.listening ||
        _phase == VoiceTurnPhase.softEnded) {
      _setPhase(VoiceTurnPhase.answering);
    }
    _setState(VoiceTurnState.thinking);
  }

  /// Marks agent audio as playing; speech now triggers barge-in.
  void markSpeaking() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _clearReopenState();
    if (_phase != VoiceTurnPhase.closed) {
      _setPhase(VoiceTurnPhase.answering);
    }
    _setState(VoiceTurnState.speaking);
  }

  /// Warms the smart-turn scorer up (loads its model assets).
  ///
  /// Never throws: a missing asset or runtime failure marks the scorer
  /// unavailable and the heuristic takes over (edge case E1).
  Future<bool> warmUpScorer() => _endOfTurn.warmUpScorer();

  /// Updates the partial transcript used by the end-of-turn heuristic.
  void updatePartialTranscript(String text) {
    _endOfTurn.updatePartialTranscript(text);
  }

  /// Feeds one PCM16 frame at [timestamp].
  void feedAudio(Uint8List pcm16, {required Duration timestamp}) {
    if (_state == VoiceTurnState.idle) return;
    _lastNow = timestamp;
    if (_endOfTurn.smartTurnActive) _endOfTurn.noteAudio(pcm16);
    final update = _vad.feed(pcm16, timestamp: timestamp);
    if (update.voiced) _endOfTurn.noteSpeech(timestamp);
    if (update.speechStarted) _onSpeechStarted(timestamp);
    if (_capturing) {
      _capture.add(Uint8List.fromList(pcm16));
      if (!update.speechActive) {
        if (_endOfTurn.scoreDue(timestamp)) {
          unawaited(_endOfTurn.scoreTurn(timestamp));
        }
        final decision = _endOfTurn.decide(timestamp);
        if (decision != TurnEndDecision.none) {
          _finishUtterance(
            timestamp,
            incomplete: decision == TurnEndDecision.incomplete,
          );
        }
      }
    }
    _advanceReopenWindow(timestamp);
  }

  void _onSpeechStarted(Duration timestamp) {
    if (_reopen(timestamp)) return;
    if (_state == VoiceTurnState.speaking ||
        _state == VoiceTurnState.thinking) {
      _emit(const VoiceBargeInEvent());
      for (final listener in List<void Function()>.of(_cancelListeners)) {
        listener();
      }
      _emit(const VoiceClearAudioBufferEvent());
      _endOfTurn.reset();
      _clearReopenState();
      if (_phase == VoiceTurnPhase.answering ||
          _phase == VoiceTurnPhase.softEnded) {
        _setPhase(VoiceTurnPhase.closed);
      }
      _setPhase(VoiceTurnPhase.listening);
      _setState(VoiceTurnState.listening);
      _beginCapture();
      _emit(const VoiceSpeechStartedEvent());
      return;
    }
    if (_state == VoiceTurnState.listening) {
      _beginCapture();
      _emit(const VoiceSpeechStartedEvent());
    }
  }

  /// Reopens the speculative soft-end when resumed speech arrives inside
  /// [SmartTurnConfig.speculativeReopen]; the turn keeps its earlier audio.
  bool _reopen(Duration timestamp) {
    final softEndedAt = _softEndedAt;
    if (_phase != VoiceTurnPhase.softEnded || softEndedAt == null) return false;
    if (timestamp - softEndedAt > _endOfTurn.smart.speculativeReopen) {
      return false;
    }
    final speculative = _speculativeAudio;
    _softEndedAt = null;
    _speculativeAudio = null;
    _gateUntil = null;
    _capture.clear();
    if (speculative != null) _capture.addAll(speculative);
    _capturing = true;
    _setPhase(VoiceTurnPhase.listening);
    _setState(VoiceTurnState.listening);
    _emit(const VoiceTurnReopenedEvent());
    return true;
  }

  void _advanceReopenWindow(Duration now) {
    final softEndedAt = _softEndedAt;
    if (_phase != VoiceTurnPhase.softEnded || softEndedAt == null) return;
    if (now - softEndedAt <= _endOfTurn.smart.speculativeReopen) return;
    _softEndedAt = null;
    _speculativeAudio = null;
    _setPhase(VoiceTurnPhase.answering);
  }

  void _beginCapture() {
    _capture.clear();
    _capturing = true;
  }

  void _finishUtterance(Duration now, {bool incomplete = false}) {
    final pcm = PcmRingBuffer(maxBytes: 1 << 26);
    for (final chunk in _capture) {
      pcm.add(chunk);
    }
    final wav = encodeWavPcm16(pcm.toBytes());
    final smart = _endOfTurn.smartTurnActive;
    final gateUntil = smart && incomplete
        ? (_endOfTurn.lastSpeechAt ?? now) + _endOfTurn.smart.maxWait
        : null;
    if (smart) _speculativeAudio = List<Uint8List>.of(_capture);
    _resetCapture();
    if (smart) {
      // Keep the turn audio and the VAD: a reopen continues the same turn.
      _endOfTurn.resetDecision();
    } else {
      _endOfTurn.reset();
      _vad.reset();
    }
    _emit(VoiceUtteranceReadyEvent(wav));
    _setState(VoiceTurnState.thinking);
    if (smart) {
      _softEndedAt = now;
      _gateUntil = gateUntil;
      _setPhase(VoiceTurnPhase.softEnded);
    } else {
      _setPhase(VoiceTurnPhase.answering);
    }
  }

  void _resetCapture() {
    _capture.clear();
    _capturing = false;
  }

  void _clearReopenState() {
    _softEndedAt = null;
    _gateUntil = null;
    _speculativeAudio = null;
  }

  void _setState(VoiceTurnState next) {
    if (_state == next) return;
    _state = next;
    _emit(VoiceStateChangedEvent(next));
  }

  void _setPhase(VoiceTurnPhase next) {
    if (_phase == next) return;
    _phase = next;
    _emit(VoicePhaseChangedEvent(next));
  }

  void _emit(VoiceTurnEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// Stops listening and returns to idle.
  void stop() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _clearReopenState();
    _setPhase(VoiceTurnPhase.closed);
    _setState(VoiceTurnState.idle);
  }

  /// Releases the event stream.
  Future<void> dispose() async {
    _cancelListeners.clear();
    await _events.close();
  }
}
