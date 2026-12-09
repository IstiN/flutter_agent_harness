// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:io';

import 'package:meta/meta.dart';

import 'fah_util.dart' show homeDir;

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

/// Internal: the macOS App Group session root when the entitled app's
/// container exists, whether or not THIS process may access it; null off
/// macOS or before the app materialized the container. Probing must NOT
/// create the container ourselves: under a fake HOME (integration tests)
/// that would silently relocate the sessions they then read.
///
/// Lives here (not `fah_util.dart`) so the connector's path decision does
/// not re-open the legacy util file's CRAP ratchet baseline.
@internal
String? appGroupSessionsRoot() {
  if (!Platform.isMacOS) return null;
  final home = homeDir();
  final container = '$home/Library/Group Containers/group.dev.fa1.shared';
  if (!Directory(container).existsSync()) return null;
  return '$container/fa/sessions';
}
