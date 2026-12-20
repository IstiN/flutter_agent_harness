// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:js_interop';

import 'package:web/web.dart' as web;

final Map<int, web.HTMLVideoElement> _elements = {};
bool _listenerInstalled = false;

void _ensureListener() {
  if (_listenerInstalled) return;
  _listenerInstalled = true;
  web.document.addEventListener(
    'fullscreenchange',
    ((web.Event _) {
      for (final element in _elements.values) {
        if (!identical(web.document.fullscreenElement, element)) {
          element.controls = false;
        }
      }
    }).toJS,
  );
}

web.HTMLVideoElement? _elementFor(int textureId) {
  final node = web.document.getElementById('videoElement-$textureId');
  return node is web.HTMLVideoElement ? node : null;
}

Future<bool> enterVideoFullscreen(int textureId) async {
  final element = _elementFor(textureId);
  if (element == null) return false;
  _elements[textureId] = element;
  _ensureListener();
  element.controls = true;
  try {
    await element.requestFullscreen().toDart;
    return true;
  } on Object {
    element.controls = false;
    return false;
  }
}

Future<void> exitVideoFullscreen(int textureId) async {
  if (web.document.fullscreenElement == null) return;
  try {
    await web.document.exitFullscreen().toDart;
  } on Object {
    // ESC already exited the browser fullscreen.
  }
}

bool isVideoFullscreen(int textureId) {
  final element = _elementFor(textureId);
  return element != null &&
      web.document.fullscreenElement != null &&
      identical(web.document.fullscreenElement, element);
}
