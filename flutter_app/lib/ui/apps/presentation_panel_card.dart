// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

/// The single desktop substrate for docked Apps and Files presentations.
///
/// Eight-point floating margins and one clipped, pack-aware surface match the
/// messenger's clean panels. Phone presentations bypass this widget entirely;
/// their app canvas remains full-bleed.
final class FaPresentationPanelCard extends StatelessWidget {
  const FaPresentationPanelCard({
    super.key,
    required this.cardKey,
    required this.child,
    this.contentPadding = EdgeInsets.zero,
  });

  /// Key retained on the real surface/decorated card for geometry tests.
  final Key cardKey;
  final Widget child;
  final EdgeInsetsGeometry contentPadding;

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    final contentInset = tokens.direction == FaVisualDirection.glass
        ? const EdgeInsets.all(1)
        : EdgeInsets.zero;
    return ColoredBox(
      color: colors.bg,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: FaSurface(
          key: cardKey,
          glass: true,
          useBackdropGroup: true,
          color: colors.bg,
          borderSide: BorderSide(color: tokens.hairline),
          borderRadius: BorderRadius.circular(18),
          // Preserve the old glass frame's content geometry inside the one
          // remaining surface; opaque directions never had that extra inset.
          padding: contentPadding.add(contentInset),
          child: child,
        ),
      ),
    );
  }
}
