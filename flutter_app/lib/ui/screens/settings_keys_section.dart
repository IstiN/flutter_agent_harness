import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/services/settings_env.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/github_account_store.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/ui/screens/settings_key_dialogs.dart';
import 'package:fa/ui/widgets/product_brand.dart';

import 'settings.dart';

/// The settings "Keys" section: lists the known key names
/// ([knownKeyNames] plus anything saved) and every custom provider with a
/// remembered session key, each with its source (`env file` / `saved` /
/// `this session`) and set/delete actions. The "Add key" action saves an
/// arbitrary named key (see [AddKeyDialog]) — saved names are advertised to
/// the agent as available `$NAME` env vars. Values are never displayed;
/// saving happens only on an explicit Set here (keys typed into the
/// connection form stay session-only, see [ProviderRegistry.rememberKey]).
///
/// The store comes from [store] or the nearest [SessionKeysScope]; the
/// whole section hides when neither a store nor a registry is available.
class KeysSection extends StatelessWidget {
  const KeysSection({super.key, this.store, this.registry});

  /// Store override; falls back to the nearest [SessionKeysScope].
  final SessionKeysStore? store;

  /// The provider registry, for the per-provider session-key rows.
  final ProviderRegistry? registry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = faui.FaDesignTokens.of(context);
    final store = this.store ?? SessionKeysScope.maybeOf(context);
    final registry = this.registry;
    final product = ProductConfigScope.of(context);
    if (store == null && registry == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([?store, ?registry]),
      builder: (context, _) {
        final keyRows = <Widget>[
          if (store != null)
            for (final name in _listedNames(
              store,
            ).where((name) => _isVisible(product, name)))
              _buildKeyRow(
                context,
                theme,
                title: name,
                source: _sourceFor(context, store, name),
                onSet: _isReadOnly(product, name)
                    ? null
                    : () => _setStoredKey(context, store, name),
                onDelete: !_isReadOnly(product, name) && store.has(name)
                    ? () => _deleteStoredKey(context, store, name)
                    : null,
              ),
          if (registry != null)
            for (final provider in registry.providers)
              if ((registry.keyFor(provider.id) ?? '').isNotEmpty &&
                  _isProviderVisible(product, provider))
                _buildKeyRow(
                  context,
                  theme,
                  title: provider.name,
                  source: context.l10n.keysSourceProviderSession,
                  onSet: _isProviderReadOnly(product, provider)
                      ? null
                      : () => _setProviderKey(context, registry, provider),
                  onDelete: _isProviderReadOnly(product, provider)
                      ? null
                      : () => registry.rememberKey(provider.id, ''),
                ),
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    context.l10n.keysSectionTitle,
                    style: TextStyle(
                      color: tokens.ink2,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: .2,
                    ),
                  ),
                ),
                if (store != null && product.providerKeyAllowlist.isEmpty)
                  faui.FaButton(
                    label: context.l10n.keysAddButton,
                    icon: Icons.add,
                    variant: faui.FaButtonVariant.ghost,
                    onPressed: () => _addKey(context, store),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              context.l10n.keysSectionNote,
              style: TextStyle(color: tokens.ink2, fontSize: 12, height: 1.35),
            ),
            const SizedBox(height: 8),
            if (keyRows.isNotEmpty)
              faui.FaSurface(
                borderRadius: BorderRadius.circular(14),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < keyRows.length; i++) ...[
                        if (i > 0) faui.FaHairline(indent: 16, symmetry: 0),
                        keyRows[i],
                      ],
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  static bool _isVisible(FaProductConfig product, String name) {
    final allowed = product.providerKeyAllowlist;
    return allowed.isEmpty || allowed.contains(name.toLowerCase());
  }

  static bool _isReadOnly(FaProductConfig product, String name) =>
      product.providerKeyReadOnly.contains(name.toLowerCase());

  static bool _isProviderVisible(
    FaProductConfig product,
    CustomProvider provider,
  ) => _isVisible(product, provider.id) || _isVisible(product, provider.name);

  static bool _isProviderReadOnly(
    FaProductConfig product,
    CustomProvider provider,
  ) => _isReadOnly(product, provider.id) || _isReadOnly(product, provider.name);

  /// [knownKeyNames] first, then any extra saved names, sorted.
  static List<String> _listedNames(SessionKeysStore store) => [
    ...knownKeyNames,
    ...store.names.where(
      (name) =>
          !knownKeyNames.contains(name) &&
          // The GitHub publishing account (card: widget publishing) is
          // managed by its own settings section — it must not appear as a
          // deletable agent key here.
          !GithubAccountStore.isGithubKey(name),
    ),
  ];

  static String _sourceFor(
    BuildContext context,
    SessionKeysStore store,
    String name,
  ) {
    final hasSaved = store.has(name);
    final hasEnv = settingsEnv(name, '').isNotEmpty;
    if (hasSaved && hasEnv) {
      return '${context.l10n.keysSourceSaved} · ${context.l10n.keysSourceEnv}';
    }
    if (hasSaved) return context.l10n.keysSourceSaved;
    if (hasEnv) return context.l10n.keysSourceEnv;
    return context.l10n.keysSourceNone;
  }

  Widget _buildKeyRow(
    BuildContext context,
    ThemeData theme, {
    required String title,
    required String source,
    VoidCallback? onSet,
    VoidCallback? onDelete,
  }) {
    final tokens = faui.FaDesignTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: FahPalette.mono(color: tokens.ink1, fontSize: 12),
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  source,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: tokens.ink2,
                  ),
                ),
              ],
            ),
          ),
          if (onSet != null)
            faui.FaButton(
              label: context.l10n.keysSetButton,
              variant: faui.FaButtonVariant.ghost,
              onPressed: onSet,
            ),
          if (onDelete != null)
            faui.FaIconButton(
              tooltip: context.l10n.commonDelete,
              icon: Icons.delete_outline,
              onPressed: onDelete,
            ),
        ],
      ),
    );
  }

  Future<void> _setStoredKey(
    BuildContext context,
    SessionKeysStore store,
    String name,
  ) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) =>
          KeyEditorDialog(title: context.l10n.keysSetDialogTitle(name)),
    );
    if (value == null || value.isEmpty) return;
    await store.set(name, value);
    AppAnalytics.instance.keyAction('set', name);
  }

  /// Opens the add-key dialog for an arbitrary key name (e.g.
  /// `GITHUB_TOKEN`) so the agent can reference it as `$NAME` in shell
  /// commands; the saved names are listed in the agent's system prompt.
  Future<void> _addKey(BuildContext context, SessionKeysStore store) async {
    final entry = await showDialog<({String name, String value})>(
      context: context,
      builder: (_) => AddKeyDialog(isDuplicate: _isListedName(store)),
    );
    if (entry == null) return;
    await store.set(entry.name, entry.value);
  }

  /// Names that already have a row: the known names plus everything saved.
  static bool Function(String) _isListedName(SessionKeysStore store) =>
      (name) => knownKeyNames.contains(name) || store.has(name);

  Future<void> _deleteStoredKey(
    BuildContext context,
    SessionKeysStore store,
    String name,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: faui.FaDesignTokens.of(dialogContext).surface1,
        surfaceTintColor: Colors.transparent,
        shape: settingsDialogShape(dialogContext),
        title: Text(context.l10n.keysDeleteTitle(name)),
        content: Text(context.l10n.keysDeleteBody),
        actions: [
          faui.FaButton(
            label: context.l10n.commonCancel,
            variant: faui.FaButtonVariant.ghost,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          faui.FaButton(
            label: context.l10n.commonDelete,
            variant: faui.FaButtonVariant.danger,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await store.delete(name);
    AppAnalytics.instance.keyAction('delete', name);
  }

  Future<void> _setProviderKey(
    BuildContext context,
    ProviderRegistry registry,
    CustomProvider provider,
  ) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => KeyEditorDialog(
        title: context.l10n.keysSetDialogTitle(provider.name),
      ),
    );
    if (value == null || value.isEmpty) return;
    registry.rememberKey(provider.id, value);
  }
}

/// The set-key dialog opened from [KeysSection]: collects a replacement
/// value for a named key. Pops with the entered value, or `null` when
/// cancelled or empty (an empty value never overwrites — use delete).
class MediaModelsSection extends StatelessWidget {
  const MediaModelsSection({
    super.key,
    this.store,
    this.service,
    this.registry,
    this.modelsFetcher,
  });

  /// Store override; falls back to the nearest [MediaModelsScope].
  final MediaModelsStore? store;

  /// The active connection, for the editor's base-URL placeholder/default.
  final AgentService? service;

  /// The provider registry: slot rows summarize overrides with the
  /// provider NAME (never the URL), and the slot editor lists the saved
  /// custom providers. `null` summarizes unknown URLs by host.
  final ProviderRegistry? registry;

  /// `/models` fetch override (tests), forwarded to the editor page.
  final ModelsEndpointFetcher? modelsFetcher;

  /// The icon each slot's row (and the model preset combo summary) shows.
  static const slotIcons = faui.MediaModelsSection.slotIcons;

  /// The localized label for [slot] (the raw name for unknown slots).
  static String slotLabelFor(AppLocalizations l10n, String slot) =>
      switch (slot) {
        MediaSlot.imageGeneration => l10n.mediaModelsSlotImageGeneration,
        MediaSlot.audioTts => l10n.mediaModelsSlotAudioTts,
        MediaSlot.musicGeneration => l10n.mediaModelsSlotMusicGeneration,
        MediaSlot.videoGeneration => l10n.mediaModelsSlotVideoGeneration,
        MediaSlot.vision => l10n.mediaModelsSlotVision,
        MediaSlot.transcription => l10n.mediaModelsSlotTranscription,
        _ => slot,
      };

  @override
  Widget build(BuildContext context) => faui.MediaModelsSection(
    store: store,
    mainBaseUrl: service?.activeBaseUrl ?? '',
    registry: registry,
    modelsFetcher: modelsFetcher,
    onSlotEditorOpened: (_) =>
        AppAnalytics.instance.screenOpened('media_slot_picker'),
    onSlotOverrideSaved: (slot) => AppAnalytics.instance.mediaSlotSet(slot),
  );
}
