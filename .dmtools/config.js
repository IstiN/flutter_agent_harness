// Machine loop wiring for THIS repository (see dmtools-agents
// docs/machine-factory-integration.md §5a). The factory resolves leg →
// runner here; runner paths are repo-relative. bug/story may share a
// single 'dev' entry instead of two.
module.exports = {
  // #687: whose login is "the machine" — see dmtools-agents
  // js/common/machineAuthor.js (jobParams override wins over this).
  machineAuthor: 'ai-teammate,github-actions[bot],dmtools-factory-bot,dependabot[bot]',
  sm: {
    runners: {
      bug: '.dmtools/runners/fa-bug-dev.json',
      story: '.dmtools/runners/fa-story-dev.json',
      review: '.dmtools/runners/fa-review.json',
      rework: '.dmtools/runners/fa-rework.json'
    }
  },

  // Token-burn defender + analyst (enable step 1 of the agentic-workflows
  // README; the lane is .github/workflows/factory-token-burn.yml with a
  // 30-min schedule). ENFORCING from day one (owner decision 2026-12-02,
  // «включай по нормальному»): real needs-human filing ON, with the
  // polygon-proven guardrails — observeOnly {P4a,P5,P6} (P4a until the
  // factory-data contract is confirmed live, P5/P6 never file), streak
  // threshold 2, grace 15m, tb: dedup, coverage guard. requires the
  // SOURCE_GITHUB_TOKEN secret to file (fails loud without it).
  tokenBurnDefender: {
    enabled: true,
    dryRun: false
  },
  tokenBurnAnalyst: {
    enabled: true,
    dryRun: false
  },

  // Per-repo safety knobs (configLoader layers: defaults < entry json <
  // THIS patch < config.tokenBurnDefender section). Same values the
  // polygon enforcing trial proved (0.0.5): observe-only P4a/P5/P6, and
  // excludeWorkflows for THIS repo's factory SYSTEM lanes (the lanes that
  // dispatch runs but are not the monitored ai-teammate legs; deepMerge
  // replaces arrays wholesale, so this list wins).
  jobParamPatches: {
    token_burn_defender: {
      customParams: {
        tokenBurnDefender: {
          dryRun: false,
          observeOnly: {
            P4a: true,
            P5: true,
            P6: true
          },
          graceMinutes: 15,
          strikeThreshold: 2,
          evalWindowRuns: 10,
          // OWNER DECISION (2026-12-03): no time lookback at all — the
          // defender guards burn happening NOW, and a returned-to-work draft
          // PR legitimately burns for days (pr-1557 class is handled by the
          // pack 0.1.3 lifecycle guard instead: a closed entity never flags,
          // an alive one counts its whole leg history). maxRunAgeDays knob
          // removed from the pack entirely.
          // OWNER DECISION (2026-12-01, polygon): effectively unbounded —
          // measure the REAL cost of full-window evidence probing. Still
          // guarded against pathology (perPage 100 bounds the run list).
          maxKeysPerTick: 1000,
          excludeWorkflows: [
            'factory-token-burn.yml',
            'machine-sm.yml',
            'sm-kicker.yml',
            'machine-merge.yml',
            'merge-trigger.yml',
            'sm-merge-guard.yml'
          ]
        }
      }
    }
  }
};
