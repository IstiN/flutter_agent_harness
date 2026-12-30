---
type: fix
scope: extension
---

- fix(extension): fa-extension artifacts now carry their real source
  version (gh-2794). `scripts/build_browser_ext.sh` gained a single
  version-resolution step
  (`scripts/ext_release_version.py`): release builds stamp the workflow
  tag (`ci.yml build-extension` now passes
  `--release-version "${GITHUB_REF_NAME}"`; `v1.0.78` → `1.0.78`),
  non-release builds derive a deterministic git identity
  (`git describe --tags --long --dirty`: exact tag stays `1.0.78`,
  commits ahead map to `1.0.78.5`, a shallow/tagless checkout uses the
  declared `0.0.0` fallback with the reason in `version_name`), and the
  resolved identity is stamped into the ONE staged manifest that both
  `build/fa-extension.zip` and `build/fa-extension/` derive from — no
  more permanent `0.3.0` in shipped zips, no zip/unpacked skew. Failures
  (malformed/overflowing tag, dirty release tree, ambiguous describe)
  fail the build before any packaging or upload; the source manifest
  keeps its placeholder + dev key (both still stripped at packaging).
