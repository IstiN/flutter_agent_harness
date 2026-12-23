// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/apps/js_app_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('finishJsAppNode wraps flChart with height and/or width', () {
    final heightOnly = finishJsAppNode(const {
      'type': 'flChart',
      'height': 190,
    }, const SizedBox.shrink());
    expect(heightOnly, isA<SizedBox>());
    expect((heightOnly as SizedBox).height, 190);
    expect(heightOnly.width, isNull);

    final widthOnly = finishJsAppNode(const {
      'type': 'flChart',
      'width': 240,
    }, const SizedBox.shrink());
    expect(widthOnly, isA<SizedBox>());
    expect((widthOnly as SizedBox).width, 240);
    expect(widthOnly.height, isNull);

    final both = finishJsAppNode(const {
      'type': 'flChart',
      'width': 120,
      'height': 80,
    }, const SizedBox.shrink());
    expect((both as SizedBox).width, 120);
    expect(both.height, 80);
  });

  test('finishJsAppNode leaves unsized charts and plain nodes untouched', () {
    const built = SizedBox.shrink();
    expect(finishJsAppNode(const {'type': 'flChart'}, built), same(built));
    expect(finishJsAppNode(const {'type': 'text'}, built), same(built));
    expect(finishJsAppNode(const {'type': 'row'}, built), same(built));
  });

  test('finishJsAppNode stretches a Row through the row finisher', () {
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: const [SizedBox(width: 10)],
    );
    final wrapped = finishJsAppNode(const {'type': 'row'}, row);
    expect(wrapped, isA<LayoutBuilder>());
  });
}
