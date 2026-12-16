// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/agent_service_office_readiness.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart' as faui;
import 'package:flutter/material.dart';

/// The settings "Tools" section (issue #19 AC4/AC17): one row per known
/// tool id with a live switch. Toggling calls
/// [AgentService.setToolEnabled], which re-applies the availability
/// resolution to the running agent — the tool list and prompt update
/// without a restart, and the choice persists via `ToolsAvailabilityStore`.
///
/// Rows for ids the app cannot wire stay disabled and show the
/// capability's reason: config can only turn present tools off.
class ToolsAvailabilitySection extends StatelessWidget {
  const ToolsAvailabilitySection({super.key, required this.service});

  /// The agent service carrying (and persisting) the tool availability.
  final AgentService service;

  /// The absent row's subtitle: the capability's reason, plus — when the
  /// absence is recoverable — the explicit Retry gesture. Today that is
  /// the Office bridge's `unavailable` state (gh-2653): the shipped note
  /// says "then Retry", so the control MUST exist (review round 2). Tapping
  /// starts ONE new bounded attempt; the service's readiness watch re-applies
  /// the row live (retrying swaps the note, ready installs the family,
  /// another failure returns the control).
  Widget? _absentSubtitle(BuildContext context, String id) {
    final availability = service.toolAvailability[id]!;
    final reason = Text(
      context.l10n.toolsAvailabilityUnavailable(availability.reason ?? ''),
    );
    if (id != officeReadinessGatedToolId ||
        !service.officeReadinessRetryAvailable) {
      return reason;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        reason,
        // The styleguide action (fa_ui, not raw Material — the gh-2462
        // material_widgets ratchet): dense ghost is the compact variant
        // for secondary surfaces.
        faui.FaButton(
          label: context.l10n.toolsAvailabilityRetry,
          variant: faui.FaButtonVariant.ghost,
          dense: true,
          onPressed: service.retryOfficeReadiness,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    // The service covers user toggles; the office readiness watch mutates
    // rows programmatically (late install, note swaps, Retry transitions)
    // and pulses separately (gh-2653 round 3) — listen to both when the
    // host is office-bound.
    final pulse = service.officeReadinessUiPulse;
    return ListenableBuilder(
      listenable: pulse == null ? service : Listenable.merge([service, pulse]),
      builder: (context, _) {
        final availability = service.toolAvailability;
        final hideUnavailable = ProductConfigScope.of(
          context,
        ).settingsHideUnavailableTools;
        final ids =
            availability.keys
                .where(
                  (id) =>
                      !hideUnavailable || availability[id]!.capabilityPresent,
                )
                .toList()
              ..sort();
        return SettingsGroup(
          // One card per section: header row inside, tool rows on the
          // card's 16pt insets with interleaved hairlines.
          header: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Row(
              children: [
                Icon(Icons.tune, size: 20, color: tokens.ink2),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        context.l10n.toolsAvailabilityTitle,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      Text(
                        context.l10n.toolsAvailabilityHint(
                          ProductConfigScope.of(context).agentName,
                        ),
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: tokens.ink2),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          children: [
            for (final id in ids)
              SettingsSwitchRow(
                value: availability[id]!.enabled,
                // Absent capabilities cannot be enabled — the hard floor.
                onChanged: availability[id]!.capabilityPresent
                    ? (enabled) =>
                          unawaited(service.setToolEnabled(id, enabled))
                    : null,
                title: Text(id),
                subtitle: availability[id]!.capabilityPresent
                    ? null
                    : _absentSubtitle(context, id),
              ),
          ],
        );
      },
    );
  }
}
