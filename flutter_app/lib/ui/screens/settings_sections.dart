// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'package:fa/services/analytics.dart';
import 'package:fa/services/chat_text_store.dart';
import 'package:fa/services/image_preview_store.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/compaction_engine_loader.dart';
import 'package:fa/services/providers_queue_loader.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:fa/services/theme_controller.dart';
import 'package:fa/services/theme_pack_store.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/theme_packs.dart';
import 'package:fa/services/upload_picker_stub.dart'
    if (dart.library.io) 'package:fa/services/upload_picker_io.dart'
    if (dart.library.html) 'package:fa/services/upload_picker_web.dart';
import 'package:fa/ui/screens/media_slot_picker_page.dart';
import 'package:url_launcher/url_launcher.dart';

typedef SpecReasonsWarnings = ({
  ThemePackSpec? spec,
  List<String> reasons,
  List<String> warnings,
});

/// One aligned label for a control inside a grouped settings card.
class _SettingsControlLabel extends StatelessWidget {
  const _SettingsControlLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        text,
        style: TextStyle(
          color: tokens.ink2,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: .1,
        ),
      ),
    );
  }
}

/// The settings "Theme" section: a dropdown over [FahThemeMode] bound to the
/// app-wide [ThemeController] (explicit [controller], else the nearest
/// [FahThemeScope]). Hidden when no controller is available (tests pumping
/// the bare form).
class ThemeModeSection extends StatelessWidget {
  const ThemeModeSection({super.key, this.controller});

  /// Controller override; falls back to the nearest [FahThemeScope].
  final ThemeController? controller;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller ?? FahThemeScope.maybeOf(context);
    if (controller == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // The dim eyebrow: section headers stay out of the field so
            // the capsule carries no floating M3 label.
            _SettingsControlLabel(context.l10n.settingsThemeLabel),
            SettingsDropdown<FahThemeMode>(
              // The key forces the FormField to re-seed when the mode is
              // changed from elsewhere.
              itemKey: ValueKey<FahThemeMode>(controller.mode),
              value: controller.mode,
              items: [
                DropdownMenuItem(
                  value: FahThemeMode.system,
                  child: Text(context.l10n.settingsThemeSystem),
                ),
                DropdownMenuItem(
                  value: FahThemeMode.light,
                  child: Text(context.l10n.settingsThemeLight),
                ),
                DropdownMenuItem(
                  value: FahThemeMode.dark,
                  child: Text(context.l10n.settingsThemeDark),
                ),
              ],
              onChanged: (mode) {
                if (mode != null) {
                  AppAnalytics.instance.themeChanged(mode.name);
                  controller.setMode(mode);
                }
              },
            ),
          ],
        );
      },
    );
  }
}

/// The settings "High-quality image previews" switch (issue #207): flips
/// the shared [ImagePreviewStore] (nearest [ImagePreviewScope]) — every
/// open transcript re-decodes its image previews immediately. Off (the
/// default) keeps the downscaled 600px previews. Hides without a store.
class ImagePreviewsSection extends StatelessWidget {
  const ImagePreviewsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final store = ImagePreviewScope.maybeOf(context);
    if (store == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        // One grouped card, like the other settings switch sections.
        return SettingsGroup(
          children: [
            SettingsSwitchRow(
              value: store.highQuality,
              onChanged: store.setHighQuality,
              title: Text(context.l10n.settingsImagePreviewsLabel),
              subtitle: Text(context.l10n.settingsImagePreviewsHelper),
            ),
          ],
        );
      },
    );
  }
}

/// App-wide trajectory capture preference. The same store gates the chat
/// action and every attached service's feed/request persistence. Turning it
/// off retains all existing session and trajectory data.
class TrajectorySettingsSection extends StatelessWidget {
  const TrajectorySettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final store = TrajectorySettingsScope.maybeOf(context);
    if (store == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => SettingsGroup(
        children: [
          SettingsSwitchRow(
            value: store.enabled,
            onChanged: (enabled) => unawaited(store.setEnabled(enabled)),
            title: Text(context.l10n.settingsTrajectoryLabel),
            subtitle: Text(context.l10n.settingsTrajectoryHint),
          ),
        ],
      ),
    );
  }
}

/// Selects one of the four canonical Fa 2.0 visual directions. Each preview
/// is built by the real shared theme builder, so it cannot drift from the
/// palette the user gets after tapping it.
class VisualDirectionSection extends StatelessWidget {
  const VisualDirectionSection({
    super.key,
    this.controller,
    this.includeThemeMode = false,
  });

  final ThemeController? controller;

  /// The full Settings page groups brightness with direction and font;
  /// standalone design-system previews keep the narrower direction-only API.
  final bool includeThemeMode;

  @override
  Widget build(BuildContext context) {
    final controller = this.controller ?? FahThemeScope.maybeOf(context);
    if (controller == null) return const SizedBox.shrink();
    // The profile-locked picker (gh-2391 addendum 8 item 6): the stock
    // direction names (Liquid Glass, Nebula, …) read as "the active pack"
    // next to the locked profile pack — the pack row is the page's single
    // theme identity, so the stock direction furniture hides like the
    // stock pack list does. Stock keeps every preview.
    final product = ProductConfigScope.of(context);
    if (product.themePickerLocked || product.themePickerBrightnessOnly) {
      return ThemeModeSection(controller: controller);
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => SettingsGroup(
        label: context.l10n.visualDirectionTitle,
        hint: context.l10n.visualDirectionSubtitle,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    // Duo folded leaves a 306pt settings lane. Two preview
                    // columns there reduce the names to "LIq…"/"Neb…"; one
                    // readable column is preferable, while the ordinary
                    // phone and desktop keep the compact two-column grid.
                    final columns = constraints.maxWidth < 280 ? 1 : 2;
                    return Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      children: [
                        for (final direction in faui.FaVisualDirection.values)
                          SizedBox(
                            width:
                                (constraints.maxWidth - (columns - 1) * 12) /
                                columns,
                            height: 88,
                            child: _DirectionPreview(
                              direction: direction,
                              fontPreset: controller.fontPreset,
                              selected: controller.visualDirection == direction,
                              onTap: () =>
                                  controller.setVisualDirection(direction),
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 20),
                _SettingsControlLabel(context.l10n.fontPresetTitle),
                SettingsDropdown<faui.FaFontPreset>(
                  itemKey: ValueKey<faui.FaFontPreset>(controller.fontPreset),
                  value: controller.fontPreset,
                  items: [
                    for (final preset in faui.FaFontPreset.values)
                      DropdownMenuItem(
                        value: preset,
                        child: Text(
                          switch (preset) {
                            faui.FaFontPreset.system => 'System SF',
                            faui.FaFontPreset.geist => 'Geist',
                            faui.FaFontPreset.jakarta => 'Jakarta',
                            faui.FaFontPreset.inter => 'Inter',
                            faui.FaFontPreset.outfit => 'Outfit + Inter',
                          },
                          style: faui.FaTypography.forDirection(
                            controller.visualDirection,
                            preset: preset,
                          ).body.copyWith(fontSize: 14),
                        ),
                      ),
                  ],
                  onChanged: (preset) {
                    if (preset != null) controller.setFontPreset(preset);
                  },
                ),
                if (includeThemeMode) ...[
                  const SizedBox(height: 16),
                  ThemeModeSection(controller: controller),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DirectionPreview extends StatelessWidget {
  const _DirectionPreview({
    required this.direction,
    required this.fontPreset,
    required this.selected,
    required this.onTap,
  });

  final faui.FaVisualDirection direction;
  final faui.FaFontPreset fontPreset;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final name = switch (direction) {
      faui.FaVisualDirection.glass => 'Liquid Glass',
      faui.FaVisualDirection.nebula => 'Nebula',
      faui.FaVisualDirection.graphite => 'Graphite',
      faui.FaVisualDirection.porcelain => 'Porcelain',
    };
    return Theme(
      data: faui.buildFaTheme(
        direction: direction,
        brightness: brightness,
        fontPreset: fontPreset,
      ),
      child: Builder(
        builder: (context) {
          final tokens = faui.FaDesignTokens.of(context);
          return Semantics(
            selected: selected,
            button: true,
            label: selected
                ? '$name — ${context.l10n.visualDirectionSelected}'
                : name,
            child: faui.FaSurface(
              onTap: onTap,
              color: selected ? tokens.accentSoft : tokens.surface1,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Row(
                children: [
                  faui.FaLogo(size: 36, semanticLabel: ''),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.ink1,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  faui.FaIcon(
                    selected
                        ? faui.FaSemanticIcon.checkCircle
                        : faui.FaSemanticIcon.radioUnchecked,
                    size: 19,
                    color: selected ? tokens.accent : tokens.ink3,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// The settings "Theme packs" section (issue #169): the stock look plus
/// every installed pack as a radio group, `.zip` import through the
/// platform [UploadPicker], and per-pack removal. Removing the ACTIVE
/// pack reverts the app to the default look in the same tap. Hides when
/// the scopes are absent (tests pump the bare settings form).
class ThemePacksSection extends StatelessWidget {
  const ThemePacksSection({super.key, this.picker});

  /// File chooser for the `.zip` import; `null` falls back to the
  /// platform picker, which exists only on the web (the same contract as
  /// the attach sheet) — elsewhere the import button hides. Tests inject
  /// a fake.
  final UploadPicker? picker;

  Future<void> _import(BuildContext context, ThemePackStore store) async {
    final files =
        await (picker ?? createUploadPicker())?.pick() ?? const <UploadFile>[];
    if (files.isEmpty) return;
    final result = await store.installFromZip(files.first.bytes);
    if (!context.mounted) return;
    _showResult(
      context,
      _importMessage(result, context.l10n),
      error: result.spec == null,
    );
  }

  /// The import snackbar body: success shows the pack name, any per-file
  /// warnings are appended below it; a failed spec parse lists the
  /// reasons. Static and pure so the message contract is unit-testable.
  static String _importMessage(
    SpecReasonsWarnings result,
    AppLocalizations l10n,
  ) {
    if (result.spec == null) {
      return '${l10n.themePackImportFailed}:\n${result.reasons.join('\n')}';
    }
    if (result.warnings.isEmpty) {
      return l10n.themePackImported(result.spec!.name);
    }
    return '${l10n.themePackImported(result.spec!.name)}\n'
        '${result.warnings.join('\n')}';
  }

  void _showResult(BuildContext context, String message, {bool error = false}) {
    error
        ? faui.showFahErrorSnack(
            context,
            message,
            duration: const Duration(seconds: 6),
          )
        : faui.showFahSnack(
            context,
            message,
            duration: const Duration(seconds: 6),
          );
  }

  Future<void> _remove(
    BuildContext context,
    ThemePackStore store,
    ThemeController controller,
    InstalledThemePack pack,
  ) async {
    await store.uninstall(pack.id);
    // The active choice reverts with the pack (never a dangling id).
    if (controller.packId == pack.id) {
      await controller.setPack(null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final store = ThemePackScope.maybeOf(context);
    final controller = FahThemeScope.maybeOf(context);
    if (store == null || controller == null) return const SizedBox.shrink();
    final canPick = picker != null || createUploadPicker() != null;
    return ListenableBuilder(
      listenable: Listenable.merge([store, controller]),
      builder: (context, _) => _packs(
        context: context,
        theme: theme,
        store: store,
        controller: controller,
        canPick: canPick,
      ),
    );
  }

  Widget _packs({
    required BuildContext context,
    required ThemeData theme,
    required ThemePackStore store,
    required ThemeController controller,
    required bool canPick,
  }) {
    // The profile-locked picker (gh-2391 addendum 5): a branded build
    // locks the Theme page to the profile's own pack — no stock pack
    // list, no default row, no import, no delete.
    final product = ProductConfigScope.of(context);
    final lockedId =
        product.themePickerLocked || product.themePickerBrightnessOnly
        ? product.themePackId
        : null;
    return SettingsGroup(
      label: context.l10n.themePacksTitle,
      hint: context.l10n.themePacksSubtitle,
      action: (canPick && lockedId == null)
          ? faui.FaButton(
              label: context.l10n.themePackImport,
              icon: Icons.upload_file,
              variant: faui.FaButtonVariant.secondary,
              onPressed: () => _import(context, store),
            )
          : null,
      children: [
        if (lockedId == null)
          SettingsRadioRow(
            selected: controller.packId == null,
            onTap: () => controller.setPack(null),
            title: Text(context.l10n.themePackDefault),
          ),
        for (final pack in store.packs)
          if (lockedId == null || pack.id == lockedId)
            _packTile(
              context,
              theme,
              store,
              controller,
              pack,
              deletable: lockedId == null,
            ),
      ],
    );
  }

  Widget _packTile(
    BuildContext context,
    ThemeData theme,
    ThemePackStore store,
    ThemeController controller,
    InstalledThemePack pack, {
    bool deletable = true,
  }) {
    return SettingsRadioRow(
      key: ValueKey('theme-pack-${pack.id}'),
      selected: controller.packId == pack.id,
      onTap: () => controller.setPack(
        pack.id,
        hasWallpaper: pack.spec.wallpaper != null,
      ),
      title: Text(pack.name),
      subtitle:
          (pack.spec.wallpaper == null && pack.spec.contrastWarnings.isEmpty)
          ? null
          : _packNotes(context, theme, pack),
      trailing: deletable
          ? faui.FaIconButton(
              tooltip: context.l10n.themePackDelete,
              icon: Icons.delete_outline,
              onPressed: () => _remove(context, store, controller, pack),
            )
          : null,
    );
  }

  Widget _packNotes(
    BuildContext context,
    ThemeData theme,
    InstalledThemePack pack,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (pack.spec.wallpaper != null)
          Text(context.l10n.themePackWallpaperChip),
        if (pack.spec.contrastWarnings.isNotEmpty)
          // The failing pairs (AC6), visible before the radio apply —
          // not just in the JS consent dialog.
          Text(
            pack.spec.contrastWarnings.join(' · '),
            style: theme.textTheme.bodySmall?.copyWith(
              color: faui.FaDesignTokens.of(context).danger,
            ),
          ),
      ],
    );
  }
}

/// The settings "Chat text size" section: a live slider over the shared
/// [ChatTextStore] (nearest [ChatTextScope]) — every open transcript
/// re-renders at the new size immediately. Hides without a store.
class ChatTextSection extends StatelessWidget {
  const ChatTextSection({super.key});

  @override
  Widget build(BuildContext context) {
    return faui.faStoreSection(ChatTextScope.maybeOf(context), (
      context,
      store,
    ) {
      final theme = Theme.of(context);
      return [
        Text(
          context.l10n.settingsChatTextLabel,
          style: theme.textTheme.titleSmall,
        ),
        Row(
          children: [
            Expanded(
              // Divisions keep the size whole-stepped (the store clamps
              // but does not round); [FaSlider] has no divisions slot.
              child: Slider(
                value: store.fontSize,
                min: ChatTextStore.minFontSize,
                max: ChatTextStore.maxFontSize,
                divisions:
                    (ChatTextStore.maxFontSize - ChatTextStore.minFontSize)
                        .round(),
                label: store.fontSize.toStringAsFixed(0),
                onChanged: store.setFontSize,
              ),
            ),
            SizedBox(
              width: 32,
              child: Text(
                store.fontSize.toStringAsFixed(0),
                style: theme.textTheme.bodyMedium,
                textAlign: TextAlign.end,
              ),
            ),
          ],
        ),
      ];
    });
  }
}

/// The settings "Compaction" section (issue #287): the engine picker —
/// structured (2.0, recommended) vs classic (legacy 1.0, the supported
/// rollback) — showing the CURRENT effective engine plus the config layer
/// it came from. Switching writes `compaction.engine` through the config
/// loader (a surgical yaml edit into the layer that currently wins —
/// never a whole-file rewrite) and takes effect at the NEXT compaction:
/// the per-compaction resolution in AgentService re-reads the chain
/// without a restart. On the web there is no config yaml — the picker is
/// disabled with a note and the structured default applies (AC5).
class CompactionSection extends StatefulWidget {
  const CompactionSection({
    super.key,
    this.projectDir,
    this.resolve,
    this.write,
    this.supported = appCompactionConfigSupported,
    this.docsUrl,
  });

  /// The session's project directory — the `<dir>/.fah/config.yaml` layer
  /// the loader reads first and the picker writes to by default.
  final String? projectDir;

  /// Resolution seam (tests inject a fake; default: the config loader).
  final AppCompactionEngineResolution Function({
    String? projectDir,
    String? homeDir,
  })?
  resolve;

  /// Writer seam (tests inject a fake; default: the config loader).
  final Future<String> Function(
    CompactionEngine engine, {
    required AppCompactionEngineSource layer,
    String? projectDir,
    String? homeDir,
  })?
  write;

  /// Whether this platform can persist the choice (false on web).
  final bool supported;

  /// Docs link under the picker (defaults to the repo's docs folder).
  final Uri? docsUrl;

  @override
  State<CompactionSection> createState() => _CompactionSectionState();
}

class _CompactionSectionState extends State<CompactionSection> {
  AppCompactionEngineResolution? _resolution;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void didUpdateWidget(CompactionSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A session switch (different project dir) re-resolves.
    if (oldWidget.projectDir != widget.projectDir) _reload();
  }

  void _reload() {
    setState(() {
      _resolution = (widget.resolve ?? resolveAppCompactionEngine)(
        projectDir: widget.projectDir,
      );
    });
  }

  /// The layer a new choice is written to: the layer that currently wins
  /// (an explicit user choice is edited in place, never shadowed), else
  /// the project layer when one exists (mirrors `fa config set`'s scope),
  /// else the user file.
  AppCompactionEngineSource get _writeLayer {
    switch (_resolution?.source) {
      case AppCompactionEngineSource.user:
        return AppCompactionEngineSource.user;
      case AppCompactionEngineSource.project:
        return AppCompactionEngineSource.project;
      case null:
      case AppCompactionEngineSource.fallback:
        return widget.projectDir != null
            ? AppCompactionEngineSource.project
            : AppCompactionEngineSource.user;
    }
  }

  Future<void> _onEngineChanged(CompactionEngine? engine) async {
    if (engine == null || engine == _resolution?.engine) return;
    try {
      final file = await (widget.write ?? writeAppCompactionEngine)(
        engine,
        layer: _writeLayer,
        projectDir: widget.projectDir,
      );
      if (!mounted) return;
      _reload();
      faui.showFahSnack(
        context,
        context.l10n.settingsCompactionSaved(file),
        duration: const Duration(seconds: 4),
      );
    } on Object catch (error) {
      // A refused write (validation, no home dir) surfaces verbatim —
      // the config files are never left half-edited.
      if (!mounted) return;
      faui.showFahErrorSnack(
        context,
        context.l10n.settingsCompactionSaveFailed(error.toString()),
        duration: const Duration(seconds: 6),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    final l10n = context.l10n;
    final resolution = _resolution;
    if (!widget.supported) {
      // Web (AC5): no config yaml to read or write — show the effective
      // engine with the note instead of a picker that cannot persist.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.settingsCompactionLabel, style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          Text(
            l10n.settingsCompactionWebNote,
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
          ),
        ],
      );
    }
    final engine = resolution?.engine ?? CompactionEngine.structured;
    final sourceCaption = switch (resolution?.source) {
      AppCompactionEngineSource.project => l10n.settingsCompactionSourceProject,
      AppCompactionEngineSource.user => l10n.settingsCompactionSourceUser,
      _ => l10n.settingsCompactionSourceFallback,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(l10n.settingsCompactionLabel, style: theme.textTheme.titleSmall),
        const SizedBox(height: 8),
        Text(
          l10n.settingsCompactionHelper,
          style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
        ),
        const SizedBox(height: 8),
        SettingsDropdown<CompactionEngine>(
          // Re-seed when the effective engine changes elsewhere (config
          // edits apply without a restart — same trick as ThemeModeSection).
          itemKey: ValueKey<CompactionEngine>(engine),
          value: engine,
          items: [
            DropdownMenuItem(
              value: CompactionEngine.structured,
              child: Text(l10n.settingsCompactionStructured),
            ),
            DropdownMenuItem(
              value: CompactionEngine.classic,
              child: Text(l10n.settingsCompactionClassic),
            ),
          ],
          onChanged: _onEngineChanged,
        ),
        const SizedBox(height: 8),
        Text(
          engine == CompactionEngine.structured
              ? l10n.settingsCompactionStructuredHint
              : l10n.settingsCompactionClassicHint,
          style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
        ),
        const SizedBox(height: 4),
        Text(
          sourceCaption,
          style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
        ),
        if (widget.docsUrl case final docs?)
          Align(
            alignment: Alignment.centerLeft,
            child: faui.FaButton(
              label: l10n.settingsCompactionDocs,
              icon: Icons.open_in_new,
              variant: faui.FaButtonVariant.ghost,
              onPressed: () =>
                  launchUrl(docs, mode: LaunchMode.externalApplication),
            ),
          ),
      ],
    );
  }
}

/// The settings "CLI-only" section (issue #288 AC4): settings the registry
/// classifies as CLI-only are listed here WITH their reason — never a
/// silent absence. The list and the justifications come straight from the
/// shared registry (`cliOnlySettings` + `cliOnlyJustifications`), so the
/// app cannot drift from the parity contract; only the labels are
/// localized (the reasons name host capabilities and stay verbatim).
class CliOnlySettingsSection extends StatelessWidget {
  const CliOnlySettingsSection({super.key});

  String _label(AppLocalizations l10n, SharedSetting setting) =>
      switch (setting) {
        SharedSetting.mcpServers => l10n.settingsCliOnlyMcpServers,
        SharedSetting.ttsrRules => l10n.settingsCliOnlyTtsrRules,
        SharedSetting.cubeSandbox => l10n.settingsCliOnlyCubeSandbox,
        SharedSetting.promptOverrides => l10n.settingsCliOnlyPromptOverrides,
        SharedSetting.agentMode => l10n.settingsCliOnlyAgentMode,
        SharedSetting.memoryStores => l10n.settingsCliOnlyMemoryStores,
        _ => setting.name,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          context.l10n.settingsCliOnlyTitle,
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Text(
          context.l10n.settingsCliOnlyLead,
          style: TextStyle(color: tokens.ink2, fontSize: 12),
        ),
        const SizedBox(height: 8),
        for (final setting in cliOnlySettings)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.terminal, size: 16, color: tokens.accent),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_label(context.l10n, setting)),
                      Text(
                        cliOnlyJustifications[setting] ?? '',
                        style: TextStyle(color: tokens.ink2, fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// The provider-queue editor (issue #418): the ordered main-model failover
/// chain (`providersQueue:`), the same entries the CLI's `/providers queue`
/// edits. Resolves through the CORE scope precedence — `FA_PROVIDERS_QUEUE`
/// env (read-only everywhere: a sandboxed UI cannot edit the environment)
/// > project `.fah/config.yaml` > user `~/.fah/config.yaml` — and writes are
/// surgical, whole-section-validated upserts, so an edit applies from the
/// next run without ever leaving a half-edited config behind.
class ProviderQueueSection extends StatefulWidget {
  const ProviderQueueSection({
    super.key,
    this.projectDir,
    this.resolve,
    this.write,
    this.supported = appProviderQueueConfigSupported,
    this.registry,
    this.modelsFetcher,
  });

  /// The session's project directory — the `.fah/config.yaml` layer the
  /// boot reads before the user file.
  final String? projectDir;

  /// Resolution seam (tests inject a fake; default: the shared loader).
  final ProviderQueueResolution Function({String? projectDir, String? homeDir})?
  resolve;

  /// Writer seam (tests inject a fake; default: the shared loader).
  final Future<String> Function(
    List<ProviderQueueEntry> entries, {
    required ProviderQueueScope layer,
    String? projectDir,
    String? homeDir,
  })?
  write;

  /// Whether this platform can persist the queue (false on web).
  final bool supported;

  /// The user-added providers the two-step picker lists (issue #693);
  /// null falls back to a non-persisting in-memory registry.
  final ProviderRegistry? registry;

  /// `/models` fetch override (tests), forwarded to the picker's model
  /// page.
  final ModelsEndpointFetcher? modelsFetcher;

  @override
  State<ProviderQueueSection> createState() => _ProviderQueueSectionState();
}

class _ProviderQueueSectionState extends State<ProviderQueueSection> {
  ProviderQueueResolution? _resolution;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void didUpdateWidget(ProviderQueueSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A session switch (different project dir) re-resolves.
    if (oldWidget.projectDir != widget.projectDir) _reload();
  }

  void _reload() {
    setState(() {
      _resolution = (widget.resolve ?? resolveAppProviderQueue)(
        projectDir: widget.projectDir,
      );
    });
  }

  /// The scope a change is written to: the scope that currently wins
  /// (an explicit file choice is edited in place, never shadowed), else
  /// the project layer when one exists (mirrors the CLI editor's scope),
  /// else the user file.
  ProviderQueueScope get _writeScope {
    switch (_resolution?.scope) {
      case ProviderQueueScope.project:
        return ProviderQueueScope.project;
      case ProviderQueueScope.env:
      case ProviderQueueScope.user:
      case null:
        return widget.projectDir != null
            ? ProviderQueueScope.project
            : ProviderQueueScope.user;
    }
  }

  Future<void> _save(List<ProviderQueueEntry> entries) async {
    try {
      final file = await (widget.write ?? writeAppProviderQueue)(
        entries,
        layer: _writeScope,
        projectDir: widget.projectDir,
      );
      if (!mounted) return;
      _reload();
      faui.showFahSnack(
        context,
        context.l10n.settingsQueueSaved(file),
        duration: const Duration(seconds: 4),
      );
    } on Object catch (error) {
      // A refused write (env wins, validation) surfaces verbatim — the
      // config files are never left half-edited.
      if (!mounted) return;
      faui.showFahErrorSnack(
        context,
        context.l10n.settingsQueueSaveFailed(error.toString()),
        duration: const Duration(seconds: 6),
      );
    }
  }

  Future<void> _addEntry() async {
    final entry = await _pickEntry(title: context.l10n.settingsQueueAddTitle);
    if (entry == null) return;
    _save([...?_resolution?.entries, entry]);
  }

  Future<void> _editEntry(int index) async {
    final entries = _resolution?.entries;
    if (entries == null || index >= entries.length) return;
    final entry = await _pickEntry(
      initial: entries[index],
      title: context.l10n.settingsQueueTitle,
    );
    if (entry == null) return;
    _save([
      for (var i = 0; i < entries.length; i++)
        if (i == index) entry else entries[i],
    ]);
  }

  /// The shared two-step provider→model flow (the SAME pages the quick /
  /// subagents model rows push, issue #693): [MediaSlotProviderPickerPage]
  /// (connected providers + add provider) → [MediaSlotModelPage] (the
  /// endpoint's model list, free-text entry kept). Returns the picked
  /// entry, or null when the user backed out or the pick does not map to
  /// a queue kind (the strict entry constructor — surfaced verbatim).
  Future<ProviderQueueEntry?> _pickEntry({
    ProviderQueueEntry? initial,
    required String title,
  }) async {
    final result = await faui.pushFaPage<MediaSlotEditorResult>(
      context,
      MediaSlotProviderPickerPage(
        // The generic provider→model flow: no voice field, no capability
        // chips, and the saved kind maps each endpoint to its real adapter.
        slot: null,
        title: title,
        initial: initial == null
            ? null
            : MediaSlotOverride(
                providerKind: initial.providerType,
                baseUrl: initial.baseUrl ?? '',
                modelId: initial.model,
                apiKeyName: initial.apiKeyEnv,
                // gh-2660: re-picking a keyless entry keeps the marker —
                // the edit must not silently turn it into a legacy entry
                // meant to carry a key.
                keyless: initial.keyless,
              ),
        registry: widget.registry,
        modelsFetcher: widget.modelsFetcher,
        // A queue entry boots only with a resolvable key: connected
        // providers only (the roles precedent).
        connectedOnly: true,
        // A queue entry IS a concrete provider — "same as main connection"
        // (the clear result) would make the entry pointless.
        allowMainConnection: false,
      ),
    );
    final override = result?.override;
    if (result == null || result.cleared || override == null) return null;
    try {
      return ProviderQueueEntry(
        providerType: override.providerKind,
        model: override.modelId,
        baseUrl: override.baseUrl.isEmpty ? null : override.baseUrl,
        apiKeyEnv: override.apiKeyName,
        // gh-2661: a picker-created entry is an EXPLICIT selection — the
        // queue must serve exactly this entry or fail the selection; it
        // never inherits the legacy skip-into-the-keyed-sibling semantics.
        selectionExplicit: true,
        // gh-2660: the picker's keyless-by-design marker rides along —
        // without it the entry would parse as a legacy entry MEANT to
        // carry a key and be skipped for the missing credential.
        keyless: override.keyless,
        // Overrides the picker does not touch ride along; a re-picked
        // entry is explicit from here on (a ref entry's ref is dropped).
        contextWindow: initial?.contextWindow,
        maxTokens: initial?.maxTokens,
      );
    } on ArgumentError catch (error) {
      if (mounted) {
        faui.showFahErrorSnack(
          context,
          context.l10n.settingsQueueSaveFailed('$error'),
          duration: const Duration(seconds: 6),
        );
      }
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    final l10n = context.l10n;
    if (!widget.supported) {
      // Web: no config yaml to read or write — say so instead of an
      // editor that cannot persist.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.settingsQueueTitle, style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(l10n.settingsQueueUnsupported),
        ],
      );
    }
    final resolution = _resolution;
    final entries = resolution?.entries ?? const [];
    final envWins = resolution?.scope == ProviderQueueScope.env;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(l10n.settingsQueueTitle, style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          l10n.settingsQueueHelper,
          style: TextStyle(color: tokens.ink2, fontSize: 12),
        ),
        const SizedBox(height: 8),
        if (resolution == null || !resolution.isSet)
          Text(l10n.settingsQueueEmpty)
        else ...[
          for (final (index, entry) in entries.indexed)
            _QueueEntryTile(
              index: index,
              entry: entry,
              enabled: !envWins,
              onEdit: () => _editEntry(index),
              onMoveUp: index == 0
                  ? null
                  : () => _save([
                      for (var i = 0; i < entries.length; i++)
                        if (i == index)
                          entries[index - 1]
                        else if (i == index - 1)
                          entries[index]
                        else
                          entries[i],
                    ]),
              onMoveDown: index == entries.length - 1
                  ? null
                  : () => _save([
                      for (var i = 0; i < entries.length; i++)
                        if (i == index)
                          entries[index + 1]
                        else if (i == index + 1)
                          entries[index]
                        else
                          entries[i],
                    ]),
              onRemove: () => _save([
                for (var i = 0; i < entries.length; i++)
                  if (i != index) entries[i],
              ]),
            ),
        ],
        if (envWins)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              l10n.settingsQueueScopeEnv,
              style: TextStyle(color: tokens.warning, fontSize: 12),
            ),
          ),
        const SizedBox(height: 8),
        if (!envWins)
          Align(
            alignment: Alignment.centerLeft,
            child: faui.FaButton(
              label: l10n.settingsQueueAdd,
              icon: Icons.add,
              variant: faui.FaButtonVariant.secondary,
              onPressed: _addEntry,
            ),
          ),
      ],
    );
  }
}

/// One queue row: position, the picked model over the provider summary —
/// a button-style row (issue #693) opening the shared two-step
/// provider→model picker, with edit/reorder/remove disabled when the env
/// scope owns the queue.
class _QueueEntryTile extends StatelessWidget {
  const _QueueEntryTile({
    required this.index,
    required this.entry,
    required this.enabled,
    this.onEdit,
    this.onMoveUp,
    this.onMoveDown,
    this.onRemove,
  });

  final int index;
  final ProviderQueueEntry entry;
  final bool enabled;
  final VoidCallback? onEdit;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final tokens = faui.FaDesignTokens.of(context);
    final subtitle = [
      entry.providerType,
      if (entry.baseUrl != null) faui.providerHostOf(entry.baseUrl!),
      if (entry.apiKeyEnv != null) '\$${entry.apiKeyEnv}',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          SizedBox(
            width: 28,
            // A bare queue ordinal ("1.") — not translatable copy.
            child: Text(
              '${index + 1}.',
              style: TextStyle(color: tokens.ink2),
            ), // l10n:ignore
          ),
          Expanded(
            child: faui.FaSettingsRow(
              icon: Icons.cloud_outlined,
              title: entry.model,
              subtitle: subtitle,
              onTap: enabled ? onEdit : null,
              borderRadius: BorderRadius.circular(tokens.radiusSm),
            ),
          ),
          faui.FaIconButton(
            tooltip: context.l10n.settingsQueueMoveUp,
            icon: Icons.arrow_upward,
            onPressed: enabled ? onMoveUp : null,
          ),
          faui.FaIconButton(
            tooltip: context.l10n.settingsQueueMoveDown,
            icon: Icons.arrow_downward,
            onPressed: enabled ? onMoveDown : null,
          ),
          faui.FaIconButton(
            tooltip: context.l10n.settingsQueueRemove,
            icon: Icons.delete_outline,
            onPressed: enabled ? onRemove : null,
          ),
        ],
      ),
    );
  }
}

/// Internal: shared across the settings facade files.
/// The small "tools via prompt" chip shown next to every preset in the
/// on-device (WebLLM) model picker: tool calling works for all presets
/// through the harness's prompt-tools wrapper (fenced `tool_call` blocks),
/// not the engine's native function calling.
class ToolsBadge extends StatelessWidget {
  const ToolsBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: tokens.accentSoft,
        borderRadius: BorderRadius.circular(tokens.radiusXs),
      ),
      child: Text(
        context.l10n.settingsToolsBadge,
        style: theme.textTheme.labelSmall?.copyWith(color: tokens.accent),
      ),
    );
  }
}
