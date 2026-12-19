import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/web_camera_capture.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeCameraSession implements FaWebCameraSession {
  final ended = StreamController<void>.broadcast();
  final jpeg = Uint8List.fromList(const [0xFF, 0xD8, 0xFF, 0xD9]);
  var disposeCalls = 0;
  Object? captureError;

  @override
  Stream<void> get onEnded => ended.stream;

  @override
  Widget buildPreview(BuildContext context) => const SizedBox.expand();

  @override
  Future<FaChatUploadFile> captureJpeg() async {
    if (captureError != null) throw captureError!;
    return (name: 'camera-test.jpg', bytes: jpeg, mimeType: 'image/jpeg');
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await ended.close();
  }
}

Future<List<FaChatUploadFile>?> _open(
  WidgetTester tester,
  FaWebCameraSessionFactory factory,
) async {
  List<FaChatUploadFile>? result;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            result = await showWebCameraCapture(
              context,
              sessionFactory: factory,
            );
          },
          child: const Text('Open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return result;
}

Future<void> _flush(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 10)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('capture returns a JPEG upload and stops the session', (
    tester,
  ) async {
    final session = _FakeCameraSession();
    List<FaChatUploadFile>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showWebCameraCapture(
                context,
                sessionFactory: () async => session,
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('faWebCameraPreview')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('faWebCameraCaptureButton')));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pumpAndSettle();

    expect(result!.single.name, 'camera-test.jpg');
    expect(result!.single.mimeType, 'image/jpeg');
    expect(result!.single.bytes, session.jpeg);
    expect(session.disposeCalls, 1);
  });

  testWidgets('cancel stops the session without returning a file', (
    tester,
  ) async {
    final session = _FakeCameraSession();
    await _open(tester, () async => session);
    await tester.tap(find.byKey(const ValueKey('faWebCameraCancelButton')));
    await _flush(tester);
    expect(session.disposeCalls, 1);
    expect(find.byKey(const ValueKey('faWebCameraDialog')), findsNothing);
  });

  testWidgets('route disposal and track-ended both clean up', (tester) async {
    final disposed = _FakeCameraSession();
    await _open(tester, () async => disposed);
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester);
    expect(disposed.disposeCalls, 1);

    final ended = _FakeCameraSession();
    await _open(tester, () async => ended);
    ended.ended.add(null);
    await _flush(tester);
    expect(ended.disposeCalls, 1);
    expect(find.textContaining('camera stream ended'), findsOneWidget);
  });

  testWidgets(
    'permission/no-device/read errors stay actionable and cancel cleans up',
    (tester) async {
      await _open(
        tester,
        () async => throw StateError(
          'No camera was found. Connect a camera and try again.',
        ),
      );
      expect(find.textContaining('No camera was found'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('faWebCameraCancelButton')));
      await _flush(tester);

      final session = _FakeCameraSession()
        ..captureError = StateError('read failed');
      await _open(tester, () async => session);
      await tester.tap(find.byKey(const ValueKey('faWebCameraCaptureButton')));
      await _flush(tester);
      expect(find.textContaining('read failed'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('faWebCameraCancelButton')));
      await _flush(tester);
      expect(session.disposeCalls, 1);
    },
  );

  testWidgets('non-state camera errors map to actionable browser messages', (
    tester,
  ) async {
    final cases = <(String, String)>[
      ('NotAllowedError', 'permission was denied'),
      ('NotFoundError', 'No camera was found'),
      ('NotReadableError', 'could not be read'),
      ('weird-browser-error', 'weird-browser-error'),
    ];
    for (final (raw, expected) in cases) {
      await _open(tester, () async => throw Exception(raw));
      expect(find.textContaining(expected), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('faWebCameraCancelButton')));
      await _flush(tester);
    }
  });
}
