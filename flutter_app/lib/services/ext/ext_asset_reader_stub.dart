// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Non-web build of the staged-extension asset reader: there is no
/// same-origin asset delivery for `ext/…` off the browser, so nothing is
/// ever found (the web store stages nothing).
library;

/// Reads one staged asset; always `null` off web.
Future<String?> readStagedExtAsset(String path) async => null;
