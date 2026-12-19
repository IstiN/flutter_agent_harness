// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Lease boot identity for the current browser tab (web) or process.
///
/// Web reloads (including forced reloads/logout round-trips) keep the same
/// `sessionStorage`, so reusing the tab id as the drive lease bootId lets a
/// reloaded tab recognize its own just-abandoned claim and reclaim it
/// immediately instead of waiting out the stale window as a foreign viewer.
/// A different tab has its own storage and still respects the live lease.
library;

export 'drive_lease_boot_id_stub.dart'
    if (dart.library.html) 'drive_lease_boot_id_web.dart';
