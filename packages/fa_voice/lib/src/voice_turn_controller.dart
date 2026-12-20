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
  var _capturing = false;

  /// Current turn state.
  VoiceTurnState get state => _state;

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
    _setState(VoiceTurnState.listening);
  }

  /// Marks the agent as thinking (after an utterance was sent).
  void markThinking() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _setState(VoiceTurnState.thinking);
  }

  /// Marks agent audio as playing; speech now triggers barge-in.
  void markSpeaking() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _setState(VoiceTurnState.speaking);
  }

  /// Updates the partial transcript used by the end-of-turn heuristic.
  void updatePartialTranscript(String text) {
    _endOfTurn.updatePartialTranscript(text);
  }

  /// Feeds one PCM16 frame at [timestamp].
  void feedAudio(Uint8List pcm16, {required Duration timestamp}) {
    if (_state == VoiceTurnState.idle) return;
    final update = _vad.feed(pcm16, timestamp: timestamp);
    if (update.voiced) _endOfTurn.noteSpeech(timestamp);
    if (update.speechStarted) _onSpeechStarted();
    if (_capturing) {
      _capture.add(Uint8List.fromList(pcm16));
      if (!update.speechActive && _endOfTurn.shouldEndTurn(timestamp)) {
        _finishUtterance();
      }
    }
  }

  void _onSpeechStarted() {
    if (_state == VoiceTurnState.speaking ||
        _state == VoiceTurnState.thinking) {
      _emit(const VoiceBargeInEvent());
      for (final listener in List<void Function()>.of(_cancelListeners)) {
        listener();
      }
      _emit(const VoiceClearAudioBufferEvent());
      _endOfTurn.reset();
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

  void _beginCapture() {
    _capture.clear();
    _capturing = true;
  }

  void _finishUtterance() {
    final pcm = PcmRingBuffer(maxBytes: 1 << 26);
    for (final chunk in _capture) {
      pcm.add(chunk);
    }
    final wav = encodeWavPcm16(pcm.toBytes());
    _resetCapture();
    _endOfTurn.reset();
    _vad.reset();
    _emit(VoiceUtteranceReadyEvent(wav));
    _setState(VoiceTurnState.thinking);
  }

  void _resetCapture() {
    _capture.clear();
    _capturing = false;
  }

  void _setState(VoiceTurnState next) {
    if (_state == next) return;
    _state = next;
    _emit(VoiceStateChangedEvent(next));
  }

  void _emit(VoiceTurnEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// Stops listening and returns to idle.
  void stop() {
    _resetCapture();
    _vad.reset();
    _endOfTurn.reset();
    _setState(VoiceTurnState.idle);
  }

  /// Releases the event stream.
  Future<void> dispose() async {
    _cancelListeners.clear();
    await _events.close();
  }
}
