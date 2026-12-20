// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/web_camera_types.dart';

Future<FaWebCameraSession> createWebCameraSession() => Future.error(
  StateError('Camera capture is supported only in a web browser.'),
);
