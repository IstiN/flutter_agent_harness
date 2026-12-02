// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import '../platform_http_client.dart';
import 'drive_panel_controller.dart';

/// Builds the config-declared drive provider from a parsed product profile
/// (gh-2573). Returns null for stock Fa / profiles without a usable
/// `drive:` block — zero drive UI, zero new network calls (AC6).
///
/// [tokenProvider] supplies the app's existing first-party session token
/// (the same one platform/chat calls carry); it stays injectable so hosts
/// can wire their session store and tests can fake it.
HttpRemoteDriveProvider? createDriveProvider(
  FaProductConfig productConfig, {
  required Future<String?> Function() tokenProvider,
  http.Client? client,
}) {
  final config = productConfig.driveConfig;
  if (config == null) return null;
  return HttpRemoteDriveProvider(
    config: config,
    client: client ?? createPlatformHttpClient(),
    tokenProvider: tokenProvider,
  );
}

/// Builds the drive panel controller for a product, or null when the
/// drive feature is absent (stock Fa) — the app shell checks
/// [FaProductConfig.driveEnabled] before mounting the slot.
DrivePanelController? createDrivePanelController(
  FaProductConfig productConfig, {
  required Future<String?> Function() tokenProvider,
  http.Client? client,
}) {
  if (!productConfig.driveEnabled) return null;
  final provider = createDriveProvider(
    productConfig,
    tokenProvider: tokenProvider,
    client: client,
  );
  if (provider == null) return null;
  return DrivePanelController(provider: provider);
}
