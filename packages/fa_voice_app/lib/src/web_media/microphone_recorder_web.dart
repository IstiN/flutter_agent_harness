import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../voice_capture_constraints.dart';
import 'microphone_recorder_types.dart';

const _mimeCandidates = <String>[
  'audio/webm;codecs=opus',
  'audio/webm',
  'audio/ogg;codecs=opus',
  'audio/ogg',
  'audio/mp4',
];

/// Capture constraints for a voice call (card C6).
///
/// Asking for plain `audio: true` hands the microphone over raw: the browser's
/// own echo cancellation, noise suppression and automatic gain control stay
/// off, so the call hears its own TTS and the VAD trips on it. Every voice
/// capture path requests them explicitly. `voiceIsolation` is set when the
/// browser exposes it and ignored otherwise.
web.MediaStreamConstraints callAudioConstraints() {
  const wanted = voiceCallCaptureConstraints;
  final track = web.MediaTrackConstraints(
    echoCancellation: wanted.echoCancellation.toJS,
    noiseSuppression: wanted.noiseSuppression.toJS,
    autoGainControl: wanted.autoGainControl.toJS,
  );
  if (wanted.voiceIsolation) {
    try {
      (track as JSObject).setProperty('voiceIsolation'.toJS, true.toJS);
    } catch (_) {
      // Older engines reject unknown constraints; the three above still apply.
    }
  }
  return web.MediaStreamConstraints(audio: track);
}

class BrowserMicrophoneRecorder implements MicrophoneRecorder {
  const BrowserMicrophoneRecorder();

  @override
  bool get isSupported {
    try {
      return web.window.navigator.has('mediaDevices') &&
          web.window.has('MediaRecorder');
    } catch (_) {
      // Insecure contexts and webviews can omit mediaDevices entirely.
      return false;
    }
  }

  @override
  Future<MicrophoneRecording> start() async {
    if (!isSupported) {
      throw const MicrophoneException(MicrophoneErrorKind.unsupported);
    }
    web.MediaStream? stream;
    BrowserMicrophoneRecording? recording;
    try {
      stream = await web.window.navigator.mediaDevices
          .getUserMedia(callAudioConstraints())
          .toDart;
      String? mimeType;
      for (final candidate in _mimeCandidates) {
        if (web.MediaRecorder.isTypeSupported(candidate)) {
          mimeType = candidate;
          break;
        }
      }
      final recorder = mimeType == null
          ? web.MediaRecorder(stream)
          : web.MediaRecorder(
              stream,
              web.MediaRecorderOptions(mimeType: mimeType),
            );
      recording = BrowserMicrophoneRecording(stream, recorder, mimeType);
      recording.start();
      return recording;
    } catch (error) {
      await recording?.cancel();
      _stopTracks(stream);
      throw _asMicrophoneException(error);
    }
  }
}

class BrowserMicrophoneRecording
    implements MicrophoneRecording, MicrophoneCaptureStream {
  BrowserMicrophoneRecording(
    this._stream,
    this._recorder,
    this._fallbackMimeType,
  ) {
    _recorder.ondataavailable = (web.Event event) {
      final blob = (event as web.BlobEvent).data;
      if (blob.size > 0) _chunks.add(blob);
    }.toJS;
    _recorder.onerror = (web.Event event) {
      _failure = const MicrophoneException(
        MicrophoneErrorKind.failed,
        'MediaRecorder error',
      );
      // An error can arrive without a user action. Release the hardware and
      // detach callbacks now, while retaining _failure for a later stop().
      _releaseTracks();
      _dispose();
      _signalStopped();
    }.toJS;
    _recorder.onstop = ((web.Event event) => _signalStopped()).toJS;
  }

  final web.MediaStream _stream;
  final web.MediaRecorder _recorder;
  final String? _fallbackMimeType;
  final List<web.Blob> _chunks = [];
  final Completer<void> _stopSignal = Completer<void>();
  final Completer<MicrophoneException?> _done = Completer();

  Future<MicrophoneAudio>? _result;
  Object? _failure;
  bool _cancelled = false;
  bool _disposed = false;
  bool _tracksStopped = false;

  void start() => _recorder.start();

  @override
  Object? get captureStream => _stream;

  @override
  Future<MicrophoneException?> get done => _done.future;

  void _signalStopped() {
    if (!_stopSignal.isCompleted) _stopSignal.complete();
    if (!_done.isCompleted) {
      final failure = _failure;
      _done.complete(failure is MicrophoneException ? failure : null);
    }
  }

  @override
  Future<MicrophoneAudio> stop() => _result ??= _stop();

  Future<MicrophoneAudio> _stop() async {
    try {
      if (_disposed) {
        final failure = _failure;
        if (failure != null) throw failure;
        throw const MicrophoneException(MicrophoneErrorKind.cancelled);
      }
      if (_recorder.state != 'inactive') _recorder.stop();
      // Releasing the hardware immediately is important even if decoding the
      // resulting Blob takes a few more event-loop turns.
      _releaseTracks();
      if (!_stopSignal.isCompleted) await _stopSignal.future;
      final failure = _failure;
      if (failure != null) throw failure;
      if (_cancelled) {
        throw const MicrophoneException(MicrophoneErrorKind.cancelled);
      }
      final mimeType = _actualMimeType();
      final blob = web.Blob(
        _chunks.map<web.BlobPart>((chunk) => chunk).toList().toJS,
        web.BlobPropertyBag(type: mimeType),
      );
      final buffer = await blob.arrayBuffer().toDart;
      return MicrophoneAudio(
        bytes: Uint8List.view(buffer.toDart),
        mimeType: mimeType,
        fileName:
            'microphone-${DateTime.now().millisecondsSinceEpoch}'
            '.${microphoneExtensionForMime(mimeType)}',
      );
    } on MicrophoneException {
      rethrow;
    } catch (error) {
      throw _asMicrophoneException(error);
    } finally {
      _dispose();
    }
  }

  String _actualMimeType() {
    for (final candidate in [
      _recorder.mimeType,
      _chunks.isEmpty ? '' : _chunks.first.type,
      _fallbackMimeType ?? '',
    ]) {
      final mime = candidate.trim();
      if (mime.isNotEmpty) return mime;
    }
    return 'audio/webm';
  }

  @override
  Future<void> cancel() async {
    if (_disposed) return;
    _cancelled = true;
    _chunks.clear();
    try {
      if (_recorder.state != 'inactive') _recorder.stop();
    } catch (_) {
      // Track cleanup below is still required when MediaRecorder is broken.
    } finally {
      _signalStopped();
      _dispose();
    }
  }

  void _dispose() {
    if (_disposed) return;
    _disposed = true;
    _recorder.ondataavailable = null;
    _recorder.onerror = null;
    _recorder.onstop = null;
    _chunks.clear();
    _releaseTracks();
  }

  void _releaseTracks() {
    if (_tracksStopped) return;
    _tracksStopped = true;
    _stopTracks(_stream);
  }
}

void _stopTracks(web.MediaStream? stream) {
  if (stream == null) return;
  final List<web.MediaStreamTrack> tracks;
  try {
    tracks = stream.getTracks().toDart;
  } catch (_) {
    return;
  }
  for (final track in tracks) {
    try {
      track.stop();
    } catch (_) {
      // A detached track must not prevent the remaining tracks from stopping.
    }
  }
}

MicrophoneException _asMicrophoneException(Object error) {
  if (error is MicrophoneException) return error;
  final description = error.toString();
  if (description.contains('NotAllowedError') ||
      description.contains('SecurityError') ||
      description.contains('PermissionDenied')) {
    return MicrophoneException(
      MicrophoneErrorKind.permissionDenied,
      description,
    );
  }
  if (description.contains('NotSupportedError')) {
    return MicrophoneException(MicrophoneErrorKind.unsupported, description);
  }
  return MicrophoneException(MicrophoneErrorKind.failed, description);
}

MicrophoneRecorder createMicrophoneRecorder() =>
    const BrowserMicrophoneRecorder();
