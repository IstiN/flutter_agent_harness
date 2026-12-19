// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/web_camera_capture_stub.dart'
    if (dart.library.html) 'package:fa/services/web_camera_capture_web.dart';
import 'package:fa/services/web_camera_types.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

export 'package:fa/services/web_camera_types.dart';

/// Opens the web-only camera flow. The session factory is injectable: tests
/// exercise the complete dialog and cleanup contract without a real device.
Future<List<FaChatUploadFile>> showWebCameraCapture(
  BuildContext context, {
  FaWebCameraSessionFactory? sessionFactory,
}) async {
  final files = await showDialog<List<FaChatUploadFile>>(
    context: context,
    builder: (_) => FaWebCameraCaptureDialog(
      sessionFactory: sessionFactory ?? createWebCameraSession,
    ),
  );
  return files ?? const [];
}

class FaWebCameraCaptureDialog extends StatefulWidget {
  const FaWebCameraCaptureDialog({super.key, required this.sessionFactory});

  final FaWebCameraSessionFactory sessionFactory;

  @override
  State<FaWebCameraCaptureDialog> createState() =>
      _FaWebCameraCaptureDialogState();
}

class _FaWebCameraCaptureDialogState extends State<FaWebCameraCaptureDialog> {
  FaWebCameraSession? _session;
  StreamSubscription<void>? _endedSubscription;
  Future<void>? _cleanup;
  String? _error;
  bool _opening = true;
  bool _capturing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      final session = await widget.sessionFactory();
      if (!mounted) {
        await session.dispose();
        return;
      }
      _session = session;
      _endedSubscription = session.onEnded.listen((_) {
        if (!mounted) return;
        setState(
          () => _error = 'The camera stream ended. Reopen Camera to try again.',
        );
        unawaited(_disposeSession());
      });
      setState(() => _opening = false);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _opening = false;
          _error = _cameraError(error);
        });
      }
    }
  }

  String _cameraError(Object error) {
    if (error is StateError) return error.message.toString();
    final text = error.toString();
    if (text.contains('NotAllowedError') || text.contains('SecurityError')) {
      return 'Camera permission was denied. Allow camera access for this site in the browser and use HTTPS.';
    }
    if (text.contains('NotFoundError') || text.contains('DevicesNotFound')) {
      return 'No camera was found. Connect a camera and try again.';
    }
    if (text.contains('NotReadableError') || text.contains('AbortError')) {
      return 'The camera could not be read. Close other camera apps and try again.';
    }
    return text;
  }

  Future<void> _disposeSession() {
    return _cleanup ??= () async {
      await _endedSubscription?.cancel();
      final session = _session;
      _session = null;
      if (session != null) await session.dispose();
    }();
  }

  Future<void> _cancel() async {
    await _disposeSession();
    if (mounted) Navigator.of(context).pop(const <FaChatUploadFile>[]);
  }

  Future<void> _capture() async {
    final session = _session;
    if (session == null || _capturing) return;
    setState(() {
      _capturing = true;
      _error = null;
    });
    try {
      final file = await session.captureJpeg();
      await _disposeSession();
      if (mounted) Navigator.of(context).pop([file]);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _capturing = false;
          _error = 'Could not capture the camera frame: ${_cameraError(error)}';
        });
      }
    }
  }

  @override
  void dispose() {
    unawaited(_disposeSession());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return AlertDialog(
      key: const ValueKey('faWebCameraDialog'),
      title: Text(context.l10n.chatCamera),
      content: SizedBox(
        width: 640,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AspectRatio(
                aspectRatio: 16 / 9,
                child: DecoratedBox(
                  decoration: const BoxDecoration(color: Colors.black),
                  child: _opening
                      ? const Center(child: CircularProgressIndicator())
                      : session == null
                      ? const Center(
                          child: Icon(Icons.videocam_off, color: Colors.white),
                        )
                      : KeyedSubtree(
                          key: const ValueKey('faWebCameraPreview'),
                          child: session.buildPreview(context),
                        ),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error!,
                    key: const ValueKey('faWebCameraError'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('faWebCameraCancelButton'),
          onPressed: _capturing ? null : _cancel,
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton.icon(
          key: const ValueKey('faWebCameraCaptureButton'),
          onPressed: session == null || _error != null || _capturing
              ? null
              : _capture,
          icon: const Icon(Icons.photo_camera),
          label: Text(_capturing ? 'Capturing…' : 'Capture photo'),
        ),
      ],
    );
  }
}
