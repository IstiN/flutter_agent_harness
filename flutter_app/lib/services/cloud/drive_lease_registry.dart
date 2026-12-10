/// Where the session lease store for web gets its drive provider.
///
/// Web cannot rename atomically, so `FileSessionLeaseStore` cannot enforce
/// ownership there. The session managers are constructed before the drive
/// extension registers, so the store is created once with a LATE-BOUND
/// provider and the wiring publishes the real provider here as soon as the
/// registration lands. Until then every lease call fails open — the app
/// behaves exactly as it does today.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'drive_session_lease_store.dart';

final class DriveLeaseRegistry {
  DriveLeaseRegistry._();

  static RemoteDriveProvider? _provider;

  /// The live drive provider (null until the extension registers).
  static RemoteDriveProvider? get provider => _provider;

  /// Publishes the provider once the drive stack is built; null again on
  /// sign-out / dispose.
  static set provider(RemoteDriveProvider? value) => _provider = value;

  /// The single late-bound lease store every web session manager uses.
  static final DriveSessionLeaseStore store = DriveSessionLeaseStore(
    provider: () => _provider,
  );
}
