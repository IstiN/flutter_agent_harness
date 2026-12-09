// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:meta/meta.dart';

/// True when an App Group session root exists but this process resolved a
/// different sessions root (macOS privacy protection): the connector must
/// publish LIVE sessions only instead of the fallback store's stale catalog.
///
/// Kept in its own bin helper (not `fah_util.dart`) so the CRAP ratchet can
/// score it without re-opening the large util file's legacy baseline entries.
@internal
bool connectorCatalogBlocked({
  String? appGroupRoot,
  required String sessionRoot,
}) => appGroupRoot != null && sessionRoot != appGroupRoot;
