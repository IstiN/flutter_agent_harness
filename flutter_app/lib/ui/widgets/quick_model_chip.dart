// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

import 'package:flutter/material.dart';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/providers_section.dart' show agentConfigFrom;
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart'
    show
        FahColors,
        MediaSlotOverride,
        FaChatModelConfig,
        FaIcon,
        FaSemanticIcon,
        FaUiHost,
        MediaSlotEditorResult,
        MediaSlotProviderPickerPage,
        ProviderMark,
        providerMarkKeyForBaseUrl,
        pushFaPage,
        showFahErrorSnack;

/// The quick model-switch chip shared by BOTH layout headers (issue #167):
/// the wide shell's chat header and the mobile session panel render the
/// SAME compact chip (memory glyph + current model name), and a tap opens
/// the SAME unified model picker behind [openQuickModelPicker] — placement
/// and presentation differ per layout, never the switch logic.
///
/// The chip is wrapped in a [Material] so the [InkWell] ripple has
/// somewhere to paint — a plain Container ancestor would swallow the
/// gesture highlight.
class QuickModelChip extends StatelessWidget {
  const QuickModelChip({
    super.key,
    required this.modelId,
    required this.onTap,
    this.onLongPress,
    this.tooltip,
    this.maxWidth,
    this.compact = false,
    this.providerBaseUrl,
  });

  /// The active session's model id (the label).
  final String modelId;

  /// Opens the quick model picker.
  final VoidCallback onTap;

  /// Optional long-press action (the mobile chip jumps to model settings).
  final VoidCallback? onLongPress;

  /// Accessibility/hover label; renders nothing in the frame.
  final String? tooltip;

  /// Caps the chip width so very long model ids ellipsis-clamp instead of
  /// overflowing the header (narrow layouts).
  final double? maxWidth;

  /// A 32pt memory-glyph control for a docked Duo pane. The complete model
  /// id stays in the tooltip; the tap and long-press routes are unchanged.
  final bool compact;

  /// Endpoint backing the current model; selects the real provider mark.
  final String? providerBaseUrl;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => _build(
      context,
      compact:
          compact ||
          (constraints.hasBoundedWidth && constraints.maxWidth <= 36),
    ),
  );

  Widget _build(BuildContext context, {required bool compact}) {
    final colors = FahColors.of(context);
    Widget chip = Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: compact
              ? const EdgeInsets.all(4)
              : const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: compact
              ? SizedBox.square(
                  dimension: 24,
                  child: providerBaseUrl == null
                      ? FaIcon(
                          FaSemanticIcon.memory,
                          size: 18,
                          color: colors.indigo,
                        )
                      : ProviderMark(
                          providerMarkKeyForBaseUrl(providerBaseUrl!),
                          size: 24,
                        ),
                )
              : Row(
                  key: const ValueKey('quickModelChipLabel'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FaIcon(
                      FaSemanticIcon.memory,
                      size: 14,
                      color: colors.indigo,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        modelId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.dim,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
    if (maxWidth != null) {
      chip = ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth!),
        child: chip,
      );
    }
    if (tooltip != null || compact) {
      chip = Tooltip(
        message: [?tooltip, if (compact) modelId].join('\n'),
        child: chip,
      );
    }
    return chip;
  }
}

/// The unified picker page BOTH headers open (issue #167 parity): the
/// exact same two-step provider → model flow and config the settings
/// "Default chat model" row uses — desktop and mobile share this factory,
/// so the flows can never drift.
MediaSlotProviderPickerPage quickModelPickerPage(
  BuildContext context, {
  required AgentService service,
  required ProviderRegistry registry,
}) {
  return MediaSlotProviderPickerPage(
    slot: null,
    title: context.l10n.settingsDefaultChatModelTitle,
    initial: null,
    mainBaseUrl: service.activeBaseUrl,
    registry: registry,
    // Connected providers only — same as the role/media rows.
    connectedOnly: true,
    // Editing the main connection: no "Same as main" row.
    allowMainConnection: false,
    // The host-only catalog (gh-2391 addendum 5): the picker shows ONLY
    // the host row — never a third-party provider or an add-provider row.
    restrictToProviderId: ProductConfigScope.of(context).hostOnlyProviderCatalog
        ? 'host'
        : null,
    // gh-2749: the host-only branded build preconfigures its single
    // provider, so the chat model picker goes straight to the model list.
    skipSingleProviderStep: true,
    initialThinkingLevel: service.agent.state.model.thinkingLevel,
  );
}

/// Presents [page] as a tall modal bottom sheet — the narrow-canvas
/// presentation of the quick model picker (wide keeps [pushFaPage]'s
/// dialog). The page pops its navigator with the result; the sheet route
/// carries it back to the caller.
Future<T?> pushQuickModelSheet<T>(BuildContext context, Widget page) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    clipBehavior: Clip.antiAlias,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (sheetContext) => SizedBox(
      height: MediaQuery.sizeOf(sheetContext).height * 0.8,
      child: page,
    ),
  );
}

/// Opens the quick model picker and applies the choice to [service] — the
/// ONE code path behind both headers' chips (issue #167). Presentation
/// adapts to the canvas: [pushFaPage] (dialog on wide) unless
/// [asBottomSheet] (the mobile session panel). The apply path — key
/// resolution, [AgentService.reconfigure], last-connection persist — is
/// identical on every layout, so mid-run switch semantics match desktop
/// exactly.
Future<void> openQuickModelPicker(
  BuildContext context, {
  required AgentService service,
  required ProviderRegistry registry,
  LastConnectionStore? lastConnectionStore,
  bool asBottomSheet = false,
}) async {
  final page = quickModelPickerPage(
    context,
    service: service,
    registry: registry,
  );
  final result = asBottomSheet
      ? await pushQuickModelSheet<MediaSlotEditorResult>(context, page)
      : await pushFaPage<MediaSlotEditorResult>(context, page);
  if (result == null || result.cleared) return;
  if (!context.mounted) return;
  // CC extraction (CRAP gate): key resolution and the apply path live in
  // small focused helpers.
  await _applyQuickModelChoice(
    context,
    service: service,
    registry: registry,
    override: result.override!,
    lastConnectionStore: lastConnectionStore,
  );
}

/// The override's credential: the named key from the registry, falling
/// back to the live host chain when the registry row has none; '' when
/// the override names no key (a keyless override serves the empty
/// credential).
String _resolveOverrideKey(
  ProviderRegistry registry,
  MediaSlotOverride override,
) {
  final name = override.apiKeyName;
  if (name == null || name.isEmpty) return '';
  final stored = registry.keyValueForName(name) ?? '';
  if (stored.isNotEmpty) return stored;
  return FaUiHost.resolveKey(name, () => '');
}

/// Applies the picker choice to [service] — key resolution,
/// [AgentService.reconfigure], last-connection persist. Issue #327: a
/// connection assembling model and auth from different registry rows (or
/// a keyless hosted/CodeMie endpoint) is refused — surface the row-naming
/// hint instead of dying in the gesture handler.
Future<void> _applyQuickModelChoice(
  BuildContext context, {
  required AgentService service,
  required ProviderRegistry registry,
  required MediaSlotOverride override,
  LastConnectionStore? lastConnectionStore,
}) async {
  final config = FaChatModelConfig(
    providerKind: override.providerKind,
    modelId: override.modelId,
    baseUrl: override.baseUrl,
    apiKey: _resolveOverrideKey(registry, override),
    providerId: override.providerId,
    thinkingLevel: override.thinkingLevel,
  );
  final agentConfig = agentConfigFrom(config);
  debugPrint(
    '[fah] quick model apply: model=${agentConfig.modelId} '
    'thinkingLevel=${agentConfig.thinkingLevel ?? 'off'}',
  );
  try {
    await service.reconfigure(agentConfig);
  } on ProviderConnectionException catch (error) {
    if (!context.mounted) return;
    showFahErrorSnack(context, error.message);
    return;
  }
  await lastConnectionStore?.saveFromConfig(agentConfig);
}
