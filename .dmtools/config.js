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
  // 30-min schedule). DRY-RUN FIRST: dryRun defaults true and stays true —
  // the tick is read-only gh queries + a verdict artifact, healthy state
  // costs zero agent tokens. Flip dryRun to false ONLY by explicit owner
  // decision (that turns on real needs-human filing; observeOnly and the
  // streak threshold ride the pack defaults until then).
  tokenBurnDefender: {
    enabled: true,
    dryRun: true
  },
  tokenBurnAnalyst: {
    enabled: true,
    dryRun: true
  }
};
