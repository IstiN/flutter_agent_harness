---
type: perf
scope: chat
issue: 2694
---

- perf(chat): cache resolved Markdown styles by immutable `ThemeData`
  identity and font size instead of rebuilding them for every visible text
  bubble. On the 100-row delta/history profile suites this reduced total
  instrumented time by 24.5% and `ChatMessageTile.build` time by 54%;
  allocated memory stayed within measurement noise.
