---
type: other
scope: hub
issue: 2627
---

- test(hub): the `hub_plugin_menu_flow_test` fixture teardown no longer
  fails the whole run on a straggler write (gh-2627). `HubPluginHost.register()`
  seeds scoped memberships fire-and-forget, and `/dap start` keeps driving
  that chain (the atomic `channels.json` overlay rename) after the test body
  returned; a recursive temp-dir delete that listed the tree before the
  rename landed threw `errno = 39` (ENOTEMPTY) in tearDown, red'ing the
  v1.0.832 hostile-env leg, the Quality gate aggregate and the downstream
  vpinned pin step (run 47425985444, 16,796 passed / 1 failed). The teardown
  now uses the bounded-retry best-effort delete already established by the
  sibling `hub_plugin_host_test` fixture (10 × 20 ms, then rethrow if the
  directory vanished mid-delete). Test-only; no product-code change.
