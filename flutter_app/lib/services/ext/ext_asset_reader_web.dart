// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web build of the staged-extension asset reader (gh-2608): a `fetch` of
/// the same-origin static file the product build published (relative to
/// the shell's base href). Anything but a 200 reads as "absent" — a 404
/// index simply stages no extensions; a network failure never crashes
/// boot (the caller treats every miss as "not staged").
library;

import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Reads one staged asset; `null` on any miss (404, network error).
Future<String?> readStagedExtAsset(String path) async {
  try {
    final response =
        await (web.window.fetch(path.toJS) as JSPromise).toDart as web.Response;
    if (response.status != 200) return null;
    return (await response.text().toDart).toDart;
  } on Object {
    return null;
  }
}
