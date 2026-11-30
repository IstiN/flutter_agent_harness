# gh-2555 — web_fetch full-page artifact (plan)

Ticket: `web_fetch {url, full: true | "zip"}` → complete page capture stored
into the session sandbox; tool result = file reference (path, size, media
type), never inline megabytes. Default extraction path unchanged.

## Tasks

- [x] **T1 — mode parsing + config fields.**
  what: `full` argument parse (`true` → html, `"zip"` → zip, absent/false →
  none, anything else → explicit error); `WebSearchConfig` grows
  `maxFullCaptureBytes` (default 8 MiB, matches the AIN relay cap),
  `maxZipAssetBytes` (512 KiB) and `maxZipTotalAssetsBytes` (2 MiB).
  verify: `dart test test/web_search/full_capture_test.dart` — mode-parse UTs
  red first, then green.

- [x] **T2 — honest raw-bytes fetch with cap (stock path).**
  what: stream the page as BYTES (not decoded text) with the full-capture
  cap; crossing the cap drains a bounded slack to learn the real size and
  throws `too_large` naming cap + actual size ("at least" wording when the
  slack bound is hit). No decoded-string truncation anywhere.
  verify: UT cap arithmetic (exact size; slack-bound size; E3 multi-MB
  base64 inline image counts honestly).

- [x] **T3 — sandbox persistence + reference result.**
  what: bytes → `env.writeBinaryFile` under `generated/web_fetch/` with a
  unique per-capture name (E2 distinct paths, never overwrite); result is a
  reference line (path, byte size, media type, final URL) with no body.
  Quota/write failure → explicit error telling the agent cleanup may help
  (E4). Tool description + reference text steer to chunked reads (E5).
  verify: IT AC1 (reference only, complete html in env), AC2 (read via
  readFileTool finds END marker), E2, E4.

- [x] **T4 — host gateway full capture.**
  what: with `hostFetchUrl`, full mode POSTs `{url, full: <mode>}`; response
  carries the complete body (`body` or `body_base64`, tolerant) → byte cap
  enforced harness-side too (both-sides rule); host errors keep the existing
  `HostWebToolError` contract (E1) and store nothing; `truncated: true` on a
  full capture is an honest error, never stored.
  verify: IT fake host: full capture happy path, 502 → no artifact (E1),
  truncated-flag error, harness-side cap error.

- [x] **T5 — zip tier.**
  what: `full: "zip"` builds `page.html` + `index.json` manifest
  (url, final_url, fetched_at, sizes) + optional assets (host-provided
  `assets[]`, `body_base64` each); per-asset and total asset caps DROP
  oversized assets with a manifest note — never the HTML (AC5).
  verify: UT-1 manifest sizes, page.html member present, oversized assets
  dropped with note; multi-asset (2+) case per TDD rule R5.

- [x] **T6 — session scoping + REG.**
  what: artifact paths live inside the per-session env root (AC6 — another
  session's env cannot resolve/read them); default path (no `full`) shares
  zero code with the capture branch → byte-identical behavior (AC4).
  verify: IT AC6 cross-env negative; REG: existing
  `test/web_search/web_fetch_tool_test.dart` + `host_gateway_test.dart` green
  unmodified.

- [ ] **T7 — full suite + gates.**
  what: `dart analyze`, `dart test` (deterministic set), format check.
  verify: all green.

## Decisions

- Harness builds the zip client-side from the capture (page.html + manifest
  + host-provided assets); the relay may also return `zip_base64` directly —
  both shapes accepted. Stock path zip = page.html + manifest (assets are an
  opt-in extra; AC5 requires "at least the page.html member").
- Full-capture cap default 8 MiB (relay contract, ticket References);
  enforced on the harness side too (both sides, honest errors).
- Persistence goes through `ExecutionEnv` only (pure-Dart lib rule); the env
  root IS the session sandbox — session scoping falls out of env-per-session
  (proven by the AC6 test, not assumed).
- Zip tier shipped in this card (AC5 is testable; assets only from the host
  shape, bounded).

## Open questions

- Relay response envelope exact field names for full captures — resolved by
  accepting both `body` (text) and `body_base64` (bytes) tolerantly; the
  harness-side contract test pins only what the harness guarantees.
