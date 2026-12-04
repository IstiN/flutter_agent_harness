part of 'js_app_engine.dart';

extension JsAppEngineFaDispatch on JsAppEngine {
  Future<void> _faCall(
    String id,
    String method,
    Map<String, Object?> args,
  ) async {
    try {
      // ignore: avoid_print
      print(
        'FA-CALL method=' +
            method +
            ' resolveMapNull=' +
            (_resolve == null).toString(),
      );
      final handler =
          _faHandlers[method] ?? (args) => _faPlatform(method, args);
      _resolve?.call(id, await handler(args));
      // ignore: avoid_print
      print('FA-CALL resolved-ok id=' + id);
    } on Object catch (error) {
      // ignore: avoid_print
      print('FA-CALL threw=' + error.toString());
      _resolve?.call(id, {'__error': error.toString()});
    }
  }

  /// The `jsr.fa.llm` / `llm.chat` / `llm.stream` bridge: resolves with the
  /// assistant reply (accumulated text for streams). Permission-gated on
  /// `llm`; a missing handler is a setup error, not a permission error.
  Future<Object?> _faLlm(String method, Map<String, Object?> args) async {
    if (!permissions.llm) throw StateError(_denied('llm'));
    final handler = _requireLlmHandler();
    final messages = _faLlmMessages(method, args);
    if (method != 'llm.stream') return handler(messages);
    return _faLlmStream(handler, messages, (args['stream'] ?? '').toString());
  }

  /// The connected LLM handler or an actionable setup error (gh-1848
  /// split): a missing model is setup, not a permission failure.
  FaLlmHandler _requireLlmHandler() {
    final handler = llmHandler;
    if (handler == null) {
      throw StateError(
        'no LLM is connected — connect a model in the Fa settings first',
      );
    }
    return handler;
  }

  Future<Object?> _faLlmStream(
    FaLlmHandler handler,
    List<FaLlmMessage> messages,
    String streamId,
  ) {
    // Deltas cross back as reserved 'llm.delta' events (see
    // _faBootstrapJs) carrying the accumulated partial text.
    final partial = StringBuffer();
    return handler(
      messages,
      onDelta: (delta) {
        partial.write(delta);
        final engine = _engine;
        if (engine == null) return;
        unawaited(
          engine.callEvent('llm.delta', {
            'stream': streamId,
            'text': partial.toString(),
          }),
        );
      },
    );
  }

  Future<Map<String, Object?>> _faEmit(Map<String, Object?> args) async {
    final event = (args['event'] ?? '').toString();
    if (event.isEmpty) return {'__error': 'emit requires an event name'};
    final sink = onEmit;
    if (sink != null) _deliverEmit(sink, event, args);
    return {'emitted': sink != null};
  }

  /// gh-2620 dock-panels calls (`panels.open/close/dock/isOpen`), gated
  /// on [AppPermissions.panels]; the host seam must be installed by a
  /// panel-capable shell. The caller's own app id rides along (I5).
  Future<Object?> _faPanels(String method, Map<String, Object?> args) async {
    if (!permissions.panels) throw StateError(_denied('panels'));
    final host = panelsHost;
    if (host == null) {
      throw StateError('panels bridge is not available on this host');
    }
    return host(app.id, method: method, args: args);
  }

  /// Platform-bridge fallback for `homekit.*` / `health.*` / `contacts.*`
  /// methods the map does not implement — permission-gated by prefix. A
  /// method with any other prefix (or an ungranted one) fails with the
  /// same permission-denied error the old chain produced.
  Future<Object?> _faPlatform(String method, Map<String, Object?> args) async {
    final prefix = method.split('.').first;
    if (prefix == 'panels') {
      // Unknown panels methods keep the SAME gate/rejection shape as the
      // mapped ones (permission first, then the host seam).
      return _faPanels(method, args);
    }
    if (!_faPrefixGranted(prefix)) throw StateError(_denied(prefix));
    final handler = platformHandler;
    if (handler == null) {
      throw StateError('$prefix bridge is not available on this platform yet');
    }
    return handler(method, args);
  }

  bool _faPrefixGranted(String prefix) {
    return switch (prefix) {
      'homekit' => permissions.homekit,
      'health' => permissions.health,
      'contacts' => permissions.contacts,
      _ => false,
    };
  }

  /// gh-1848: test seam — the prefix gate is otherwise reachable only via
  /// `jsr.fa.call` on an unmapped method, and that promise never settles
  /// for synchronously-thrown platform rejections (pre-existing bridge
  /// behavior, documented on the gh-1848 PR — not this card's fix).
  @visibleForTesting
  bool faPrefixGrantedForTest(String prefix) => _faPrefixGranted(prefix);
}
