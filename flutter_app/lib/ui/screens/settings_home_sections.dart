import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'package:fa/services/agent_service.dart';
import 'package:fa/apps/apps_store.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/launcher_layout_store.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/services/mobile/mobile_services.dart';
import 'package:fa/ui/screens/mobile_consent_screen.dart';
import 'package:fa/ui/screens/models_settings_page.dart';
import 'package:fa/ui/screens/onboarding_screen.dart';
import 'package:fa/ui/screens/providers_section.dart';
import 'package:fa/webllm/webllm_types.dart';

import 'settings.dart';

/// Internal: shared across the settings facade files.
/// The settings "Models" row: opens the dedicated [ModelsSettingsPage]
/// (presets, chat model, task roles, the provider queue, media slots) so
/// the top level stays provider-focused.
class ModelsRow extends StatelessWidget {
  const ModelsRow({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(tokens.radiusMd),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            faui.FaModelGlyph(size: 20, color: tokens.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                context.l10n.settingsModelsGroupTitle,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: tokens.ink2),
          ],
        ),
      ),
    );
  }
}

/// The settings "Home grid" section: how many icon columns the launcher
/// home shows (Auto = 4 on narrow screens, 6 on wide). Writes the
/// `grid.columns` override into the shared [LauncherLayoutStore] — the
/// launcher listens to the same instance and reflows live.
class HomeGridSection extends StatelessWidget {
  const HomeGridSection({super.key, required this.layoutStore});

  /// The launcher's layout store (shared instance).
  final LauncherLayoutStore layoutStore;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return ListenableBuilder(
      listenable: layoutStore,
      builder: (context, _) {
        final current = layoutStore.gridColumns;
        return Row(
          children: [
            Icon(Icons.grid_view_outlined, size: 20, color: tokens.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.l10n.settingsIconsPerRow,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  Text(
                    context.l10n.settingsIconsPerRowHint,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: tokens.ink2),
                  ),
                ],
              ),
            ),
            DropdownButton<int?>(
              value: current,
              underline: const SizedBox.shrink(),
              dropdownColor: tokens.surface2,
              iconEnabledColor: tokens.ink2,
              borderRadius: BorderRadius.circular(tokens.radiusMd),
              items: [
                DropdownMenuItem<int?>(
                  child: Text(context.l10n.settingsIconsPerRowAuto),
                ),
                for (
                  var n = LauncherLayoutStore.minGridColumns;
                  n <= LauncherLayoutStore.maxGridColumns;
                  n++
                )
                  DropdownMenuItem<int?>(
                    value: n,
                    child: Text('$n'), // l10n:ignore — bare column count
                  ),
              ],
              onChanged: (value) {
                // Auto (null) carries no concrete column count to log.
                if (value != null) {
                  AppAnalytics.instance.launcherGridColumns(value);
                }
                layoutStore.setGridColumns(value);
              },
            ),
          ],
        );
      },
    );
  }
}

/// The settings "Reset apps" row: restores the widget apps to their
/// initial state — every downloaded/agent-created widget is deleted
/// TOGETHER WITH ITS DATA (`storage.json`), the bundled demos return to
/// the reference version. The confirmation dialog spells out the data
/// loss; [AppsStore.resetToFactory] does the work.
class ResetAppsSection extends StatelessWidget {
  const ResetAppsSection({super.key, required this.service, this.appsStore});

  /// The active service (its env owns the `apps/` workspace).
  final AgentService service;

  /// Injectable store (tests); defaults to one over the service env.
  final AppsStore? appsStore;

  Future<void> _confirmAndReset(BuildContext context) async {
    final l10n = context.l10n;
    final confirmed = await _showResetConfirm(context, l10n);
    if (confirmed != true || !context.mounted) return;
    await _applyFactoryReset(context, l10n);
  }

  /// The reset itself plus its done-snack (gh-1848 tier-3 split).
  Future<void> _applyFactoryReset(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    AppAnalytics.instance.widgetEvent('reset_apps');
    final store = appsStore ?? AppsStore(service.env);
    final removed = await store.resetToFactory();
    if (context.mounted) {
      faui.showFahSnack(context, l10n.settingsResetAppsDone(removed));
    }
  }

  /// The factory-reset warning dialog (gh-1848 split). A fixed content
  /// width: unconstrained, the single-sentence warning stretched the
  /// dialog to near full window width on desktop.
  Future<bool?> _showResetConfirm(BuildContext context, AppLocalizations l10n) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: faui.FaDesignTokens.of(dialogContext).surface1,
        surfaceTintColor: Colors.transparent,
        shape: settingsDialogShape(dialogContext),
        icon: Icon(
          Icons.warning_amber_rounded,
          color: faui.FaDesignTokens.of(dialogContext).danger,
        ),
        title: Text(l10n.settingsResetAppsConfirmTitle),
        content: SizedBox(
          width: 400,
          child: Text(l10n.settingsResetAppsConfirmBody),
        ),
        actions: [
          faui.FaButton(
            label: l10n.commonCancel,
            variant: faui.FaButtonVariant.ghost,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          faui.FaButton(
            label: l10n.settingsResetApps,
            variant: faui.FaButtonVariant.danger,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(Icons.restart_alt, size: 20, color: tokens.ink2),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.l10n.settingsResetApps,
                style: theme.textTheme.bodyMedium,
              ),
              Text(
                context.l10n.settingsResetAppsHint,
                style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
              ),
            ],
          ),
        ),
        faui.FaButton(
          label: context.l10n.settingsResetApps,
          variant: faui.FaButtonVariant.danger,
          onPressed: () => _confirmAndReset(context),
        ),
      ],
    );
  }
}

/// The settings "Skills access" row: whether Fa may read THIRD-PARTY agent
/// skills (`.claude`, `.github/skills`, `.codex` — instructions other tools
/// placed on this machine) from the project folder. First-party roots
/// (`.fah/skills`, `.agents/skills`) are always read. The choice persists
/// via `SkillsAccessStore` and re-discovers the prompt's skills section
/// live through [AgentService.setSkillsAccess] — same shape as the
/// approval-mode row next to it.
class SkillsAccessSection extends StatelessWidget {
  const SkillsAccessSection({super.key, required this.service});

  /// The service carrying (and persisting) the consent.
  final AgentService service;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    String label(SkillsAccess access) => switch (access) {
      SkillsAccess.ask => context.l10n.skillsAccessAsk,
      SkillsAccess.granted => context.l10n.skillsAccessAllowed,
      SkillsAccess.denied => context.l10n.skillsAccessDenied,
    };
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        return Row(
          children: [
            Icon(Icons.extension_outlined, size: 20, color: tokens.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.l10n.settingsSkillsAccess,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  Text(
                    context.l10n.settingsSkillsAccessHint,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: tokens.ink2),
                  ),
                ],
              ),
            ),
            DropdownButton<SkillsAccess>(
              value: service.skillsAccess,
              underline: const SizedBox.shrink(),
              dropdownColor: tokens.surface2,
              iconEnabledColor: tokens.ink2,
              borderRadius: BorderRadius.circular(tokens.radiusMd),
              items: [
                for (final access in SkillsAccess.values)
                  DropdownMenuItem(value: access, child: Text(label(access))),
              ],
              onChanged: (value) {
                if (value == null) return;
                // The enum name only — never paths or skill content.
                AppAnalytics.instance.skillsAccessChanged(value.name);
                unawaited(service.setSkillsAccess(value));
              },
            ),
          ],
        );
      },
    );
  }
}

/// The settings "Welcome tour" row: replays the first-launch onboarding
/// (Meet Fa / permissions / model presets / privacy) without touching the
/// seen flag — purely a demo/replay entry point.
class OnboardingReplaySection extends StatelessWidget {
  const OnboardingReplaySection({
    super.key,
    this.mediaModelsStore,
    this.lastConnectionStore,
    this.registry,
  });

  /// Forwarded to the onboarding model-preset wizard (falls back to the
  /// nearest scope there).
  final MediaModelsStore? mediaModelsStore;

  /// Updated when a preset is applied during the replay.
  final LastConnectionStore? lastConnectionStore;

  /// The custom-provider registry — without it, page 2's tap handler
  /// short-circuits and the provider list looks completely inert. The
  /// settings screen always has one (its own section uses it), so wire
  /// it through.
  final ProviderRegistry? registry;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(tokens.radiusMd),
      onTap: () {
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (context) => OnboardingScreen(
                // No seen-flag store: a replay never changes first-launch
                // state — finishing just pops back to settings.
                onFinished: ({required bool skipped}) =>
                    Navigator.of(context).pop(),
                registry: registry,
                lastConnectionStore: lastConnectionStore,
              ),
            ),
          ),
        );
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(Icons.waving_hand_outlined, size: 20, color: tokens.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                context.l10n.settingsShowOnboarding,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: tokens.ink2),
          ],
        ),
      ),
    );
  }
}

/// The settings "Device automation" row (issue #622): opens the consent
/// screen gating the Android accessibility service. The build gates the
/// entry (god flavor + Android); store builds never show the surface.
class MobileAutomationSection extends StatelessWidget {
  const MobileAutomationSection({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(tokens.radiusMd),
      onTap: () {
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (context) =>
                  MobileConsentScreen(control: defaultMobileControl),
            ),
          ),
        );
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            Icon(Icons.settings_accessibility, size: 20, color: tokens.ink2),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                context.l10n.settingsMobileAutomation,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: tokens.ink2),
          ],
        ),
      ),
    );
  }
}

/// The settings "Debug logs" row: copies the in-app debug log ([AppLog] —
/// the tee'd `debugPrint` traffic plus tagged subsystem logs) to the
/// clipboard so the user can paste it into a bug report. Deliberately
/// quiet: one icon-button row at the bottom of the screen.
class DebugLogsSection extends StatelessWidget {
  const DebugLogsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return Column(
      children: [
        Row(
          children: [
            faui.FaIconButton(
              icon: Icons.bug_report_outlined,
              tooltip: context.l10n.settingsCopyDebugLogs,
              onPressed: () => _copyLogs(context),
            ),
            Expanded(
              child: Text(
                context.l10n.settingsCopyDebugLogs,
                style: TextStyle(color: tokens.ink2, fontSize: 13),
              ),
            ),
          ],
        ),
        if (!kIsWeb)
          Row(
            children: [
              faui.FaIconButton(
                icon: Icons.emergency_share_outlined,
                tooltip: context.l10n.settingsSendTestCrashReport,
                onPressed: () => _sendTestReport(context),
              ),
              Expanded(
                child: Text(
                  context.l10n.settingsSendTestCrashReport,
                  style: TextStyle(color: tokens.ink2, fontSize: 13),
                ),
              ),
            ],
          ),
      ],
    );
  }

  Future<void> _copyLogs(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: AppLog.dump()));
    if (!context.mounted) return;
    faui.showFahSnack(context, context.l10n.settingsDebugLogsCopied);
  }

  /// Non-fatal test error into Crashlytics: proves the whole pipeline
  /// (init → upload → console) works on this device without crashing the
  /// app. Native (JSC-level) crash capture rides the same native SDK init.
  Future<void> _sendTestReport(BuildContext context) async {
    String message;
    var isError = false;
    try {
      if (Firebase.apps.isEmpty) {
        message = context.l10n.settingsTestCrashReportNoFirebase;
        isError = true;
      } else {
        await FirebaseCrashlytics.instance.recordError(
          StateError('Crashlytics pipeline test (non-fatal)'),
          StackTrace.current,
          reason: 'settings test button',
        );
        await FirebaseCrashlytics.instance.sendUnsentReports();
        // ignore: use_build_context_synchronously
        message = context.l10n.settingsTestCrashReportSent;
      }
    } on Object catch (error) {
      message = '$error';
      isError = true;
    }
    if (!context.mounted) return;
    isError
        ? faui.showFahErrorSnack(context, message)
        : faui.showFahSnack(context, message);
  }
}

/// Internal: shared across the settings facade files.
/// The small "coder" chip shown next to WebLLM presets that are
/// code-specialized ([WebLlmModelPreset.isCoder], the Qwen2.5-Coder family).
class CoderBadge extends StatelessWidget {
  const CoderBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tokens.accentSoft,
        borderRadius: BorderRadius.circular(tokens.radiusXs),
      ),
      child: Text(
        context.l10n.settingsCoderBadge,
        style: TextStyle(color: tokens.accent, fontSize: 11),
      ),
    );
  }
}

/// Internal: shared across the settings facade files.
/// The small "vision" chip shown next to transformers.js presets that load
/// a vision encoder and accept image inputs
/// ([TransformersJsModelPreset.supportsVision]).
class VisionBadge extends StatelessWidget {
  const VisionBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tokens.accentSoft,
        borderRadius: BorderRadius.circular(tokens.radiusXs),
      ),
      child: Text(
        context.l10n.settingsVisionBadge,
        style: TextStyle(color: tokens.accent, fontSize: 11),
      ),
    );
  }
}

/// Internal: shared across the settings facade files.
/// The provider-first entry point rendered at the top of [SettingsScreen]
/// when there's no active service (the post-onboarding empty-manager
/// home). Lists the available hosted providers + an Add provider row so
/// the user has a clear path to connect; the service-dependent sections
/// below stay hidden until they do.
/// A small banner + "Add provider" CTA shown at the top of [SettingsScreen]
/// when the post-onboarding empty-manager home has no active service.
/// The rest of the page (theme, keys, layout, debug logs, onboarding
/// replay) is rendered below — only the service-dependent sections are
/// gated. A provider-first CTA is enough: a full provider-picker form
/// already lives one row down in [ProvidersSection].
class NoServiceSettings extends StatelessWidget {
  const NoServiceSettings({super.key, required this.onAddProvider});

  final Future<void> Function() onAddProvider;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        faui.FaSurface(
          padding: const EdgeInsets.all(16),
          color: tokens.accentSoft,
          borderRadius: BorderRadius.circular(tokens.radiusMd),
          child: Row(
            children: [
              Icon(Icons.cloud_outlined, color: tokens.accent, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Connect a provider to start chatting.', // l10n:ignore
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        faui.FaButton(
          label: context.l10n.settingsAddProvider,
          icon: Icons.add,
          expanded: true,
          onPressed: () => onAddProvider(),
        ),
      ],
    );
  }
}
