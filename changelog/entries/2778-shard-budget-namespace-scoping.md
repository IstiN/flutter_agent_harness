---
type: fix
scope: ci
issue: 2778
---

- fix(ci): the shard duration-budget gate scopes its "budgeted shard did
  not run" check to its own namespace (gh-278). Run 49784021566 red'd
  BOTH shard-budget gates with every wall comfortably green: gh-273's
  hostile-env sharding shares `scripts/test_shard_budgets.json` (pty
  `0..2` @ 420 s + hostile `hostile-0..3` @ 630 s) and each gate saw the
  OTHER leg's budgets as shards missing from its own reports — the pty
  gate failed on `hostile-0..3`, the hostile gate on `0..2`. The
  auto-filed issue's measured-wall and slowest-test tables were EMPTY
  because no shard breached anything. The gate now ports
  `--shard-prefix` (gh-273) onto main and the did-not-run check only
  enforces budgets the gate's own namespace could have written (prefix +
  bare digits, or its own report stems); `--update-budgets` likewise
  only writes its namespace's keys. Replay of both gates on the red
  run's real downloaded artifacts exits 0 — the gate's green path closes
  the auto-filed issue per the law.
