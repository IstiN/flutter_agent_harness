// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/widgets.dart';

/// Injectable browser-camera boundary. Implementations own every track in
/// their stream and must make [dispose] idempotent.
abstract interface class FaWebCameraSession {
  Widget buildPreview(BuildContext context);
  Stream<void> get onEnded;
  Future<FaChatUploadFile> captureJpeg();
  Future<void> dispose();
}

typedef FaWebCameraSessionFactory = Future<FaWebCameraSession> Function();
