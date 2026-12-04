// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 IT-API-1: the `jsr.fa.panels.*` bridge — permission-gated on
/// `AppPermissions.panels`, hosted through the shell-installed
/// [FaPanelsHost] seam (the CALLING app's id rides along, I5), and
/// rejected with a distinct shape when no panel-capable host is running.
library;

import 'dart:convert';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_engine.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// The same settle window the engine suites use for the JS round trip.
const settle = Duration(milliseconds: 400);

JsAppInfo _app() => JsAppInfo.fromManifest(
  const {'id': 'demo'},
  bundled: false,
  fallbackId: 'demo',
);

/// Boots an engine whose widget.js docks itself and exports the bridge
/// result (or the rejection shape).
Future<JsAppEngine> _booted(
  MemoryExecutionEnv env, {
  required AppPermissions permissions,
  FaPanelsHost? panelsHost,
  required String script,
}) async {
  await env.writeFile('apps/demo/widget.js', '''
(function() {
  jsr.onEvent(function(actionId, payload) {});
  $script
  jsr.render({type: 'text', data: 'x'});
})();
''');
  final engine = JsAppEngine(
    app: _app(),
    env: env,
    permissions: permissions,
    panelsHost: panelsHost,
  );
  await engine.start();
  await Future<void>.delayed(settle);
  return engine;
}

void main() {
  testWidgets('panels.* without the permission resolve with a denial', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final hostCalls = <String>[];
      final env = MemoryExecutionEnv();
      final engine = await _booted(
        env,
        permissions: const AppPermissions(),
        panelsHost: (appId, {required method, required args}) async {
          hostCalls.add(method);
          return {'open': true};
        },
        script: '''
jsr.fa.panels.open({side: 'left'}).then(function(result) {
  jsr.exportState({result: result});
}, function(error) {
  jsr.exportState({result: {__error: '' + error}});
});
''',
      );
      try {
        final result = jsonEncode(engine.exportedState?['result']);
        expect(result, contains('__error'));
        expect(result, contains('panels permission'));
        expect(hostCalls, isEmpty);
      } finally {
        await engine.dispose();
      }
    });
  });

  testWidgets(
    'granted calls reach the host with the CALLING app id; open, dock, '
    'isOpen pass method+args through',
    (tester) async {
      await tester.runAsync(() async {
        final calls = <Map<String, Object?>>[];
        final env = MemoryExecutionEnv();
        final engine = await _booted(
          env,
          permissions: const AppPermissions(panels: true),
          panelsHost: (appId, {required method, required args}) async {
            calls.add({
              'appId': appId,
              'method': method,
              'side': (args['side'] ?? '').toString(),
            });
            return switch (method) {
              'panels.open' => {'open': true},
              'panels.isOpen' => {'open': true},
              _ => {'side': (args['side'] ?? 'left').toString()},
            };
          },
          script: '''
Promise.all([
  jsr.fa.panels.open({side: 'left'}),
  jsr.fa.panels.dock({side: 'right'}),
  jsr.fa.panels.isOpen()
]).then(function(results) {
  jsr.exportState({result: results});
}, function(error) {
  jsr.exportState({result: {__error: '' + error}});
});
''',
        );
        try {
          final results = engine.exportedState?['result'] as List?;
          expect(results, isNotNull);
          expect(results, [
            {'open': true},
            {'side': 'right'},
            {'open': true},
          ]);
          expect(calls, hasLength(3));
          // Every call names the calling app (I5: own content only) and
          // carries the exact bridge method.
          expect({for (final call in calls) call['appId'] as String}, {'demo'});
          expect([for (final call in calls) call['method'] as String]..sort(), [
            'panels.dock',
            'panels.isOpen',
            'panels.open',
          ]);
          expect(
            calls.singleWhere((c) => c['method'] == 'panels.dock')['side'],
            'right',
          );
        } finally {
          await engine.dispose();
        }
      });
    },
  );

  testWidgets('close resolves through the host too', (tester) async {
    await tester.runAsync(() async {
      final methods = <String>[];
      final env = MemoryExecutionEnv();
      final engine = await _booted(
        env,
        permissions: const AppPermissions(panels: true),
        panelsHost: (appId, {required method, required args}) async {
          methods.add(method);
          return {'open': false};
        },
        script: '''
jsr.fa.panels.close().then(function(result) {
  jsr.exportState({result: result});
}, function(error) {
  jsr.exportState({result: {__error: '' + error}});
});
''',
      );
      try {
        expect(engine.exportedState?['result'], {'open': false});
        expect(methods, ['panels.close']);
      } finally {
        await engine.dispose();
      }
    });
  });

  testWidgets('with the permission but NO host the rejection names the missing '
      'host seam', (tester) async {
    await tester.runAsync(() async {
      final env = MemoryExecutionEnv();
      final engine = await _booted(
        env,
        permissions: const AppPermissions(panels: true),
        script: '''
jsr.fa.panels.isOpen().then(function(result) {
  jsr.exportState({result: result});
}, function(error) {
  jsr.exportState({result: {__error: '' + error}});
});
''',
      );
      try {
        final result = jsonEncode(engine.exportedState?['result']);
        expect(result, contains('__error'));
        expect(result, contains('panels bridge is not available on this host'));
      } finally {
        await engine.dispose();
      }
    });
  });

  testWidgets('an unknown panels method keeps the same rejection shape', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final env = MemoryExecutionEnv();
      final engine = await _booted(
        env,
        permissions: const AppPermissions(panels: true),
        script: '''
jsr.fa.call('panels.bogus', {}).then(function(result) {
  jsr.exportState({result: result});
}, function(error) {
  jsr.exportState({result: {__error: '' + error}});
});
''',
      );
      try {
        final result = jsonEncode(engine.exportedState?['result']);
        expect(result, contains('__error'));
        expect(result, contains('panels bridge is not available on this host'));
      } finally {
        await engine.dispose();
      }
    });
  });

  testWidgets(
    'panels.post/onMessage ride the same permission+host seam (gh-2620 '
    'AC10/AC11); a panels.message event reaches the registered listener',
    (tester) async {
      await tester.runAsync(() async {
        final calls = <Map<String, Object?>>[];
        final env = MemoryExecutionEnv();
        var engineRef = null;
        final engine = await _booted(
          env,
          permissions: const AppPermissions(panels: true),
          panelsHost: (appId, {required method, required args}) async {
            calls.add({
              'appId': appId,
              'method': method,
              'to': (args['to'] ?? '').toString(),
              'type': (args['type'] ?? '').toString(),
            });
            return switch (method) {
              'panels.post' => {'delivered': true},
              _ => {'listening': true},
            };
          },
          script: '''
var got = null;
jsr.fa.panels.onMessage(function(envelope) {
  got = envelope;
  jsr.exportState({got: envelope});
});
jsr.fa.panels.post({to: 'other', type: 'tick', payload: {n: 1}}).then(
  function(result) { jsr.exportState({post: result}); },
  function(error) { jsr.exportState({post: {__error: '' + error}}); });
''',
        );
        engineRef = engine;
        try {
          final post = jsonEncode(engine.exportedState?['post']);
          expect(post, contains('delivered'));
          // The host seam receives the CALLING app id (host-stamped
          // sender — the JS cannot name another from) and the payload.
          final postCall = calls.singleWhere(
            (call) => call['method'] == 'panels.post',
          );
          expect(postCall['appId'], 'demo');
          expect(postCall['to'], 'other');
          expect(postCall['type'], 'tick');
          final registration = calls.singleWhere(
            (call) => call['method'] == 'panels.onMessage',
          );
          expect(registration['appId'], 'demo');
          // The reserved event carries the host-stamped envelope into
          // the JS listener.
          await engineRef.callEvent('panels.message', {
            'from': 'sender',
            'type': 'tick',
            'payload': {'n': 2},
          });
          await Future<void>.delayed(settle);
          final got = engine.exportedState?['got'];
          expect(got, isNotNull);
          expect(got['from'], 'sender');
          expect(got['type'], 'tick');
          expect(got['payload'], {'n': 2});
        } finally {
          await engineRef.dispose();
        }
      });
    },
  );

  testWidgets('panels.post without the permission resolves with a denial', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final env = MemoryExecutionEnv();
      final engine = await _booted(
        env,
        permissions: const AppPermissions(),
        panelsHost: (appId, {required method, required args}) async => {
          'delivered': true,
        },
        script: '''
jsr.fa.panels.post({to: 'other', type: 't', payload: 1}).then(
  function(result) { jsr.exportState({result: result}); },
  function(error) { jsr.exportState({result: {__error: '' + error}}); });
''',
      );
      try {
        final result = jsonEncode(engine.exportedState?['result']);
        expect(result, contains('__error'));
        expect(result, contains('panels permission'));
      } finally {
        await engine.dispose();
      }
    });
  });
}
