// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:developer' as developer;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'drive_panel_controller.dart';

/// The app-level JSR drive bridge (gh-2573 v4). Host connectors register
/// through `JsrDriveBridge.registerProvider` at extension trust time; the
/// harness's reference `example-drive` extension (zero-network,
/// in-memory) registers itself HERE so the documented product example
/// works out of the box and tests have a live provider — the shape every
/// real connector copies.
final JsrDriveBridge appDriveBridge = _buildAppDriveBridge();

JsrDriveBridge _buildAppDriveBridge() {
  final bridge = JsrDriveBridge();
  ExampleDriveExtension().register(bridge);
  return bridge;
}

/// Resolves the product's drive provider by [FaDriveConfig.extensionId]
/// through the JSR drive bridge (gh-2573 v4). Returns null — and the drive
/// slot stays hidden — when the configured extension is unknown,
/// untrusted or unavailable (BR1/BR2): there is NO implicit fallback
/// backend; a logged reason explains the disable.
///
/// [credentials] is the per-connection token source ([ConnectionCredentials]):
/// the provider sees only the token of the connection it serves.
RemoteDriveProvider? createDriveProvider(
  FaProductConfig productConfig, {
  required Future<String?> Function() credentials,
  JsrDriveBridge? driveBridge,
}) {
  final config = productConfig.driveConfig;
  if (config == null) return null;
  final registration = (driveBridge ?? appDriveBridge).resolve(
    config.extensionId,
  );
  if (registration == null) {
    developer.log(
      'drive provider "${config.extensionId}" is not registered through '
      'the JSR drive bridge — the drive slot stays disabled (BR1/BR2)',
      name: 'fa.product',
      level: 900,
    );
    return null;
  }
  return JsrBridgeRemoteDriveProvider(
    registration: registration,
    credentials: credentials,
  );
}

/// Builds the drive panel controller for a product, or null when the
/// drive feature is absent (stock Fa) or its provider extension is not
/// registered — the app shell checks [FaProductConfig.driveEnabled] and
/// hides the slot on null.
///
/// [store] injects the persistent [LocalDriveStore] (IndexedDB on web,
/// files on desktop); null defaults to the in-memory reference store.
/// The content-cache budget comes from the product profile
/// (`drive.cacheBudgetBytes`, ≈200 MiB default).
DrivePanelController? createDrivePanelController(
  FaProductConfig productConfig, {
  required Future<String?> Function() credentials,
  JsrDriveBridge? driveBridge,
  LocalDriveStore? store,
}) {
  if (!productConfig.driveEnabled) return null;
  final provider = createDriveProvider(
    productConfig,
    credentials: credentials,
    driveBridge: driveBridge,
  );
  if (provider == null) return null;
  return DrivePanelController(
    provider: provider,
    store: store,
    cacheBudgetBytes: productConfig.driveConfig?.cacheBudgetBytes,
  );
}
