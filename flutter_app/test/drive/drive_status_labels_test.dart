// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations_en.dart';
import 'package:fa/ui/widgets/file_browser.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// gh-2618 review: the drive-status labels moved from a 10-arm switch
/// (CRAP 12.56 > 12.0) into a status → label data table. This pins every
/// arm — including the two NEW states (`cloudOnly`, `tooLargeForDrive`)
/// the digest flagged as uncovered — without pumping the whole browser.
void main() {
  final l10n = AppLocalizationsEn();

  test('every DriveSyncStatus resolves a non-empty localized label', () {
    for (final status in DriveSyncStatus.values) {
      final label = FileBrowser.driveStatusLabel(status, l10n);
      expect(label, isNotEmpty, reason: '${status.name} has a label');
    }
  });

  test('the two lazy-mode states carry their dedicated copy', () {
    expect(
      FileBrowser.driveStatusLabel(DriveSyncStatus.cloudOnly, l10n),
      'Cloud only',
    );
    expect(
      FileBrowser.driveStatusLabel(DriveSyncStatus.tooLargeForDrive, l10n),
      'Too large for drive',
    );
  });
}
