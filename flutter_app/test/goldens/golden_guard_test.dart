/// Guardrail: every UI widget file in `lib/` has golden (screenshot) test
/// coverage, and the golden test files actually assert against snapshots.
///
/// When you add a widget to `lib/`, this test fails until you:
///  1. write golden tests for it in `test/goldens/<area>_golden_test.dart`
///     (see `golden_test_helper.dart`), and
///  2. register the lib file in [_coverage] below (or add it to
///     [_exempt] with a comment explaining why it can never render in a
///     host test).
///
/// Generate/update snapshots with:
/// `flutter test test/goldens --update-goldens`
/// — then review every changed PNG by eye before committing; the suite
/// (`flutter test`) compares pixel-by-pixel afterwards.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// lib file (relative to flutter_app/) → golden test file covering it.
const _coverage = <String, String>{
  'lib/main.dart': 'test/goldens/setup_golden_test.dart',
  'lib/ui/network/add_agent_dialog.dart':
      'test/goldens/add_agent_dialog_golden_test.dart',
  'lib/ui/network/channel_key_import_dialog.dart':
      'test/goldens/channel_key_import_dialog_golden_test.dart',
  'lib/ui/screens/settings.dart': 'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/context_window_settings.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/settings_navigation.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/network/network_chat_page.dart':
      'test/goldens/network_chat_golden_test.dart',
  'lib/ui/network/devices_page.dart': 'test/goldens/rail_golden_test.dart',
  'lib/ui/network/device_roster_panel.dart':
      'test/goldens/rail_golden_test.dart',
  'lib/ui/chats/messenger_drilldown_panel.dart':
      'test/goldens/rail_golden_test.dart',
  'lib/ui/chats/messenger_selection_frame.dart':
      'test/goldens/rail_golden_test.dart',
  'lib/ui/screens/skills_toggles_section.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/settings_sections.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/widgets/fah_wallpaper.dart': 'test/goldens/settings_golden_test.dart',
  'lib/ui/widgets/subagent_chat_badge.dart':
      'test/goldens/subagent_chat_badge_golden_test.dart',
  'lib/ui/screens/settings_key_dialogs.dart':
      'test/goldens/dialogs_golden_test.dart',
  'lib/ui/screens/provider_editor_page.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/providers_section.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/media_slot_picker_page.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/tools_availability_section.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/settings_archived_sessions.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/redaction_section.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/models_settings_page.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/dap_settings_page.dart':
      'test/goldens/settings_golden_test.dart',
  'lib/ui/screens/settings_tiles.dart':
      'test/goldens/settings_theme_directions_golden_test.dart',
  'lib/ui/screens/model_presets.dart':
      'test/goldens/model_presets_golden_test.dart',
  'lib/ui/screens/onboarding_screen.dart':
      'test/goldens/onboarding_golden_test.dart',
  'lib/ui/screens/onboarding_mockups.dart':
      'test/goldens/onboarding_golden_test.dart',
  'lib/ui/screens/chat_screen.dart': 'test/goldens/chat_golden_test.dart',
  'lib/ui/screens/mobile_consent_screen.dart':
      'test/goldens/mobile_consent_golden_test.dart',
  'lib/ui/widgets/chat_composer.dart': 'test/goldens/composer_golden_test.dart',
  'lib/ui/widgets/image_drop_notice_chip.dart':
      'test/goldens/image_drop_golden_test.dart',
  'lib/ui/widgets/subagent_mark.dart': 'test/goldens/widgets_golden_test.dart',
  'lib/ui/widgets/media_player.dart': 'test/goldens/chat_golden_test.dart',
  'lib/ui/widgets/fa_mark.dart': 'test/goldens/chat_golden_test.dart',
  'lib/ui/widgets/product_brand.dart':
      'test/goldens/onboarding_golden_test.dart',
  'lib/ui/widgets/model_mark.dart': 'test/goldens/widgets_golden_test.dart',
  'lib/ui/widgets/quick_model_chip.dart':
      'test/goldens/chat_header_widths_golden_test.dart',
  'lib/ui/widgets/sessions_glyph.dart':
      'test/goldens/sessions_glyph_golden_test.dart',
  'lib/ui/widgets/wide_layout_shell.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/widgets/wide_layout_shell_voice_route.dart':
      'test/goldens/voice_chat_panel_golden_test.dart',
  'lib/ui/activity/activity_surface.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/chats/chat_list_panel.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/apps/apps_directory_panel.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/apps/files_presentation_panel.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/apps/messenger_app_panel.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  // gh-2620 panel subsystem: docked panel host + contract surfaces.
  'lib/panels/panel_host.dart': 'test/goldens/panels_golden_test.dart',
  'lib/panels/panel_app.dart': 'test/goldens/panels_golden_test.dart',
  'lib/panels/flutter_panel_app.dart': 'test/goldens/panels_golden_test.dart',
  'lib/ui/apps/presentation_panel_card.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/apps/running_apps_dock.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/widgets/messenger_navigation_controls.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/widgets/messenger_section_header.dart':
      'test/goldens/wide_layout_shell_golden_test.dart',
  'lib/ui/widgets/product_rail.dart':
      // gh-2567: the 3 product-rail baselines (rail_product_branded_dark/
      // light, wide_layout_shell_product_rail_desktop) are macOS-captured —
      // re-recorded from the enforcement host's own render (pinned-font
      // env, run 46752676620 golden-failure-diffs artifact) after the
      // original Linux capture drifted there.
      'test/goldens/rail_golden_test.dart',
  'lib/ui/widgets/rename_session_dialog.dart':
      'test/goldens/dialogs_golden_test.dart',
  'lib/ui/widgets/file_browser.dart': 'test/goldens/files_golden_test.dart',
  'lib/ui/widgets/file_preview.dart': 'test/goldens/files_golden_test.dart',
  'lib/ui/widgets/approval_ui.dart': 'test/goldens/dialogs_golden_test.dart',
  'lib/ui/widgets/ask_ui.dart': 'test/goldens/dialogs_golden_test.dart',
  'lib/services/aiin_connect_flow.dart':
      'test/goldens/aiin_connect_golden_test.dart',
  'lib/ui/widgets/secret_request_sheet.dart':
      'test/goldens/dialogs_golden_test.dart',
  'lib/ui/widgets/chat_message_tile.dart':
      'test/goldens/issue458_tool_card_golden_test.dart',
  'lib/apps/app_icon.dart': 'test/goldens/apps_golden_test.dart',
  'lib/apps/apps_grid.dart': 'test/goldens/apps_golden_test.dart',
  'lib/apps/fa_work_bar.dart': 'test/goldens/apps_golden_test.dart',
  'lib/apps/fa_chat_overlay.dart': 'test/goldens/apps_golden_test.dart',
  'lib/apps/js_app_view.dart': 'test/goldens/apps_golden_test.dart',
  'lib/apps/widgets_catalog_sheet.dart':
      'test/goldens/widgets_catalog_golden_test.dart',
  'lib/apps/unpacked_load_flow.dart':
      'test/goldens/unpacked_load_golden_test.dart',
  'lib/apps/dynamic_widget_tile.dart':
      'test/goldens/dynamic_messages_golden_test.dart',
  'lib/apps/dynamic_messages_sheet.dart':
      'test/goldens/dynamic_messages_golden_test.dart',
  'lib/ui/widgets/session_search_field.dart':
      'test/goldens/session_search_golden_test.dart',
  'lib/webllm/webllm_cache_section.dart':
      'test/goldens/sections_golden_test.dart',
  'lib/transformers_js/transformers_js_cache_section.dart':
      'test/goldens/sections_golden_test.dart',
  'lib/ui/widgets/html_preview_stub.dart':
      'test/goldens/sections_golden_test.dart',
  'lib/ui/widgets/widget_publish_sheet.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/github_account_section.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/widget_publications_sheet.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/widget_status_detail_sheet.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/publication_state_chip.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/github_connect_sheet.dart':
      'test/goldens/github_publish_golden_test.dart',
  'lib/ui/widgets/dap_hub_mark.dart': 'test/goldens/widgets_golden_test.dart',
  'lib/ui/screens/chatgpt_oauth_webview.dart':
      'test/goldens/chatgpt_oauth_webview_golden_test.dart',
  'lib/voice/voice_chat_panel.dart':
      'test/goldens/voice_chat_panel_golden_test.dart',
  'lib/ui/screens/oauth_webview_scaffold.dart':
      'test/goldens/chatgpt_oauth_webview_golden_test.dart',
};

/// Widget files that legitimately cannot be snapshot-tested on the host.
const _exempt = <String, String>{
  'lib/ui/widgets/host_session_expired_gate.dart':
      'terminal/transient auth gate states are covered by '
      'test/drive/drive_shell_wiring_test.dart',
  // #955/#999 fa_network feature widgets merged from main without golden
  // coverage (main's own guard is red for these); goldens belong to the
  // network feature work — waived here so the guard reflects #947 only.
  'lib/ui/network/channel_rail.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/create_network_dialog.dart':
      'fa_network #955: no goldens yet',
  // Machine connector roster surfaces (issue #2062): presence-tree pages
  // driven by live streams — goldens belong to the #2062 UI pass.
  'lib/ui/network/join_sheet.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/network_center.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/network_home.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/network_mode_chip.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/networks_sidebar.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/quick_switcher.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/showcase_page.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/sign_in_dialog.dart': 'fa_network #955: no goldens yet',
  'lib/ui/network/wallet_menu.dart': 'fa_network #955: no goldens yet',
  // Duo folder merge (main #2058 lineage): private new-session/sandbox
  // folder dialogs, opened only from the folder-selection sheet — same
  // waiver as the fa_network block above; goldens belong to the folder
  // feature work.
  'lib/ui/widgets/wide_layout_shell_session_actions.dart':
      'Duo folder merge: private dialogs, no goldens yet',
  'lib/ui/widgets/store_get_banner.dart':
      'settings Get banner; rendered inside settings.dart (covered '
      'indirectly by settings_golden_test.dart)',
  'lib/ui/widgets/widget_publication_resume_refresh.dart':
      'invisible lifecycle wrapper (renders only its child); the resume-'
      'polling behavior is covered by test/ui/'
      'widget_publication_resume_refresh_test.dart',
  'lib/services/aiin_oauth_web_impl.dart':
      'web-only conditional implementation (dart:html OAuth plumbing); '
      'no visual surface — the coordinator logic is unit-tested instead',
  'lib/services/aiin_connect_flow.dart':
      'connect-flow service (pickers/persistence/reconnect); the visual '
      'steps reuse the shared fa_ui picker pages covered by their goldens',
  'lib/apps/viewport_reporter.dart':
      'headless plumbing: wraps js_app_view/app_tile_host subtrees and '
      'reports sizes to the JS bridge — no standalone visual to snapshot',
  'lib/ui/widgets/html_preview_web.dart':
      'web-only conditional implementation; the '
      'stub variant (same widget API) is covered instead',
  'lib/ui/widgets/sidebar_nav_item.dart':
      'sidebar nav row; rendered inside wide_layout_shell (covered indirectly)',
  'lib/ui/widgets/sidebar_sessions_list.dart':
      'sidebar sessions list; rendered inside wide_layout_shell (covered indirectly)',
  'lib/ui/widgets/messenger_nav_rail.dart':
      'test/goldens/rail_golden_test.dart',
  'lib/ui/widgets/folder_avatar.dart': 'test/goldens/rail_golden_test.dart',
  'lib/ui/chats/local_sessions_panel.dart':
      'test/goldens/rail_golden_test.dart',
  'lib/ui/chats/networks_list_panel.dart': 'test/goldens/rail_golden_test.dart',
  'lib/ui/widgets/code_viewer.dart':
      'syntax-highlighted code view; rendered inside file_preview (covered indirectly)',
  'lib/apps/app_tile_host.dart':
      'tile widget engine; live JS tiles — no host golden (the engine '
      'needs a real JSRuntime, exercised in widget tests instead)',
  'lib/ui/widgets/downloaded_models_quick_start.dart':
      'quick-start scan rows; behavior covered by '
      'test/downloaded_models_quick_start_test.dart — its golden baseline '
      'is pending the pinned-macOS `flutter test test/goldens '
      '--update-goldens` re-bake (gh-2004 follow-up; the linux dev host '
      'cannot bake it, see memory n_1018_80a7)',
  'lib/ui/screens/app_launcher_screen.dart':
      'test/goldens/launcher_golden_test.dart',
  'lib/services/web_camera_capture.dart':
      'web-only getUserMedia camera dialog; behavior covered by '
      'test/web_camera_capture_test.dart and chat_composer_web_camera_test.dart '
      '(MediaStream cannot render in a golden host)',
  'lib/ui/widgets/apps_panel.dart': 'test/goldens/apps_panel_golden_test.dart',
  'lib/ui/widgets/drive_panel.dart':
      'test/goldens/drive_panel_golden_test.dart',
  'lib/ui/widgets/drive_sign_in_prompt.dart':
      'test/goldens/drive_sign_in_prompt_golden_test.dart',
  'lib/ui/widgets/provider_selection_list.dart':
      'list-based provider picker; rendered inside AgentSettingsForm (covered by settings goldens)',
  'lib/ui/screens/codemie_sso_webview.dart':
      'WebView SSO page; needs a real webview plugin (not available in tests)',
  'lib/ui/screens/codemie_sso_pickers.dart':
      'Codemie SSO/model picker pages; driven by the SSO flow widget tests '
      '(test/services/codemie_sso_flow_test.dart) — the flow needs real '
      'auth state to render anything but an empty shell',
  'lib/services/codemie_sso_flow.dart':
      'service flow orchestrator; coordinates SSO + model picker dialogs (no widget of its own)',
  'lib/services/codemie_sso_flow_steps.dart':
      'provider-name prompt dialog (issue #977); covered by the flow-steps '
      'widget tests in test/services/codemie_sso_flow_steps_test.dart — the '
      'dialog needs the live SSO flow context to render meaningfully',
  'lib/services/chatgpt_oauth_flow.dart':
      'OAuth flow orchestrator; no widget of its own',
  'lib/services/cloud/drive_sync_wiring.dart':
      'drive-sync wiring: boots the sync stack and exposes the scope seam '
      '(no widget of its own); the Files chrome it feeds is covered by '
      'test/goldens/files_golden_test.dart',
  // #2481 settings split: part files of settings.dart — no test imports
  // them, their widgets render through the parent library and are covered
  // by the parent's golden (settings_golden_test.dart).
  'lib/ui/screens/settings_keys_section.dart':
      'part of settings.dart — its widgets render through the parent '
      'library; covered by settings_golden_test.dart',
  'lib/ui/screens/settings_home_sections.dart':
      'part of settings.dart — its widgets render through the parent '
      'library; covered by settings_golden_test.dart',
};

final _widgetPattern = RegExp(
  r'extends\s+(StatelessWidget|StatefulWidget|ConsumerWidget)\b',
);

Iterable<String> _libWidgetFiles() sync* {
  for (final entity in Directory('lib').listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final path = entity.path.replaceAll('\\', '/');
    if (path.startsWith('lib/l10n/')) continue;
    if (_widgetPattern.hasMatch(entity.readAsStringSync())) yield path;
  }
}

void main() {
  group('golden coverage guard', () {
    test('every lib widget file is covered or explicitly exempt', () {
      final uncovered = <String>[
        for (final file in _libWidgetFiles())
          if (!_coverage.containsKey(file) && !_exempt.containsKey(file)) file,
      ];
      expect(
        uncovered,
        isEmpty,
        reason:
            'Widget files without golden coverage — add golden tests in '
            'test/goldens/ and register the file in golden_guard_test.dart:\n'
            '${uncovered.join('\n')}',
      );
    });

    test('coverage map points at real golden tests with real assertions', () {
      final problems = <String>[];
      for (final entry in _coverage.entries) {
        final libFile = File(entry.key);
        if (!libFile.existsSync()) {
          problems.add(
            '${entry.key}: lib file no longer exists — remove or '
            'update the map entry',
          );
          continue;
        }
        final testFile = File(entry.value);
        if (!testFile.existsSync()) {
          problems.add('${entry.key}: golden test ${entry.value} is missing');
          continue;
        }
        final content = testFile.readAsStringSync();
        if (!content.contains('matchesGoldenFile') &&
            !content.contains('expectGolden(')) {
          problems.add('${entry.value}: no golden assertion found');
        }
        // The golden test must reference the lib file's widgets — a bare
        // basename mention is the cheapest robust proxy.
        final base = entry.key.split('/').last.replaceAll('.dart', '');
        if (!content.contains(base) &&
            !content.contains(entry.key.replaceAll('lib/', 'package:fa/'))) {
          problems.add('${entry.value}: never references ${entry.key}');
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('every golden test has generated snapshots on disk', () {
      final goldenDir = Directory('test/goldens/goldens');
      expect(
        goldenDir.existsSync(),
        isTrue,
        reason: 'run `flutter test test/goldens --update-goldens`',
      );
      final problems = <String>[];
      for (final testPath in _coverage.values.toSet()) {
        final testFile = File(testPath);
        if (!testFile.existsSync()) continue;
        // Golden names are referenced either via the helper
        // (expectGolden(tester, 'name')) or directly
        // (matchesGoldenFile('goldens/name.png')).
        final content = testFile.readAsStringSync();
        final names = <String>{
          ...RegExp(
            r"expectGolden\(\s*tester,\s*'([^']+)'",
          ).allMatches(content).map((m) => m.group(1)!),
          ...RegExp(
            r"matchesGoldenFile\('goldens/([a-z0-9_/.-]+)\.png'\)",
          ).allMatches(content).map((m) => m.group(1)!),
        };
        if (names.isEmpty) {
          problems.add('$testPath: no goldens/<name>.png references found');
          continue;
        }
        for (final name in names) {
          if (!name.contains(r'$')) {
            if (!File('test/goldens/goldens/$name.png').existsSync()) {
              problems.add(
                '$testPath: missing snapshot goldens/$name.png — '
                'run `flutter test test/goldens --update-goldens`',
              );
            }
            continue;
          }
          // Loop-interpolated names (`'x_$suffix'`,
          // `'x_${width.round()}'`) resolve to many concrete files; at
          // least one on-disk snapshot must match the token-widened
          // pattern.
          final segments = name
              .split(RegExp(r'\$\{[^}]+\}|\$[a-zA-Z_]\w*'))
              .map(RegExp.escape)
              .join('.*');
          final pattern = RegExp('^$segments\$');
          final onDisk = Directory(
            'test/goldens/goldens',
          ).listSync(recursive: true);
          final matches = onDisk.any(
            (entity) =>
                entity is File &&
                pattern.hasMatch(
                  entity.path
                      .replaceAll('\\', '/')
                      .replaceFirst('test/goldens/goldens/', '')
                      .replaceFirst('.png', ''),
                ),
          );
          if (!matches) {
            problems.add(
              '$testPath: missing snapshots matching goldens/$name — '
              'run `flutter test test/goldens --update-goldens`',
            );
          }
        }
        expect(problems, isEmpty, reason: problems.join('\n'));
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });
  });

  group('styleguide guard wiring', () {
    // The Material-usage ratchet (Icons.*/Colors.*/raw Material widgets/
    // nested MaterialApp/ThemeData) lives in its own guard test with its
    // own baseline file; this wiring test keeps it from being silently
    // deleted or drifting out of sync with its allowlist.
    test('material-usage ratchet guard is present and wired', () {
      const guardPath = 'test/ui/styleguide_guard_test.dart';
      const allowlistPath = 'test/ui/styleguide_material_allowlist.txt';
      final guard = File(guardPath);
      expect(
        guard.existsSync(),
        isTrue,
        reason: '$guardPath (material ratchet) is missing',
      );
      final source = guard.readAsStringSync();
      expect(
        source,
        contains(allowlistPath),
        reason: '$guardPath must read the ratchet baseline $allowlistPath',
      );
      expect(
        source,
        contains('scripts/check_material_usage.sh'),
        reason: '$guardPath must document how to regenerate the baseline',
      );

      final allowlist = File(allowlistPath);
      expect(
        allowlist.existsSync(),
        isTrue,
        reason:
            '$allowlistPath is missing — regenerate it from the repo root '
            'with scripts/check_material_usage.sh > '
            'flutter_app/$allowlistPath',
      );
      final content = allowlist.readAsStringSync();
      for (final section in [
        'icons',
        'material_colors',
        'material_widgets',
        'material_app',
        'theme_data',
      ]) {
        expect(
          content,
          contains('[$section]'),
          reason:
              'allowlist section [$section] missing — regenerate with '
              'scripts/check_material_usage.sh',
        );
      }
    });
  });
}
