---
type: fix
scope: quality
issue: 2570
---

- fix(quality): crap4dart 0.32.0 small-gates campaign — the six structural gates
  (identical_branches, collapsible_flow, implicit_state, record_size,
  enum_name_contract, string_hazards) are enforced at error in both package
  configs with zero product-code findings: 92 findings fixed across lib/, bin/
  and flutter_app/lib, including two real bugs where a tautological
  identical(session, session) stale-scan guard (fa CLI steering recovery and the
  app trajectory rebuild) never dropped results of a session switched away
  mid-scan, and one app invite error message that rendered a literal placeholder
  instead of the actual scheme. Four verified-intentional literal-pattern sites
  carry justified 'crap:ignore' markers; the mass gates
  (scattered_constants/record_named_fields/inline_record_types/
  non_null_assertion) are pinned at warning and the loc-scope companion pins all
  new gates off.
