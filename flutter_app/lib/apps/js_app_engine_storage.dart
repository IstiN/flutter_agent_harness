part of 'js_app_engine.dart';

extension JsAppEngineStorageSync on JsAppEngine {
  // --- storage persistence + live sync ---------------------------------------

  String get _storagePath => '${app.dir}/storage.json';

  Future<Map<String, dynamic>> _readStorage() async {
    final decoded = await _readStorageFile();
    // Seed the diff baseline: the first write of THIS instance must
    // broadcast only what it actually changed relative to what a sibling
    // (or a previous run) already persisted.
    _lastPersistedStorage = decoded;
    return decoded;
  }

  /// Reads `storage.json` without touching the diff baseline; empty on a
  /// missing or corrupt file (same fresh-start rule as boot).
  Future<Map<String, dynamic>> _readStorageFile() async {
    final raw = await env.readTextFile(_storagePath);
    final text = raw.valueOrNull;
    if (text != null) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map<String, dynamic>) return decoded;
      } on FormatException {
        // Corrupt storage — start fresh.
      }
    }
    return const {};
  }

  void _persistStorage(Map<String, dynamic> storage) {
    unawaited(env.writeFile(_storagePath, jsonEncode(storage)));
    _broadcastStorageChanges(_lastPersistedStorage ?? const {}, storage);
    _lastPersistedStorage = Map<String, dynamic>.of(storage);
  }

  void _deliverStorageChanges(
    Iterable<JsAppEngine> siblings,
    Map<String, dynamic> changed,
  ) {
    if (changed.isEmpty) return;
    _deliverToOtherSiblings(siblings, changed);
  }

  /// The fan-out leg (gh-1848 split): one `state.sync` per sibling engine
  /// other than this one — the writer skips itself.
  void _deliverToOtherSiblings(
    Iterable<JsAppEngine> siblings,
    Map<String, dynamic> changed,
  ) {
    for (final sibling in siblings) {
      if (!identical(sibling, this)) {
        _sendStateSync(sibling, changed, writer: instanceId);
      }
    }
  }
}
