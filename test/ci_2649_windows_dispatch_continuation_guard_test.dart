// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2649 (v1.0.840, run 47579919622): the windows-app dispatch step kept
/// its gh-2638 explanatory comments INSIDE the backslash-continuation
/// chain of the `bash scripts/dispatch_and_watch.sh ...` invocation. Bash
/// removes `\<newline>` before parsing, so the chain joined through the
/// next physical line — a `#` comment — and the comment terminated the
/// logical line. Two fragments executed instead of one:
///  1. `bash scripts/dispatch_and_watch.sh build-windows.yml --repo …
///     --ref …` — dispatched WITHOUT `--title` and WITHOUT the `-f`
///     inputs, so the child ran with build-windows.yml defaults
///     (`version=auto`, `create_release=true`), auto-versioned v1.0.841,
///     and attached the installer set to a stray v1.0.841 draft;
///  2. `--title … -f version=… -f create_release=false --out-run-id … ||
///     rc=$?` — ran as the command `--title` → exit 127 → the parent job
///     went red before its artifact-download/attach steps.
/// The cascade reddened the whole release train: no
/// `fa-setup-windows-x64.exe` on v1.0.840 → the gh-1832 required-assets
/// assert blocked `Sign release checksums` → no SHA256SUMS →
/// `pin_release.sh` refused to move the vpinned marker
/// (E_PIN_PROVENANCE_MISSING).
///
/// Fix under test: the comment block lives ABOVE the command; the whole
/// dispatch is one logical line again.
///
///  AC1  the windows-app dispatch command is ONE logical line carrying
///       the command, `--title 'build-windows (create_release=false)'`
///       (the run-name template rendered with the dispatched inputs —
///       gh-2638), `-f version="${GITHUB_REF_NAME}"`,
///       `-f create_release=false`, `--out-run-id run_id.txt`, and ends
///       with `|| rc=$?`; no other logical line in the step starts with
///       an argument token (the leaked-fragment shape),
///  AC2  never-again across EVERY `run:` block in ci.yml: a `#` comment
///       line must never sit inside a backslash-continuation chain
///       (invisible to `bash -n` — the broken script is syntactically
///       valid, which is exactly how gh-2649 shipped).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const ciYml = '.github/workflows/ci.yml';

/// Joins physical lines into bash logical lines the way bash does for
/// `\<newline>` continuations: the backslash-newline pair is removed, the
/// fragments concatenated.
List<String> logicalLines(String script) {
  final out = <String>[];
  var buf = '';
  for (final line in const LineSplitter().convert(script)) {
    final trimmedRight = line.trimRight();
    if (trimmedRight.endsWith('\\')) {
      buf += trimmedRight.substring(0, trimmedRight.length - 1);
      continue;
    }
    buf += line;
    out.add(buf);
    buf = '';
  }
  if (buf.isNotEmpty) out.add(buf);
  return out;
}

/// True when a `#` comment line sits inside a backslash-continuation
/// chain: bash joins the chain THROUGH the comment line and, unless the
/// comment itself ends with `\`, the remainder of the intended command
/// leaks out as its own (almost always nonexistent) invocation.
bool commentInsideContinuationChain(String script) {
  var inContinuation = false;
  for (final line in const LineSplitter().convert(script)) {
    if (inContinuation && line.trimLeft().startsWith('#')) return true;
    inContinuation = line.trimRight().endsWith('\\');
  }
  return false;
}

/// Every step-level `run:` script in the workflow, keyed `job / #index
/// step-name` for failure messages.
Map<String, String> runScripts(YamlMap ci) {
  final jobs = ci['jobs'] as YamlMap;
  final out = <String, String>{};
  jobs.forEach((jobKey, jobValue) {
    final steps = (jobValue as YamlMap)['steps'];
    if (steps is! YamlList) return;
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (step is! YamlMap) continue;
      final run = step['run'];
      if (run is! String) continue;
      final name = step['name'] ?? step['id'] ?? '<unnamed>';
      out['$jobKey / #$i $name'] = run;
    }
  });
  return out;
}

YamlMap loadCi() {
  final file = File(ciYml);
  expect(file.existsSync(), isTrue, reason: '$ciYml must exist');
  return loadYaml(file.readAsStringSync()) as YamlMap;
}

void main() {
  test('AC1 gh-2649: the windows-app dispatch step keeps the whole '
      'dispatch_and_watch invocation on ONE logical line', () {
    final scripts = runScripts(loadCi());
    final dispatchSteps = Map.fromEntries(
      scripts.entries.where(
        (e) => e.value.contains('dispatch_and_watch.sh build-windows.yml'),
      ),
    );
    expect(
      dispatchSteps,
      hasLength(1),
      reason: 'exactly one windows-app dispatch step expected in ci.yml',
    );
    final script = dispatchSteps.values.single;

    final commandLines = logicalLines(
      script,
    ).where((l) => l.contains('dispatch_and_watch.sh build-windows.yml'));
    expect(
      commandLines,
      hasLength(1),
      reason: 'the dispatch must be exactly one logical line',
    );
    final command = commandLines.single;

    expect(
      command,
      contains("--title 'build-windows (create_release=false)'"),
      reason:
          'gh-2638: the watcher correlates the child run by exact '
          'displayTitle (the run-name template rendered with the inputs we '
          'dispatch); without it the watcher could adopt a sibling run',
    );
    expect(
      command,
      contains(r'-f version="${GITHUB_REF_NAME}"'),
      reason:
          'the child must build THIS tag, not an auto-incremented '
          'version (gh-2649: default version=auto minted a stray draft)',
    );
    expect(
      command,
      contains('-f create_release=false'),
      reason:
          'the parent owns the release lifecycle; build-windows.yml '
          'defaults create_release=true (gh-2649: the child created the '
          'stray v1.0.841 draft)',
    );
    expect(
      command,
      contains('--out-run-id run_id.txt'),
      reason:
          'the artifact-download steps read '
          'steps.dispatch.outputs.run_id',
    );
    expect(
      command.trim().endsWith(r'|| rc=$?'),
      isTrue,
      reason:
          'the rc capture must live on the SAME logical line as the '
          'command — an `|| rc=\$?` on a leaked fragment never guards the '
          'real command',
    );
    for (final line in logicalLines(script)) {
      expect(
        line.trimLeft().startsWith('--'),
        isFalse,
        reason:
            'logical line `$line` starts with an argument token: the '
            'continuation chain leaked (gh-2649: `--title: command not '
            'found`, exit 127)',
      );
    }
  });

  test('AC2 gh-2649: no `#` comment line sits inside a continuation chain '
      'in ANY run: block of ci.yml', () {
    final scripts = runScripts(loadCi());
    expect(scripts, isNotEmpty, reason: 'ci.yml must expose run: steps');
    final offenders = <String>[];
    scripts.forEach((where, script) {
      if (commentInsideContinuationChain(script)) offenders.add(where);
    });
    expect(
      offenders,
      isEmpty,
      reason:
          'bash joins `\\<newline>` through the following line; a '
          'comment there swallows the rest of the chain — the exact '
          'gh-2649 shape (offending steps: ${offenders.join(', ')})',
    );
  });
}
