// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Library split out of wide_layout_shell.dart (partless transition,
// gh #2546): the drive UI slot (gh-2573) — everything the shell mounts
// when the product profile enables the drive feature. Stock Fa (no
// `drive:` block, no `drive` flag) never reaches any of it — zero drive
// UI, zero network calls (AC6). Members crossing the facade boundary
// (driveRailDestinations / buildDriveArea / buildDriveSidebarBody) are
// promoted; the rest stay library-private.

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:fa/services/drive/drive_provider_factory.dart';
import 'package:fa/services/drive/drive_file_saver.dart';
import 'package:fa/services/drive/persistent_drive_store.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/upload_picker_stub.dart'
    if (dart.library.io) 'package:fa/services/upload_picker_io.dart'
    if (dart.library.html) 'package:fa/services/upload_picker_web.dart';
import 'package:fa/ui/widgets/drive_panel.dart';
import 'package:fa/ui/widgets/drive_sign_in_prompt.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:url_launcher/url_launcher.dart' as url_launcher;

import 'product_brand.dart';

import 'messenger_nav_rail.dart';
import 'wide_layout_shell.dart';
import 'wide_layout_shell_settings.dart';

typedef DrivePanelControllerUploadPickerPair = (
  DrivePanelController,
  UploadPicker,
);

/// Internal: shared across the wide_layout_shell facade files.
extension WideLayoutShellDrive on WideLayoutShellState {
  /// The wide-rail Drive destination — appended only when the product
  /// enables the feature (hidden entirely otherwise). The narrow dock is
  /// untouched: the slot is a wide-surface rail row, exactly like the
  /// gh-2567 product rail slots.
  List<MessengerRailDestination> driveRailDestinations(
    FaProductConfig product,
  ) {
    if (!product.driveEnabled) return const [];
    return [
      MessengerRailDestination(
        rowKey: const ValueKey('messengerPrimaryNav-drive'),
        icon: Icons.folder_shared_outlined,
        label: context.l10n.drivePanelTitle,
        selected: section == WideShellSection.drive,
        onTap: (_) => selectSection(WideShellSection.drive),
      ),
    ];
  }

  /// Lazy controller construction from the product scope. Returns null for
  /// products whose drive provider extension is not registered — the
  /// callers hide the slot (BR1/BR2, with the reason logged by the
  /// factory). The persistent store (the sandbox env, IndexedDB snapshot
  /// on web) resolves BEFORE the controller exists: the panel mounts only
  /// over the restart-proof substrate, never the memory fallback (the
  /// gh-2573 review fix — queued offline writes must survive reloads).
  DrivePanelController? ensureDriveController() {
    final existing = driveController;
    if (existing != null) return existing;
    if (driveControllerWarmup != null) return null; // creation in flight
    _beginDriveControllerCreation();
    return null;
  }

  /// Starts the async creation once; while it resolves the slot renders
  /// hidden (the same visual state as "provider not registered"), and the
  /// setState below reveals it when the controller exists.
  void _beginDriveControllerCreation() {
    final product = ProductConfigScope.of(context);
    if (!product.driveEnabled) return; // stock Fa — slot stays hidden
    driveControllerWarmup = _createDriveController(product);
  }

  Future<void> _createDriveController(FaProductConfig product) async {
    final store = await (widget.driveStore ?? resolvePersistentDriveStore());
    final controller = createDrivePanelController(
      product,
      // The app's network session token (memory-only per the wire
      // contract, E7): the same first-party session the platform/member
      // calls authenticate with. Null while signed out → the provider's
      // 401 surfaces as the typed unauthenticated banner, never silent
      // data loss (AC2).
      credentials: () async => widget.networkSessions?.sessionToken,
      store: store,
    );
    // gh-2608 E3: a null controller (extension not yet loaded / provider
    // not registered) must not park the slot forever — clear the warmup so
    // a later attempt re-resolves. The re-attempt is triggered by the
    // shell's `kProductExtensions` subscription (the runtime notifies when
    // the boot extension load completes — success or failure): that
    // notification rebuilds the shell and `ensureDriveController` runs
    // again. A real controller stays mounted.
    if (controller == null) {
      driveControllerWarmup = null;
      return;
    }
    if (!mounted) return;
    mountDriveController(controller);
    unawaited(controller.refresh());
  }

  /// The center surface for the Drive section (the file list + quota +
  /// banners). A disabled product never renders it: the rail row that
  /// selects the section does not exist. While the wiring awaits an
  /// identity (gh-2657) the area shows the «Sign in to sync» affordance
  /// instead of failing silently — the action is the product's reachable
  /// sign-in path: the host sign-in URL on host-only channels, the
  /// connection settings elsewhere.
  Widget buildDriveArea() {
    final controller = ensureDriveController();
    if (controller == null) {
      final product = ProductConfigScope.of(context);
      if (DriveSyncScope.maybeOf(context)?.awaitingIdentity != true) {
        return const SizedBox.shrink();
      }
      return DriveSignInPrompt(
        onSignIn: () => unawaited(_openDriveSignIn(product)),
      );
    }
    return DrivePanel(
      key: const ValueKey('drivePanel'),
      controller: controller,
      topPadding: 12,
      onUpload: () => unawaited(pickDriveUpload()),
      onDownloaded: (name, bytes) =>
          saveDriveDownload(name, bytes).then((_) => true),
      // Same helper as the prompt above: on host-only channels the panel's
      // unauthenticated banner launches the host signInUrl (the settings
      // sign-in dialog is gated behind networksVisible, false here); the
      // settings fallback stays everywhere else.
      onSignIn: () =>
          unawaited(_openDriveSignIn(ProductConfigScope.of(context))),
    );
  }

  /// Terminal auth recovery uses a FULL-TAB hand-off: the cabinet's
  /// allow-listed ?return=/agent/ takes the user through OAuth and back to
  /// this same shell, not a second tab that leaves the gate open behind it.
  Future<void> openHostSessionSignIn(FaProductConfig product) async {
    final signInUrl = product.signInUrl;
    if (signInUrl == null) return;
    try {
      await url_launcher.launchUrl(
        signInUrl,
        mode: url_launcher.LaunchMode.externalApplication,
        webOnlyWindowName: '_self',
      );
    } on Object {
      // A blocked navigation leaves the explicit gate/button in place.
    }
  }

  /// The «Sign in to sync» action: on host-only channels the host app
  /// owns authentication — the sign-in dialog is unreachable, so the
  /// action opens the profile's [FaProductConfig.signInUrl]; everywhere
  /// else it falls back to the connection settings (the same path the
  /// panel's unauthenticated banner uses).
  Future<void> _openDriveSignIn(FaProductConfig product) async {
    final signInUrl = product.signInUrl;
    if (product.hostOnlyChannels && signInUrl != null) {
      try {
        await url_launcher.launchUrl(
          signInUrl,
          mode: url_launcher.LaunchMode.externalApplication,
        );
      } on Object {
        // A blocked/failed external launch must not crash the shell; the
        // prompt stays as the affordance.
      }
      return;
    }
    await openSettings();
  }

  /// The sidebar body for the Drive section: quota summary + the sync-state
  /// legend (truthful chips only — never "saved to cloud" before commit).
  Widget buildDriveSidebarBody(double topPadding) {
    final controller = ensureDriveController();
    if (controller == null) return const SizedBox.shrink();
    final colors = FahColors.of(context);
    return ListView(
      key: const ValueKey('driveSidebarBody'),
      padding: EdgeInsets.fromLTRB(12, topPadding + 8, 12, 12),
      children: [
        if (controller.quota != null)
          Text(
            context.l10n.driveQuotaLabel(
              driveFormatSize(controller.quota!.used),
              driveFormatSize(controller.quota!.limit),
            ),
            style: TextStyle(color: colors.dim, fontSize: 11.5),
          ),
        if (controller.offline)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Icon(Icons.cloud_off_outlined, size: 14, color: colors.dim),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    context.l10n.driveOfflineBanner,
                    style: TextStyle(color: colors.dim, fontSize: 11),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 12),
        Text(
          context.l10n.drivePanelEmpty,
          style: TextStyle(color: colors.dim, fontSize: 11),
        ),
      ],
    );
  }

  /// System file picker → local-first staging into the controller outbox.
  Future<void> pickDriveUpload() async {
    final target = _resolveDriveUploadTarget();
    if (target == null) return;
    final (controller, picker) = target;
    final files = await picker.pick();
    _stagePickedDriveFiles(controller, files);
  }

  /// The controller + picker pair for an upload, or null when the drive
  /// slot is absent (no controller / no platform picker — BR1/BR2).
  DrivePanelControllerUploadPickerPair? _resolveDriveUploadTarget() {
    final controller = ensureDriveController();
    if (controller == null) return null;
    final picker = widget.uploadPicker ?? createUploadPicker();
    if (picker == null) return null;
    return (controller, picker);
  }

  /// A cancelled picker or a post-pick unmount stages nothing.
  void _stagePickedDriveFiles(
    DrivePanelController controller,
    List<UploadFile> files,
  ) {
    if (!mounted || files.isEmpty) return;
    _stageDriveUploads(controller, files);
  }

  /// Stages every picked file (local-first, persisted outbox); weird names
  /// fail fast via the harness validation instead of a doomed round trip.
  void _stageDriveUploads(
    DrivePanelController controller,
    List<UploadFile> files,
  ) {
    for (final file in files) {
      _stageDriveFile(controller, file);
    }
  }

  void _stageDriveFile(DrivePanelController controller, UploadFile file) {
    final safeName = file.name.replaceAll(RegExp(r'[/\\]'), '_');
    try {
      controller.stageUpload(DrivePaths.join('/', safeName), file.bytes);
    } on ArgumentError {
      if (mounted) {
        showFahErrorSnack(context, context.l10n.driveNameInvalid(safeName));
      }
    }
  }

  /// Persist downloaded bytes (native save dialog / browser download) and
  /// confirm truthfully — the snack only reports what already happened.
  Future<void> saveDriveDownload(String name, Uint8List bytes) async {
    final saved = await saveDriveFile(name, bytes);
    if (!mounted) return;
    if (saved) {
      showFahSnack(context, context.l10n.driveDownloadSaved(name));
    }
  }
}

/// Internal: shared across the wide_layout_shell facade files.
String driveFormatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
