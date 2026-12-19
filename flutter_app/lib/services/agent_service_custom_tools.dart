// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Lazy, per-AgentService ownership of product custom-tool JSR engines.
library;

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/custom_tools.dart';
import 'package:fa/services/product_config_loader.dart';

final _bindings = Expando<List<CustomToolBinding>>();

extension AgentServiceCustomTools on AgentService {
  void startCustomTools() {
    if (_bindings[this] != null) return;
    final product = loadInjectedProductConfig();
    if (product.customTools.isEmpty) return;
    try {
      final bindings = buildCustomToolBindings(product);
      _bindings[this] = bindings;
      _registerCustomToolBindings(bindings);
    } on Object catch (error) {
      AppLog.i(
        'custom-tools',
        'custom tools unavailable (${error.runtimeType})',
      );
    }
  }

  void _registerCustomToolBindings(List<CustomToolBinding> bindings) {
    for (final binding in bindings) {
      final name = binding.tool.name;
      toolsAvailability.registerLateTools([binding.tool], availabilityId: name);
      toolsAvailability.setAbsentReasonOverride(name, null);
    }
  }

  Future<void> disposeCustomTools() async {
    final bindings = _bindings[this];
    if (bindings == null) return;
    _bindings[this] = null;
    for (final binding in bindings) {
      await binding.dispose();
    }
  }
}
