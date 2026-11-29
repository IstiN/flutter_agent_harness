part of 'js_app_engine.dart';

extension JsAppEngineErrorForwarding on JsAppEngine {
  // --- error capture (gh-1164 Part B) ----------------------------------------

  /// The `__jsr_log` tap: plain lines pass to the host's log sink
  /// unchanged; the bootstrap's structured `faAppError:` records (gh-1164)
  /// are ALSO forwarded to the error sink (the channel's gate decides
  /// delivery).
  void _handleEngineLog(String line) {
    final event = parseJsAppErrorLogLine(line);
    if (event != null) _forwardError(event);
    _onLog?.call(line);
  }

  /// Forwards one captured error to this engine's sink. The surface is the
  /// live viewport: the full app (default entry) or the launcher tile.
  /// With no local sink the app-wide channel gates first — only a
  /// first-per-revision occurrence is published for delivery (AC4/AC6
  /// anti-spam).
  void _forwardError(JsAppErrorEvent event) {
    if (errorSink != null) {
      errorSink!(event);
      return;
    }
    final feedback = JsAppErrorChannel.instance.reportAppError(
      event,
      appId: app.id,
      surface: entryFile == JsAppEngine.defaultEntryFile ? 'app' : 'tile',
      sourceRevision: sourceRevision,
    );
    if (feedback == null || !feedback.deliver) return; // dedup / breaker
    JsAppErrorChannel.instance.publish(
      JsAppErrorNotice(
        event: event,
        appId: app.id,
        surface: entryFile == JsAppEngine.defaultEntryFile ? 'app' : 'tile',
        sourceRevision: sourceRevision,
        notice: feedback.notice,
      ),
    );
  }

  /// Host-side error capture (gh-1164): Flutter render-host exceptions and
  /// any other surface failure the view wants on the agent's channel —
  /// same gate + delivery as JS-reported errors.
  void reportHostError(
    String message, {
    String kind = 'render',
    String? stack,
  }) {
    final parsed = JsAppErrorKind.values.asNameMap()[kind];
    _forwardError(
      JsAppErrorEvent(
        kind: parsed ?? JsAppErrorKind.render,
        message: message,
        stack: stack ?? '',
      ),
    );
  }
}
