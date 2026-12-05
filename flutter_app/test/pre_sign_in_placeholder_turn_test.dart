// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2640 AC4 regression: the PRE-SIGN-IN turn on the web/office shells.
//
// Both shells (FA_HOST=office task pane, browser-extension panel, plain
// web) boot the same Flutter app and — post-onboarding / before any
// provider sign-in — the same placeholder session
// (main.dart `_EmptyManagerHome.placeholderConfig`:
// openai-completions / 'placeholder' / empty endpoint / empty key). Before
// the fix, the first turn shipped a real HTTP request at that doomed
// (relative) endpoint and the provider's 405 HTML page was dumped into the
// chat as an assistant error. The send guard must refuse the run BEFORE
// any request is built: zero provider calls, the localized "no provider
// connected" message, no transcript row.
import 'dart:typed_data';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The boot shape under test — byte-identical to
/// `_EmptyManagerHome.placeholderConfig` (kept local: main.dart's widget
/// tree is not importable from a plain service test).
AgentConfig _placeholder() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'placeholder',
  baseUrl: '',
  apiKey: '',
);

AgentConfig _signedIn() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'aiin_free_vision',
  baseUrl: 'https://api.aiin.by/v1',
  apiKey: 'k' * 12,
);

/// Builds the service over [config]; [onCall] records every provider
/// dispatch (the zero-request assertion), [responder] answers the turn
/// (default: a clean 'ok' completion).
Future<AgentService> _service(
  AgentConfig config,
  void Function(Context context) onCall, {
  StreamFunction? responder,
}) => AgentService.create(
  config: config,
  // The web/office shells run on the sandbox env chain; the in-memory env
  // is the same interface the shell test wires (no host process needed).
  env: MemoryExecutionEnv(cwd: '/'),
  providerRegistry: ProviderRegistry.inMemory(),
  streamFunction: (model, context, {cancelToken}) {
    onCall(context);
    final responderStream = responder?.call(
      model,
      context,
      cancelToken: cancelToken,
    );
    if (responderStream != null) return responderStream;
    final stream = AssistantMessageEventStream();
    stream.push(
      DoneEvent(
        reason: StopReason.stop,
        message: AssistantMessage(
          content: const [TextContent(text: 'ok')],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.now(),
        ),
      ),
    );
    stream.end();
    return stream;
  },
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('gh-2640 AC4: the pre-sign-in turn never reaches the wire', () {
    test('sendText fails fast in English under an en locale', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher.localeTestValue =
          const Locale('en');
      final contexts = <Context>[];
      final service = await _service(_placeholder(), (context) {
        contexts.add(context);
        fail('provider stream dispatched on the placeholder connection');
      });
      addTearDown(service.dispose);

      await service.sendText('hello');

      expect(contexts, isEmpty, reason: 'no network request may be built');
      expect(service.error, contains('No model provider is connected'));
      // The refusal happens BEFORE the run: no transcript row at all.
      expect(service.messages, isEmpty);
    });

    test('sendText is localized under a ru locale', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher.localeTestValue =
          const Locale('ru');
      final service = await _service(_placeholder(), (context) {
        fail('provider stream dispatched on the placeholder connection');
      });
      addTearDown(service.dispose);

      await service.sendText('привет');

      expect(service.error, processL10n().chatNoProviderConnected);
      expect(service.messages, isEmpty);
    });

    test('sendImage is refused on the placeholder connection too', () async {
      final service = await _service(_placeholder(), (context) {
        fail('provider stream dispatched on the placeholder connection');
      });
      addTearDown(service.dispose);

      await service.sendImage(
        bytes: Uint8List.fromList([1, 2, 3]),
        mimeType: 'image/png',
      );

      // Locale-agnostic: the process locale decision is shared state.
      expect(service.error, processL10n().chatNoProviderConnected);
      expect(service.messages, isEmpty);
    });

    test('completeOnce (the JS-app/subagent LLM handler) is refused', () async {
      final service = await _service(_placeholder(), (context) {
        fail('provider stream dispatched on the placeholder connection');
      });
      addTearDown(service.dispose);

      await expectLater(
        service.completeOnce([(role: 'user', content: 'summarize')]),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            processL10n().chatNoProviderConnected,
          ),
        ),
      );
    });

    test('after sign-in the same send path runs normally', () async {
      TestWidgetsFlutterBinding.instance.platformDispatcher.localeTestValue =
          const Locale('en');
      final contexts = <Context>[];
      AssistantMessageEventStream okResponder(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        final stream = AssistantMessageEventStream();
        stream.push(
          DoneEvent(
            reason: StopReason.stop,
            message: AssistantMessage(
              content: const [TextContent(text: 'ok')],
              api: model.api,
              provider: model.provider,
              model: model.id,
              usage: Usage.zero,
              stopReason: StopReason.stop,
              timestamp: DateTime.now(),
            ),
          ),
        );
        stream.end();
        return stream;
      }

      final service = await _service(
        _signedIn(),
        (context) => contexts.add(context),
        responder: okResponder,
      );
      addTearDown(service.dispose);
      // The signed-in shape must not trip the placeholder guard.
      expect(isPlaceholderConnection(_signedIn()), isFalse);

      await service.sendText('hello');
      for (var i = 0; i < 100 && contexts.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(contexts.length, 1, reason: 'a real connection runs the turn');
      expect(service.error, isNull);
    });
  });
}
