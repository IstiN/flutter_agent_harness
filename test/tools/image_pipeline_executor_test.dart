import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:image/image.dart';
import 'package:test/test.dart';

Uint8List _makePng([int width = 2, int height = 2]) {
  final img = Image(width: width, height: height)..getPixel(0, 0).r = 255;
  return Uint8List.fromList(encodePng(img));
}

http.Client _fakeVisionClient(String content) {
  return http_testing.MockClient.streaming((request, bodyStream) async {
    final payload = jsonEncode({
      'id': 'chatcmpl-test',
      'object': 'chat.completion.chunk',
      'created': 1234567890,
      'model': 'gpt-4o',
      'choices': [
        {
          'index': 0,
          'delta': {'role': 'assistant', 'content': content},
          'finish_reason': null,
        },
      ],
    });
    final done = jsonEncode({
      'id': 'chatcmpl-test',
      'object': 'chat.completion.chunk',
      'created': 1234567890,
      'model': 'gpt-4o',
      'choices': [
        {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
      ],
    });
    final sse = Stream.fromIterable(['data: $payload\n\n', 'data: $done\n\n']);
    return http.StreamedResponse(
      sse.transform(utf8.encoder),
      200,
      headers: {'content-type': 'text/event-stream'},
    );
  });
}

/// A fake executor that records the jobs it was handed and returns a
/// canned payload — proves the tools consult the injected seam.
final class _RecordingExecutor implements ImagePipelineExecutor {
  final jobs = <ImagePipelineJob>[];

  @override
  Future<InlineImageResult> run(ImagePipelineJob job) {
    jobs.add(job);
    return Future.value(
      InlineImageResult(
        mimeType: 'image/png',
        base64: 'canned',
        width: 2,
        height: 2,
        resized: false,
        outputWidth: 2,
        outputHeight: 2,
      ),
    );
  }
}

void main() {
  group('inline pipeline executor parity', () {
    final executor = const InlineImagePipelineExecutor();

    test('process job matches a direct processImage call', () async {
      final bytes = _makePng(3000, 2000);
      final direct = processImage(bytes, ImageFormat.png);
      final viaExecutor = await executor.run(
        ProcessImageJob(
          bytes: bytes,
          format: ImageFormat.png,
          maxDimension: defaultImageMaxDimension,
          maxBase64Bytes: defaultImageMaxBase64Bytes,
        ),
      );
      expect(viaExecutor.mimeType, direct.mimeType);
      expect(viaExecutor.base64, direct.base64);
      expect(viaExecutor.resized, direct.resized);
      expect(viaExecutor.outputWidth, direct.outputWidth);
      expect(viaExecutor.outputHeight, direct.outputHeight);
    });

    test('keep job matches a direct keepOriginalImage call', () async {
      final bytes = _makePng();
      final direct = keepOriginalImage(bytes, ImageFormat.png);
      final viaExecutor = await executor.run(
        KeepOriginalImageJob(
          bytes: bytes,
          format: ImageFormat.png,
          maxBase64Bytes: defaultImageMaxBase64Bytes,
        ),
      );
      expect(viaExecutor.base64, direct.base64);
      expect(viaExecutor.mimeType, direct.mimeType);
    });

    test('stitch job matches the direct stitch path', () async {
      final tiles = [base64Encode(_makePng()), base64Encode(_makePng())];
      final budget = 10 * 1024 * 1024;
      final decoded = [
        decodeImageOriented(base64Decode(tiles[0])),
        decodeImageOriented(base64Decode(tiles[1])),
      ];
      final composite = stitchTiles(decoded);
      final direct = base64Encode(composite);
      final viaExecutor = await executor.run(
        StitchTilesJob(tiles: tiles, maxBase64Bytes: budget),
      );
      expect(viaExecutor.base64, direct);
      expect(viaExecutor.mimeType, 'image/png');
    });
  });

  group('isolate pipeline executor (VM)', () {
    test('process job produces the inline result off-isolate', () async {
      final executor = IsolateImagePipelineExecutor();
      final bytes = _makePng(300, 200);
      final inline = const InlineImagePipelineExecutor().run(
        ProcessImageJob(
          bytes: bytes,
          format: ImageFormat.png,
          maxDimension: defaultImageMaxDimension,
          maxBase64Bytes: defaultImageMaxBase64Bytes,
        ),
      );
      final viaIsolate = await executor.run(
        ProcessImageJob(
          bytes: bytes,
          format: ImageFormat.png,
          maxDimension: defaultImageMaxDimension,
          maxBase64Bytes: defaultImageMaxBase64Bytes,
        ),
      );
      final direct = await inline;
      expect(viaIsolate.mimeType, direct.mimeType);
      expect(viaIsolate.base64, direct.base64);
      expect(viaIsolate.resized, direct.resized);
      expect(viaIsolate.outputWidth, direct.outputWidth);
      expect(viaIsolate.outputHeight, direct.outputHeight);
    });
  });

  group('ToolConcurrencyGate', () {
    test('caps concurrent holders and queues the rest', () async {
      final gate = ToolConcurrencyGate(maxPermits: 2);
      await gate.acquire();
      await gate.acquire();
      expect(gate.running, 2);

      final third = gate.acquire();
      final fourth = gate.acquire();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(gate.running, 2, reason: 'queued acquirers must not enter');
      expect(gate.waiting, 2);

      gate.release();
      await third.timeout(const Duration(seconds: 1));
      expect(gate.running, 2);
      gate.release();
      await fourth.timeout(const Duration(seconds: 1));
      gate.release();
      gate.release();
      expect(gate.running, 0);
    });
  });

  group('read tool rides the pipeline executor', () {
    late MemoryExecutionEnv env;
    setUp(() {
      env = MemoryExecutionEnv();
    });

    test('an image read consults the injected executor', () async {
      await env.writeBinaryFile('/work/huge.png', _makePng(3000, 2000));
      final fake = _RecordingExecutor();
      final previous = imagePipelineExecutor;
      imagePipelineExecutor = fake;
      try {
        final tool = readFileTool(env);
        final result = await tool.execute(
          {'path': '/work/huge.png'},
          null,
          null,
        );
        expect(fake.jobs, hasLength(1));
        expect(fake.jobs.single, isA<ProcessImageJob>());
        final image = result.content.whereType<ImageContent>().single;
        expect(image.data, 'canned');
      } finally {
        imagePipelineExecutor = previous;
      }
    });
  });

  group('inspect_image rides the pipeline executor', () {
    late MemoryExecutionEnv env;
    setUp(() {
      env = MemoryExecutionEnv();
    });

    test('inspect consults the injected executor', () async {
      await env.writeBinaryFile('/work/shot.png', _makePng());
      final fake = _RecordingExecutor();
      final previous = imagePipelineExecutor;
      imagePipelineExecutor = fake;
      try {
        final tool = inspectImageTool(
          env,
          InspectImageConfig(
            modelId: 'gpt-4o',
            apiKey: 'k',
            httpClient: _fakeVisionClient('a red square'),
          ),
        );
        final result = await tool.execute(
          {'path': '/work/shot.png'},
          null,
          null,
        );
        expect(result.content.first, isA<TextContent>());
        expect(fake.jobs, hasLength(1));
        expect(
          fake.jobs.single,
          isA<ProcessImageJob>(),
          reason: 'a small png rides the shrink ladder (process, not keep)',
        );
      } finally {
        imagePipelineExecutor = previous;
      }
    });
  });
}
