# Vendored: xterm

- **Upstream**: pure-Dart terminal emulator core vendored from yoloit's
  fork of `TerminalStudio/xterm.dart` (package `xterm` **4.0.0**, MIT).
- **gh-2878 fork evaluation (2026-12-30)**: the IstiN terminal fork is
  https://github.com/IstiN/yoxterm `main` @ `67474ad` — version **4.1.0**
  (byte-level input path, DEC 2026 synchronized output, glyph-atlas
  batching, stick-to-bottom fixes). ADOPTION IS DEFERRED, on a dated
  decision:
  1. `yoxterm` is a **package rename** (`name: yoxterm`) — consuming it
     changes imports in 7 files (`package:xterm/…` → `package:yoxterm/…`)
     across the root PTY harness and the app cli_visual suites.
  2. 4.1.0 changes widget rendering (`TerminalView` no longer renders its
     own scrollbar — the host must provide one — and claims printable keys
     as handled), which invalidates the app's PTY screenshot/golden
     material until the host scrollbar is added.
  Re-evaluate as a dedicated migration issue; until then root/app stay on
  `xterm` 4.0.0 (root `pubspec_overrides.yaml` path pin, app hosted
  `xterm: ^4.0.0`).
- **Consumers**: root `pubspec_overrides.yaml` (`xterm: {path: vendor/xterm}`);
  the PTY test harness renders CLI output through this core.
