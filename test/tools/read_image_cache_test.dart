import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:image/image.dart';
import 'package:test/test.dart';

/// gh-2645 ask 4 — an agent that re-reads the same image (multiple tool
/// calls over one photo) must not re-decode (or re-read) the full file
/// each time: the read tool caches the processed inline payload keyed by
/// path + mtime + size, and a hit serves the cached payload without
/// touching the pipeline.
final class _CountingExecutor implements ImagePipelineExecutor {
  int calls = 0;
  final _inline = const InlineImagePipelineExecutor();

  @override
  Future<InlineImageResult> run(ImagePipelineJob job) async {
    calls++;
    return _inline.run(job);
  }
}

Uint8List _makePng(int width, int height, [int r = 255]) {
  final img = Image(width: width, height: height)..getPixel(0, 0).r = r;
  return Uint8List.fromList(encodePng(img));
}

void main() {
  late MemoryExecutionEnv env;
  late _CountingExecutor executor;
  late AgentTool tool; // ONE instance — the cache lives per tool/session.

  setUp(() {
    env = MemoryExecutionEnv();
    executor = _CountingExecutor();
    tool = readFileTool(env);
  });

  Future<ToolExecutionResult> read(String path) =>
      tool.execute({'path': path}, null, null);

  test('the second read of an unchanged image skips the decode', () async {
    await env.writeBinaryFile('/work/photo.png', _makePng(300, 200));
    env.setMtime('/work/photo.png', 1000);
    final previous = imagePipelineExecutor;
    imagePipelineExecutor = executor;
    try {
      final first = await read('/work/photo.png');
      final second = await read('/work/photo.png');
      expect(executor.calls, 1, reason: 'the cached hit must not re-decode');
      expect(
        second.content.whereType<ImageContent>().single.data,
        first.content.whereType<ImageContent>().single.data,
      );
    } finally {
      imagePipelineExecutor = previous;
    }
  });

  test('a changed mtime re-decodes (cache invalidated)', () async {
    await env.writeBinaryFile('/work/photo.png', _makePng(300, 200));
    env.setMtime('/work/photo.png', 1000);
    final previous = imagePipelineExecutor;
    imagePipelineExecutor = executor;
    try {
      await read('/work/photo.png');
      await env.writeBinaryFile('/work/photo.png', _makePng(400, 100, 120));
      env.setMtime('/work/photo.png', 2000);
      final second = await read('/work/photo.png');
      expect(executor.calls, 2, reason: 'new mtime is a cache miss');
      expect(second.content.whereType<ImageContent>().single.data, isNotEmpty);
    } finally {
      imagePipelineExecutor = previous;
    }
  });

  test('text reads are unaffected by the image cache', () async {
    await env.writeFile('/work/notes.txt', 'hello');
    final first = await read('/work/notes.txt');
    final second = await read('/work/notes.txt');
    expect(
      second.content.whereType<TextContent>().single.text,
      first.content.whereType<TextContent>().single.text,
    );
  });
}
