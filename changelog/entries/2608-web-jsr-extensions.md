---
type: feat
scope: js-ext
issue: 2608
---

- feat(js-ext): gh-2608 the Fa web app loads JSR extensions — the product
  web build gains a repeatable `--ext <dir>` input: every dir's
  `manifest.json` is validated with the SDK parser before any output is
  written (malformed manifests, duplicate names, source-dir trust.json
  collisions, and token-shaped bytes in staged files all fail the build),
  and the accepted extensions stage byte-for-byte under `ext/<name>/` with
  one derived `trust.json` per extension (the manifest capability snapshot,
  `ExtTrustSource.product`, hashed over the staged files) plus an
  `ext/ext_manifest.json` index. Without `--ext` the output stays
  byte-identical. At boot the web shell instantiates `AppExtensionService`
  over a read-only `WebExtStore` that reads the staged assets (no `<cwd>`
  filesystem, no write path — trust on web comes only from the product
  build; a staged trust snapshot exceeding the manifest is rejected at
  load, a missing one tombstone-skips) after routes mount, off the boot
  critical path: products without staged extensions boot exactly as
  before, load failures are typed and non-fatal, and teardown
  (`host.unloadAll()`) unregisters every drive provider. Non-web shells
  keep their existing install flows unchanged.
