# Card W4-0 — agent_cli coupling artifact (plan input, no production code)

Wave 4 prep · doc-only · after W0-2 · blocks W4-1..N
Recipe: [README §Why this is mechanical](../README.md)

## Goal

Produce `docs/agents/partless-transition/agent-cli-coupling.md` — the
per-part-file cross-file private-symbol map of the `agent_cli` family — so
every W4 cluster card reads a prepared slice instead of re-deriving the
coupling graph (81 parts / 37k lines / 3 807 cross refs must never enter an
agent's context wholesale).

## Scope

- New: `docs/agents/partless-transition/agent-cli-coupling.md` (artifact).
- New: `docs/agents/partless-transition/tools/part_coupling.dart` —
  a small analysis script (seeded from the audit scripts
  `part_survey.dart` / `coupling.dart`, see
  `~/Documents/IstiN/audit/part-loc-research-2026-11-30/` — copy them into
  `tools/` and extend `coupling.dart` to EMIT, not just sample).
- The script reads only `lib/src/cli/agent_cli.dart` + its parts. No
  production code changes.

## Artifact shape (per part file, one section)

```md
### <part-file>.dart  (N lines)
outbound (uses from other files): _symA (decl in agent_cli.dart), _symB (…)
inbound (declared here, used elsewhere): _symC — used by X, Y, Z
public top-level decls: Foo, bar()   → parent must export
```

Plus a summary table: per DRAFT cluster (README §W4 index), the count of
outbound/inbound symbols crossing CLUSTER boundaries — the number that
decides whether the draft membership stands (a part joins the cluster it
is most coupled to; a cluster with >~400 cross-cluster refs gets one more
pass to re-seat members).

## Steps

1. Copy + extend the audit scripts into `tools/part_coupling.dart`
   (analyzer-free, regex/AST-lite is fine — the audit script already
   parses decls).
2. Run it, generate the artifact, sanity-check three known numbers:
   family totals 3 807 refs / 1 481 decls / 62 top-level class-likes.
3. Write the cluster-boundary summary; re-seat draft members per the rule
   above; list the final W4 card file indexes as a table in the artifact
   tail (card → files → lines).
4. Commit artifact + script. The W4-1..N specs are then written against
   it (orchestrator task, not this card).

## Acceptance

- [ ] Artifact committed; script runs `dart run docs/agents/partless-transition/tools/part_coupling.dart` without network/analyzer deps.
- [ ] Known totals reproduced; per-cluster cross-refs tabulated.
- [ ] Zero production-file changes in the diff.
