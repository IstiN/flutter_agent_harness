---
type: feat
scope: js-ext
issue: 2589
---

- feat(js-ext): gh-2589 JS drive seam — extensions trusted with the `drive`
  capability get the `jsr.ext.drives.registerProvider({id, capabilities?,
  methods})` namespace (exposed only on a granted manifest; the namespace is
  absent otherwise) and their buffered descriptor is validated by the host's
  `JsrDriveBridge` at commit; rejections are logged and never break the
  extension. Extension unload/disable unregisters the provider (replays on
  re-enable), and `JsrBridgeRemoteDriveProvider` now resolves the owning
  connection's session token per call and injects it as `args.sessionToken`
  (null when no credentials; rotated tokens propagate on the next call).
  Token bytes are redacted from crash messages and in-band error envelopes
  before they can reach a log, and byte-scan tests pin the registration
  message, handle table, and host/bridge logs token-free.
