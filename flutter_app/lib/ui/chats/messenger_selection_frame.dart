// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

/// The shared selected-avatar treatment for every messenger identity strip
/// (Devices, Networks, Local folders): an accent FRAME around the avatar,
/// not a separate capsule/bar beside it. The outer box keeps a constant
/// size for selected and unselected rows, so toggling selection never moves
/// the avatar inside its 70pt strip cell.
final class MessengerSelectionFrame extends StatelessWidget {
  const MessengerSelectionFrame({
    super.key,
    required this.selected,
    required this.child,
    this.selectedKey,
  });

  static const double size = 54;
  static const double borderWidth = 2;

  final bool selected;
  final Widget child;

  /// Assigned only while [selected] is true, so tests can find the one
  /// selected frame in a strip.
  final Key? selectedKey;

  @override
  Widget build(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    return Container(
      key: selected ? selectedKey : null,
      width: size,
      height: size,
      decoration: BoxDecoration(
        border: selected
            ? Border.all(color: tokens.accent, width: borderWidth)
            : null,
        borderRadius: BorderRadius.circular(15),
      ),
      child: Center(child: child),
    );
  }
}
