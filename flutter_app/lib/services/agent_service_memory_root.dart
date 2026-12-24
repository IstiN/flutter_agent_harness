// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Resolves the user-scope memory root for the app (gh-1276).
///
/// Precedence: the `~/.fah` home override (tests/issue #1078), then the
/// desktop home (CLI parity — the user store lands at `~/.fah/memory`
/// exactly where the CLI keeps it), then — on platforms with no OS home
/// (iOS/Android sandbox, web) — a sandbox-local root inside the env cwd so
/// user-scope notes persist next to the project store instead of being
/// silently dropped. The desktop home is a parameter (not read here) so
/// the precedence is table-testable on any host.
String appMemoryUserRoot({
  required String? configHomeDir,
  required String? desktopHome,
  required String envCwd,
}) => configHomeDir ?? desktopHome ?? '$envCwd/home';
