// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:fa/services/web_camera_types.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

typedef FaWebCameraFrameCapture =
    Uint8List Function(web.HTMLVideoElement video);

Future<FaWebCameraSession> createWebCameraSession() async {
  web.MediaStream? stream;
  web.HTMLVideoElement? video;
  try {
    if (!web.window.isSecureContext) {
      throw StateError('Camera capture requires HTTPS (or localhost).');
    }
    if (!web.window.navigator.has('mediaDevices')) {
      throw StateError('This browser does not provide camera access.');
    }
    stream = await web.window.navigator.mediaDevices
        .getUserMedia(
          web.MediaStreamConstraints(video: true.toJS, audio: false.toJS),
        )
        .toDart;
    video = web.HTMLVideoElement()
      ..autoplay = true
      ..muted = true
      ..playsInline = true
      ..srcObject = stream;
    await video.play().toDart;
    return BrowserWebCameraSession(stream: stream, video: video);
  } on Object catch (error) {
    _stopCameraTracks(stream);
    try {
      video?.pause();
      video?.srcObject = null;
    } on Object {
      // Track cleanup above is still the required terminal action.
    }
    final text = error.toString();
    if (text.contains('NotAllowedError') || text.contains('SecurityError')) {
      throw StateError(
        'Camera permission was denied. Allow camera access for this site in the browser and use HTTPS.',
      );
    }
    if (text.contains('NotFoundError') || text.contains('DevicesNotFound')) {
      throw StateError('No camera was found. Connect a camera and try again.');
    }
    if (text.contains('NotReadableError') || text.contains('AbortError')) {
      throw StateError(
        'The camera could not be read. Close other camera apps and try again.',
      );
    }
    rethrow;
  }
}

int _nextCameraView = 0;

/// Real package:web session. [captureFrame] is an injectable codec boundary
/// for browser fixture tests; production uses the canvas JPEG encoder below.
final class BrowserWebCameraSession implements FaWebCameraSession {
  BrowserWebCameraSession({
    required web.MediaStream stream,
    required web.HTMLVideoElement video,
    FaWebCameraFrameCapture? captureFrame,
  }) : _stream = stream,
       _video = video,
       _captureFrame = captureFrame ?? _canvasJpeg,
       _viewType = 'fah-web-camera-${_nextCameraView++}' {
    try {
      for (final track in _stream.getTracks().toDart) {
        track.onended = (web.Event event) {
          if (!_ended.isClosed) _ended.add(null);
          unawaited(dispose());
        }.toJS;
      }
    } on Object {
      unawaited(dispose());
      rethrow;
    }
    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int viewId) => _video,
    );
  }

  final web.MediaStream _stream;
  final web.HTMLVideoElement _video;
  final FaWebCameraFrameCapture _captureFrame;
  final String _viewType;
  final StreamController<void> _ended = StreamController<void>.broadcast();
  Future<void>? _disposal;

  @override
  Widget buildPreview(BuildContext context) =>
      HtmlElementView(viewType: _viewType);

  @override
  Stream<void> get onEnded => _ended.stream;

  @override
  Future<FaChatUploadFile> captureJpeg() async {
    if (_disposal != null) throw StateError('The camera is no longer active.');
    final bytes = _captureFrame(_video);
    if (bytes.isEmpty) throw StateError('The captured JPEG was empty.');
    return (
      name: 'camera-${DateTime.now().millisecondsSinceEpoch}.jpg',
      bytes: bytes,
      mimeType: 'image/jpeg',
    );
  }

  @override
  Future<void> dispose() {
    return _disposal ??= () async {
      try {
        _video.pause();
        _video.srcObject = null;
      } on Object {
        // Continue with every track even if detaching the video fails.
      }
      _stopCameraTracks(_stream);
      if (!_ended.isClosed) await _ended.close();
    }();
  }
}

Uint8List _canvasJpeg(web.HTMLVideoElement video) {
  try {
    if (video.readyState < web.HTMLMediaElement.HAVE_CURRENT_DATA ||
        video.videoWidth <= 0 ||
        video.videoHeight <= 0) {
      throw StateError('The camera has not produced a readable frame yet.');
    }
    final canvas = web.HTMLCanvasElement()
      ..width = video.videoWidth
      ..height = video.videoHeight;
    final context = canvas.getContext('2d');
    if (context == null) {
      throw StateError('This browser cannot encode a camera frame.');
    }
    // The requested 2D context is guaranteed by the canvas API. Calling the
    // method through JS interop avoids an always-true JS-type runtime check
    // (and keeps this module Wasm-compatible).
    final dx = 0.toJS;
    final dy = 0.toJS;
    context.callMethod('drawImage'.toJS, video, dx, dy);
    final dataUrl = canvas.toDataURL('image/jpeg', 0.92.toJS);
    const prefix = 'data:image/jpeg;base64,';
    if (!dataUrl.startsWith(prefix)) {
      throw StateError('This browser could not encode the frame as JPEG.');
    }
    return Uint8List.fromList(base64Decode(dataUrl.substring(prefix.length)));
  } on StateError {
    rethrow;
  } on Object catch (error) {
    throw StateError('Could not read the camera frame: $error');
  }
}

void _stopCameraTracks(web.MediaStream? stream) {
  if (stream == null) return;
  final List<web.MediaStreamTrack> tracks;
  try {
    tracks = stream.getTracks().toDart;
  } on Object {
    return;
  }
  for (final track in tracks) {
    try {
      track.onended = null;
    } on Object {
      // A detached handler must not prevent stop() below.
    }
    try {
      track.stop();
    } on Object {
      // A failed track must not prevent the remaining tracks stopping.
    }
  }
}
