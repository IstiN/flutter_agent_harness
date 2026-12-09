// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:test/test.dart';

import '../bin/fah_connector_catalog.dart';

/// gh-2721 review: the App Group catalog decision must be a pure, tested
/// helper — a blocked container means "live sessions only", never the
/// fallback store's stale catalog.
void main() {
  test('blocked App Group (different resolved root) disables the catalog', () {
    expect(
      connectorCatalogBlocked(
        appGroupRoot: '/group/fa/sessions',
        sessionRoot: '/home/u/.fah/sessions',
      ),
      isTrue,
    );
  });

  test('healthy App Group (resolved root matches) keeps the catalog', () {
    expect(
      connectorCatalogBlocked(
        appGroupRoot: '/group/fa/sessions',
        sessionRoot: '/group/fa/sessions',
      ),
      isFalse,
    );
  });

  test('no App Group (off macOS / unmaterialized) keeps the catalog', () {
    expect(
      connectorCatalogBlocked(
        appGroupRoot: null,
        sessionRoot: '/home/u/.fah/sessions',
      ),
      isFalse,
    );
  });
}
