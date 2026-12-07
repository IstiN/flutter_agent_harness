// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

/// The Files-surface «Sign in to sync» affordance (gh-2657): rendered by
/// the drive area while the sync wiring awaits an account identity.
/// Today's rendering was nothing at all — the user could not tell why no
/// file ever synced. The [onSignIn] action is the product's reachable
/// sign-in path: the host sign-in URL on host-only channels, the
/// connection settings elsewhere.
final class DriveSignInPrompt extends StatelessWidget {
  const DriveSignInPrompt({required this.onSignIn, super.key});

  /// The reachable sign-in action (never null in practice; null hides the
  /// button and keeps the truthful hint).
  final VoidCallback? onSignIn;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = FahColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          key: const ValueKey('driveSignInPrompt'),
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_shared_outlined, size: 40, color: colors.dim),
            const SizedBox(height: 12),
            Text(
              l10n.driveSignInPrompt,
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.dim, fontSize: 13),
            ),
            const SizedBox(height: 16),
            if (onSignIn != null)
              FaButton(
                key: const ValueKey('driveSignInPromptAction'),
                label: l10n.driveSignInPromptAction,
                onPressed: onSignIn,
              ),
          ],
        ),
      ),
    );
  }
}
