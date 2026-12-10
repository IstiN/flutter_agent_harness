---
type: ci
scope: infra
issue: 2733
---

- ci(release): the tag train's `macos-app` draft-wait job can actually SEE
  the draft it waits on (gh-2733, [ci-red] v1.0.866): the job's token held
  `contents: read`, GitHub hides draft releases from read-only tokens, so
  every `gh release view` probe of the still-draft release answered 404,
  `probe_release` classified it rc 3 "draft pending", and `judge()` silently
  computed a full-set miss — the final-wait loop spun with zero output from
  the child's success (03:20:04) until the job's 200-minute
  `timeout-minutes` cancelled it (run 48448247255, job 148831409538), the
  publish was delayed ~2 h, and the run filed a ci-red although the release
  shipped correctly (the dispatched build-macos child — its own token has
  `contents: write` — had attached the full 13-asset macOS set to the draft
  at 03:18:59, and the post-publish gate passed on the now-published
  release, which a read token CAN see). The permission now rides the
  gh-2637 windows-app precedent (`contents: write` — the elevation exists
  solely for draft visibility; the job never writes repository content), so
  the "already-attached" exit, the adopt-watch win and the post-dispatch
  "attached" verdict all fire at the first poll. Draft-window waiters are
  pinned by `test/ci_2733_macos_app_draft_visibility_guard_test.dart`
  (guard flipped RED on `contents: read` first, then the permission flip
  GREEN).
