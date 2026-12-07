// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

/// Native save (gh-2573 drive panel): the system save dialog
/// (file_selector), then the bytes. False = the user cancelled.
Future<bool> saveDriveFile(String name, List<int> bytes) async {
  final location = await getSaveLocation(suggestedName: name);
  if (location == null) return false;
  await XFile.fromData(
    Uint8List.fromList(bytes),
    name: name,
  ).saveTo(location.path);
  return true;
}
