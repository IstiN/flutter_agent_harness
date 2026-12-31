// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';


import 'package:fa/services/analytics.dart';

import 'package:fa/ui/screens/settings.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';

import 'wide_layout_shell.dart';
/// Settings navigation owned by the responsive messenger shell. Wide
/// layouts keep categories in the ordinary sidebar and replace only the
/// transcript; narrow layouts use a full-route category drill-down.
extension WideLayoutShellSettings on WideLayoutShellState {
  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildSettingsPanel({bool collapsed = false}) {
    // Narrow only: the floating dock scrolls over the category list, so its
    // occupied height is reserved as scroll padding. The reserve is read
    // INSIDE the panel's build (reserveDock) — the State context here sits
    // above the Scaffold, where the extendBody-inflated MediaQuery does
    // not exist yet, so the ≥64pt gate would always see the raw 34pt home
    // indicator and the reserve would silently be 0 on the phone (review
    // blocker, PR #2112). Desktop sidebars keep the legacy geometry.
    return SettingsCategoryPanel(
      selected: settingsCategory,
      collapsed: collapsed,
      reserveDock: isNarrow,
      onSelected: (category) {
        settingsCategory = category;
        selectSection(WideShellSection.settings);
      },
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildSettingsArea() {
    return SettingsScreen(
      sessionManager: widget.manager,
      service: widget.manager.active?.service,
      env: widget.manager.env,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
      layoutStore: widget.layoutStore,
      category: settingsCategory,
      embedded: true,
      onBack: () => selectSection(WideShellSection.chats),
    );
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openSettings() async {
    AppAnalytics.instance.settingsOpened();
    if (!mounted) return;
    final service = widget.manager.active?.service;
    if (isNarrow) {
      // SettingsScreen owns its SafeArea. Wrapping the route in another
      // right inset would shrink every category twice on Duo.
      await pushFaPage<void>(
        context,
        SettingsScreen(
          sessionManager: widget.manager,
          service: service,
          env: widget.manager.env,
          registry: widget.registry,
          lastConnectionStore: widget.lastConnectionStore,
          layoutStore: widget.layoutStore,
          categorized: true,
        ),
      );
      return;
    }
    selectSection(WideShellSection.settings);
  }
}
