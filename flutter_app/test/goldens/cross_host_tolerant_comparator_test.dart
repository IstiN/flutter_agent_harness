// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a BSD-style license found in the
// LICENSE file in the root directory of this source tree.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'golden_test_helper.dart';

/// Unit pins for [CrossHostTolerantComparator] — the cross-host golden
/// acceptance budget shared by suites whose hosts rasterize sub-visibly
/// differently (see panels_golden_test.dart for the 0.94% measurement, and
/// PR #2804's CI run for two more macOS-host samples: 0.06% and 0.12% on
/// freshly regenerated session_search baselines that the strict default
/// comparator rejected).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const frame = Size(100, 100); // 10,000 px → 0.1% = 10 px, 2% = 200 px.

  /// Encodes a solid-white frame with optional red strips as PNG bytes.
  Future<Uint8List> encodeFrame({int strips = 0, int stripHeight = 1}) async {
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    canvas.drawPaint(Paint()..color = Colors.white);
    final red = Paint()..color = Colors.red;
    for (var i = 0; i < strips; i++) {
      canvas.drawRect(
        Rect.fromLTWH(i * 10.0, 0, 10.0, stripHeight.toDouble()),
        red,
      );
    }
    final image = await rec.endRecording().toImage(
      frame.width.round(),
      frame.height.round(),
    );
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    return bytes!.buffer.asUint8List();
  }

  test('accepts the exact baseline (0% drift)', () async {
    final bytes = await encodeFrame();
    final dir = await Directory.systemTemp.createTemp('gh2803_golden_');
    addTearDown(() => dir.delete(recursive: true));
    File('${dir.path}/base.png').writeAsBytesSync(bytes);
    final c = CrossHostTolerantComparator(Uri.directory(dir.path));
    expect(await c.compare(bytes, Uri.parse('base.png')), isTrue);
  });

  test('accepts drift at the measured cross-host scale (0.1%)', () async {
    final base = await encodeFrame();
    final variant = await encodeFrame(strips: 1); // 10 px = 0.1%.
    final dir = await Directory.systemTemp.createTemp('gh2803_golden_');
    addTearDown(() => dir.delete(recursive: true));
    File('${dir.path}/base.png').writeAsBytesSync(base);
    final c = CrossHostTolerantComparator(Uri.directory(dir.path));
    expect(await c.compare(variant, Uri.parse('base.png')), isTrue);
  });

  test('rejects drift beyond the budget (2% > 1.5%)', () async {
    final base = await encodeFrame();
    final variant = await encodeFrame(strips: 20, stripHeight: 10); // 2%.
    final dir = await Directory.systemTemp.createTemp('gh2803_golden_');
    addTearDown(() => dir.delete(recursive: true));
    File('${dir.path}/base.png').writeAsBytesSync(base);
    final c = CrossHostTolerantComparator(Uri.directory(dir.path));
    await expectLater(
      c.compare(variant, Uri.parse('base.png')),
      throwsA(isA<FlutterError>()),
    );
  });

  test('budget stays at the panels calibration (1.5%)', () {
    expect(CrossHostTolerantComparator.maxDiffPercent, 0.015);
  });
}
