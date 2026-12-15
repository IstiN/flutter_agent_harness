// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Late installation of the product's Swagger-generated host API family.
/// Every AgentService clone installs the same parsed document into its own
/// registry; [HostApiBootstrap] owns the shared cache and tested lifecycle.
library;

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/host_api_bootstrap.dart';
import 'package:fa/services/product_config_loader.dart';

final _installs = Expando<Future<void>>();
final _bootstrap = HostApiBootstrap();

extension AgentServiceHostApi on AgentService {
  /// Starts the best-effort install. Stock profiles return synchronously and
  /// perform no network I/O. The availability gate owns enablement after the
  /// late family arrives, including a persisted `ain: false` user toggle.
  void startHostApiTools() {
    _installs[this] ??= _bootstrap.install(
      loadInjectedProductConfig(),
      register: (tools) {
        toolsAvailability.registerLateTools(tools);
        final namespace =
            loadInjectedProductConfig().hostConnection?.tools?.namespace;
        if (namespace != null) {
          toolsAvailability.setAbsentReasonOverride(namespace, null);
        }
      },
      disposed: () => disposed,
      log: (message) => AppLog.i('host-api', message),
    );
  }
}
