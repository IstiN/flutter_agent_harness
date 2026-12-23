// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/agent_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('widgetMarkerAnchorIndex anchors after the widget tool row', () {
    final rows = [
      FahChatMessage(role: 'user', content: 'draw it'),
      FahChatMessage(role: 'tool', content: 'created (widget w1) tile'),
      FahChatMessage(role: 'assistant', content: 'done'),
    ];
    expect(widgetMarkerAnchorIndex(rows, widgetId: 'w1', fallback: 99), 2);
  });

  test('widgetMarkerAnchorIndex falls back to the clamped legacy count', () {
    final rows = [
      FahChatMessage(role: 'user', content: 'hello'),
      FahChatMessage(role: 'assistant', content: 'world'),
    ];
    expect(widgetMarkerAnchorIndex(rows, widgetId: 'w1', fallback: 5), 2);
    expect(widgetMarkerAnchorIndex(rows, widgetId: 'w1', fallback: 1), 1);
  });
}
