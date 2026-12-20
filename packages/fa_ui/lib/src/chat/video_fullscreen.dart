// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Browser-native fullscreen for the web `<video>` element behind a
/// `video_player` texture (falls back to a Flutter route elsewhere).
library;

export 'video_fullscreen_stub.dart'
    if (dart.library.html) 'video_fullscreen_web.dart';
