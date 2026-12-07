// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Reads the product build's staged extension assets (`ext/…`) for the
/// web [WebExtStore] (gh-2608). The web twin fetches same-origin static
/// files published next to the app shell; non-web builds have no such
/// delivery, so the stub never finds anything.
///
/// Conditional import (the app's `web_worker_ext_runtime` pattern): the
/// web twin compiles only where `dart.library.html` holds.
library;

export 'ext_asset_reader_stub.dart'
    if (dart.library.html) 'ext_asset_reader_web.dart';
