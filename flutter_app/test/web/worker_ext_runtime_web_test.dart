// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2615 reproduction: `AppExtensionService` fed EVERY runtime the flutter_js
// send-message bootstrap, so `WebWorkerExtRuntime` — which needs the
// post-message transport — threw
// `ext: send-message transport requires the flutter_js sendMessage global`
// during worker script evaluation and no product extension could ever commit
// on web (the drive pane stayed blank forever).
//
// Runs on the CHROME platform only (real `Worker` + blob URLs; the conditional
// imports resolve the web twins):
//   flutter test test/web --platform chrome
// The default VM suite skips it via @TestOn('browser').
@TestOn('browser')
library;

import 'dart:convert';

import 'package:fa/services/ext/app_extension_service.dart';
import 'package:fa/services/ext/web_worker_ext_runtime.dart';
import 'package:flutter_agent_harness/src/drive/jsr_drive_bridge.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_bootstrap_js.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';
import 'package:flutter_test/flutter_test.dart';

/// The staged example-drive extension: registers a zero-network provider
/// (the required `list` + `quota` methods as functions) at bootstrap time —
/// the commit then carries the buffered drive registration.
const String _kDriveMainJs = '''
'use strict';
jsr.ext.drives.registerProvider({
  id: 'example-drive',
  capabilities: { changes: false, versions: false, rename: false },
  methods: {
    list: function (args) { return { items: [], nextCursor: null }; },
    quota: function (args) { return { used: 1, limit: 10 }; }
  }
});
''';

Future<(ExtensionStore, MemoryExecutionEnv)> _seedDriveExtension() async {
  final env = MemoryExecutionEnv(cwd: '/proj');
  final store = ExtensionStore(env: env, projectDir: '/proj', userDir: '/user');
  final files = <String, String>{'manifest.json': '', 'main.js': _kDriveMainJs};
  files['manifest.json'] = jsonEncode({
    'name': 'example-drive',
    'version': '1.0.0',
    'platforms': ['web', 'macos', 'linux', 'windows', 'android', 'ios'],
    'capabilities': {'drive': true},
  });
  await store.write(
    'example-drive',
    files: files,
    trust: TrustRecord(
      source: ExtTrustSource.local,
      sourceRef: '/proj/.fah/js-ext/example-drive',
      contentSha256: extContentHash(files),
      capabilities: const {},
      grantedAt: DateTime.utc(2026),
    ),
  );
  return (store, env);
}

void main() {
  test('web-worker runtime carries the post-message bootstrap (gh-2615)', () {
    final bootstrap = WebWorkerExtRuntime().extBootstrapJs;
    expect(bootstrap, kExtBootstrapWebWorkerJs);
    // The send-message transport must never reach a browser worker: its
    // first statement throws without the flutter_js `sendMessage` global.
    expect(bootstrap.contains('sendMessage'), isFalse);
    expect(bootstrap.contains(kExtTransportPostMessageJs.trim()), isTrue);
    expect(bootstrap.contains(kExtBootstrapCoreJs.trim()), isTrue);
  });

  test(
    'request IDs route concurrent out-of-order responses correctly',
    () async {
      final runtime = WebWorkerExtRuntime();
      addTearDown(runtime.dispose);
      await runtime.start(
        bootstrapJs: kExtBootstrapWebWorkerJs,
        mainJs: '''
globalThis.delayValue = function (value, delay) {
  return new Promise(function (resolve) {
    setTimeout(function () { resolve(value); }, delay);
  });
};
''',
        bridges: (method, args) async => null,
      );

      final slow = runtime.invoke('delayValue', ['slow', 40]);
      final fast = runtime.invoke('delayValue', ['fast', 0]);
      expect(await fast, 'fast');
      expect(await slow, 'slow');
    },
  );

  test('production wiring: a real WebWorkerExtRuntime commits and registers '
      'the example-drive provider (gh-2615)', () async {
    final (store, env) = await _seedDriveExtension();
    final bridge = JsrDriveBridge();
    // Production wiring on chrome: the default per-build factory creates
    // a REAL WebWorkerExtRuntime per extension; the bootstrap selection
    // under test happens inside the host/start path.
    final service = AppExtensionService(
      env: env,
      store: store,
      driveBridge: bridge,
    );
    addTearDown(service.dispose);

    final report = await service.load(platform: ExtPlatformTag.web);

    expect(
      report.errors,
      isEmpty,
      reason:
          'the worker must bootstrap, commit, and register — '
          'got: ${report.errors}',
    );
    expect(report.loaded, ['example-drive']);

    // `jsr.ext.drives.registerProvider` landed: the bridge resolves the
    // provider the worker registered, and a method call round-trips the
    // real worker (bridge request → JS function → reply).
    final registration = bridge.resolve('example-drive');
    expect(registration, isNotNull);
    expect(registration!.providerId, 'example-drive');
    final quota = await registration.invoke('quota', <String, dynamic>{});
    expect(quota, {'used': 1, 'limit': 10});
  });
}
