// Real-engine tests for FlutterJsExtRuntime (contract section 14) — tagged
// `integration` and skipped cleanly when the flutter_js native binding cannot
// load on the test host (the deterministic app suite lives in
// app_extension_service_test.dart).
//
// Protocol coverage: commit/ping round-trip, sync + Promise invoke results
// over the __ext_host channel, the fs bridge round-trip, invoke timeout
// disposal, and the __extFatal path.
@Tags(['integration'])
library;

import 'dart:async';

import 'package:fa/services/ext/flutter_js_ext_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_bootstrap_js.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_protocol.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:flutter_js/flutter_js.dart';

/// Send-message transport verbatim (the production bootstrap is composed by
/// AppExtensionService; the runtime only receives the source).
const String _kBootstrapTransportOnly = '''
(function (g) {
  'use strict';
  g.__extEngineId = 'flutter-js';
  if (typeof sendMessage !== 'function') {
    throw new Error('ext: send-message transport requires the flutter_js sendMessage global');
  }
  g.__extTransport = {
    call: function (method, args) {
      var s = g.__extNextSeq();
      var p = g.__extExpect(s);
      sendMessage('__ext_host', JSON.stringify({ seq: s, method: method, args: args === undefined ? {} : args }));
      return p;
    }
  };
})(globalThis);
''';

/// Full test bootstrap: the verbatim transport above plus the shared core
/// (`jsr`, `__extNextSeq`/`__extExpect`, commit/ping/invoke) exactly as
/// AppExtensionService composes it for production. Without the core, main.js
/// fails with "Can't find variable: jsr" — the tests only appeared green on
/// hosts where the flutter_js engine probe failed and every test skipped.
const String _kBootstrapJs =
    '$_kBootstrapTransportOnly\n;\n$kExtBootstrapCoreJs';

Future<FlutterJsExtRuntime> _start(
  String mainJs,
  ExtBridgeHandler bridges,
) async {
  final runtime = FlutterJsExtRuntime();
  await runtime.start(
    bootstrapJs: _kBootstrapJs,
    mainJs: mainJs,
    bridges: bridges,
  );
  return runtime;
}

Future<Object?> _nullBridge(String method, Map<String, dynamic> args) async =>
    null;

/// Probe: true when a real flutter_js engine works on this host.
Future<bool> _probeEngine() async {
  JavascriptRuntime? probe;
  try {
    probe = getJavascriptRuntime();
    final result = probe.evaluate('1 + 1');
    return !result.isError && result.stringResult == '2';
  } catch (_) {
    return false;
  } finally {
    try {
      probe?.dispose();
    } catch (_) {}
  }
}

/// Probed once in setUpAll (outside a test zone flutter_js's fetch/XHR
/// bootstrap crashes the loader, so the probe cannot run at load time).
var _engineAvailable = false;

/// Returns true when the host cannot load a real engine and the caller must
/// bail. `markTestSkipped` only marks the test — execution continues, so a
/// later engine-load throw would still fail it (the guard must halt too).
bool _skipWithoutEngine() {
  if (!_engineAvailable) {
    markTestSkipped('flutter_js engine not available on this host');
    return true;
  }
  return false;
}

Future<void> main() async {
  // flutter_js loads its JS bridge from assets — the services binding
  // must exist before the probe touches the asset bundle.
  TestWidgetsFlutterBinding.ensureInitialized();

  // Pure protocol tables (issue #568): no engine, no probe — dispatch,
  // shaping and pending-drain helpers must hold without flutter_js.
  group('ext host protocol tables (pure)', () {
    test('routeExtHostMessage dispatches fatal, then invoke, then seq', () {
      expect(
        routeExtHostMessage(const {'fatal': 'boom'}),
        isA<ExtHostFatal>().having((f) => f.message, 'message', 'boom'),
      );
      expect(
        routeExtHostMessage(const {'fatal': 'boom', 'invoke': 1}),
        isA<ExtHostFatal>().having((f) => f.message, 'message', 'boom'),
        reason: 'fatal outranks every other key',
      );
      expect(
        routeExtHostMessage(const {'invoke': 3, 'ok': true, 'value': 'v'}),
        isA<ExtHostInvokeReply>()
            .having((r) => r.handle, 'handle', 3)
            .having((r) => r.ok, 'ok', isTrue),
      );
      expect(
        routeExtHostMessage(const {
          'seq': 1,
          'method': 'fs.read',
          'args': {'a': 1},
        }),
        isA<ExtHostBridgeRequest>()
            .having((r) => r.seq, 'seq', 1)
            .having((r) => r.method, 'method', 'fs.read'),
      );
      expect(
        routeExtHostMessage(const {'seq': '1', 'method': 'fs.read'}),
        const ExtHostIgnore(),
        reason: 'non-int seq is ignored',
      );
      expect(
        routeExtHostMessage(const {'invoke': 1, 'seq': 2, 'method': 'm'}),
        isA<ExtHostInvokeReply>(),
        reason: 'invoke outranks seq',
      );
      expect(routeExtHostMessage(const {}), const ExtHostIgnore());
      expect(routeExtHostMessage('nope'), const ExtHostIgnore());
    });

    test('extBridgeMethod and extBridgeArgs normalize the bridge surface', () {
      expect(extBridgeMethod('fs.read'), 'fs.read');
      expect(extBridgeMethod(42), '');
      expect(extBridgeMethod(null), '');

      final args = extBridgeArgs(const {'a': 1});
      expect(args, {'a': 1});
      expect(
        identical(args, const {'a': 1}),
        isFalse,
        reason: 'args must be a copy the handler may mutate',
      );
      expect(extBridgeArgs('nope'), isEmpty);
      expect(extBridgeArgs(null), isEmpty);
    });

    test('runExtBridge routes through the handler and traps throws', () async {
      final ok = await runExtBridge(
        (method, args) async => '$method:${args['p']}',
        'fs.read',
        {'p': 'x'},
      );
      expect(ok, (ok: true, value: 'fs.read:x', error: null));

      final failed = await runExtBridge(
        (method, args) => throw StateError('nope'),
        'fs.read',
        {},
      );
      expect(failed.ok, isFalse);
      expect(
        failed.error,
        contains('Bad state: nope'),
        reason: 'the bridge reports the error instead of crashing the zone',
      );
    });

    test('extBridgeReply shapes ok and error transports by seq', () {
      expect(extBridgeReply(1, (ok: true, value: {'x': 1}, error: null)), {
        'seq': 1,
        'ok': true,
        'value': {'x': 1},
      });
      expect(extBridgeReply(2, (ok: false, value: null, error: 'nope')), {
        'seq': 2,
        'ok': false,
        'error': 'nope',
      });
    });

    test('failPendingCompleters drains pending values as errors', () {
      final pending = <Completer<Object?>>[
        Completer<Object?>(),
        Completer<Object?>(),
      ];
      pending.first.complete('already done');
      failPendingCompleters(
        pending,
        const ExtProtocolException('runtime disposed'),
      );
      expect(
        pending.first.isCompleted,
        isTrue,
        reason: 'completed completers are skipped, not double-completed',
      );
      expect(() => pending.last.future, throwsA(isA<ExtProtocolException>()));
    });
  });
  group('FlutterJsExtRuntime (real engine)', () {
    setUpAll(() async {
      _engineAvailable = await _probeEngine();
    });
    test('commit round-trip: registrations surface after start', () async {
      if (_skipWithoutEngine()) return;
      final mainJs = '''
jsr.ext.registerTool({ name: 'ext_hello', description: 'greets', call: function (args) { return { text: 'hi ' + args.name }; } });
jsr.ext.onHook('onSessionEnd', function () {});
''';
      final runtime = await _start(mainJs, _nullBridge);
      try {
        final commit =
            await runtime.invoke(ExtJsGlobals.commit, const []) as Map;
        final tools = (commit['tools'] as List).cast<Map>();
        expect(tools.single['name'], 'ext_hello');
        expect(tools.single['handle'], 1);
        expect(commit['hooks'], hasLength(1));
        expect(await runtime.invoke(ExtJsGlobals.ping, const []), 'flutter-js');
      } finally {
        await runtime.dispose();
      }
    });

    test('invoke round-trip: sync and Promise tool results', () async {
      if (_skipWithoutEngine()) return;
      final mainJs = '''
jsr.ext.registerTool({ name: 'sync_tool', call: function (args) { return { text: 'sync:' + args.v }; } });
jsr.ext.registerTool({ name: 'async_tool', call: function (args) { return new Promise(function (resolve) { resolve({ text: 'async:' + args.v }); }); } });
''';
      final runtime = await _start(mainJs, _nullBridge);
      try {
        expect(
          await runtime.invoke(ExtJsGlobals.invoke, [
            1,
            {'v': 'Fa'},
          ]),
          {'text': 'sync:Fa'},
        );
        expect(
          await runtime.invoke(ExtJsGlobals.invoke, [
            2,
            {'v': 'Fa'},
          ]),
          {'text': 'async:Fa'},
        );
      } finally {
        await runtime.dispose();
      }
    });

    test('bridge round-trip: fs.readFile resolves through the host', () async {
      if (_skipWithoutEngine()) return;
      final mainJs = '''
jsr.ext.registerTool({
  name: 'read_notes',
  call: function (args) {
    return jsr.ext.fs.readFile(args.path).then(function (content) {
      return { text: 'notes:' + content };
    });
  }
});
''';
      Future<Object?> bridges(String method, Map<String, dynamic> args) async {
        if (method == 'fs.readFile') return 'file-body';
        throw StateError('unexpected bridge: $method');
      }

      final runtime = await _start(mainJs, bridges);
      try {
        expect(
          await runtime.invoke(ExtJsGlobals.invoke, [
            1,
            {'path': 'notes.txt'},
          ]),
          {'text': 'notes:file-body'},
        );
      } finally {
        await runtime.dispose();
      }
    });

    test('invoke timeout disposes the engine and throws', () async {
      if (_skipWithoutEngine()) return;
      final mainJs = '''
jsr.ext.registerTool({ name: 'hang', call: function () { return new Promise(function () {}); } });
''';
      final runtime = await _start(mainJs, _nullBridge);
      await expectLater(
        runtime.invoke(ExtJsGlobals.invoke, [
          1,
          const <String, dynamic>{},
        ], timeout: const Duration(milliseconds: 200)),
        throwsA(isA<TimeoutException>()),
      );
      // The timeout kill-switch released the engine.
      await expectLater(
        runtime.invoke(ExtJsGlobals.ping, const []),
        throwsA(isA<StateError>()),
      );
      await runtime.dispose(); // idempotent
    });

    test('main.js top-level throw surfaces as a start error', () async {
      if (_skipWithoutEngine()) return;
      final runtime = FlutterJsExtRuntime();
      await expectLater(
        runtime.start(
          bootstrapJs: _kBootstrapJs,
          mainJs: 'throw new Error("boom-main");',
          bridges: _nullBridge,
        ),
        throwsA(
          isA<ExtProtocolException>().having(
            (e) => e.message,
            'message',
            contains('boom-main'),
          ),
        ),
      );
      await runtime.dispose();
    });
  });
}
