// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

export 'drive_file_saver_io.dart'
    if (dart.library.html) 'drive_file_saver_web.dart';

/// Common signature both platform impls export.
typedef SaveDriveFile = Future<bool> Function(String name, List<int> bytes);
