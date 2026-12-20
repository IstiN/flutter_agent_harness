import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/ui/widgets/chat_composer.dart';
import 'package:fa/services/web_camera_capture.dart';
import 'package:fa_ui/fa_ui.dart' show FaChatUploadFile;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _CameraSession implements FaWebCameraSession {
  final ended = StreamController<void>.broadcast();
  var disposeCalls = 0;

  @override
  Stream<void> get onEnded => ended.stream;

  @override
  Widget buildPreview(BuildContext context) => const SizedBox.expand();

  @override
  Future<FaChatUploadFile> captureJpeg() async => (
    name: 'browser-photo.jpg',
    bytes: Uint8List.fromList(const [0xFF, 0xD8, 0xFF, 0xD9]),
    mimeType: 'image/jpeg',
  );

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await ended.close();
  }
}

StreamFunction _response() => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  stream.end();
  return stream;
};

void main() {
  testWidgets('web Camera bypasses ImagePicker and stages the JPEG chip', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final service = AgentService(
      agent: Agent(
        model: Model(
          id: 'test',
          api: 'test',
          provider: 'test',
          baseUrl: 'https://example.com',
          contextWindow: 1000,
          maxTokens: 100,
        ),
        systemPrompt: 'test',
        streamFunction: _response(),
        toolRegistry: ToolRegistry(const []),
      ),
      env: env,
      sessionsRoot: '/sessions',
    );
    addTearDown(service.dispose);
    await service.initialize();
    final camera = _CameraSession();
    var imagePickerCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatComposer(
            service: service,
            imagePickerFactory: () {
              imagePickerCalls++;
              throw StateError('ImagePicker must not handle web Camera');
            },
            webCameraSessionFactory: () async => camera,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('faChatComposerAttachButton')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Camera'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('faWebCameraCaptureButton')));
    await tester.pumpAndSettle();

    expect(imagePickerCalls, 0);
    expect(camera.disposeCalls, 1);
    expect(find.text('browser-photo.jpg'), findsOneWidget);
  }, skip: !kIsWeb);
}
