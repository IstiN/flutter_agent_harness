// REG guard for the gh-1000 rework CI breakage family: a merge of main
// into the feature branch resolved `bin/fah.dart` and
// `lib/src/cli/session_commands.dart` as TAKE-OURS, silently deleting
// main's boot wiring (wire-serve interception #1103, the jsr pass-through
// gh-1033, session rotation warnings gh-1077, the provider-timeout env
// override #1036, gh-1059 boot diagnostics, the fresh-install wizard #969,
// the quota feed #823, skill toggles #1151, the gh-968 resume parity
// budget + mailbox-prefix projection, and the #964 authHeader restore).
// Nothing failed to COMPILE — the dropped call sites went away together
// with their imports — so `dart analyze` stayed green and the break only
// surfaced as red CI legs (and a `fa wire-serve --stdio` that answered
// "unknown argument: --stdio").
//
// Hermetic source grep (no PTY, no network), runs in the DEFAULT suite so
// the pre-commit fast gate enforces it: every boot-wiring symbol that the
// lib/bin layers provide for the executable MUST be referenced from the
// executable's main. A future rename updates the guard in the same commit
// — a drop is never silent again.
import 'dart:io';

import 'package:test/test.dart';

/// Each entry: file → symbols whose ONLY reason to exist is the bin main
/// wiring (or, for the `part of agent_cli.dart` session extension, the
/// resume glue main-side boot mirrors). The comment names the feature so
/// an intentional removal updates this list knowingly.
const _requiredReferences = <String, List<String>>{
  // gh-1232: the executable's library — `bin/fah.dart` plus the bin/
  // part files it declares. The check concatenates them (see
  // _executableSource), so a symbol is pinned no matter which of them
  // it lives in; a symbol leaving the executable library entirely is
  // still a violation.
  'bin/fah.dart': [
    // `fa wire-serve` interception (issue #1103).
    'splitWireServeArgs',
    // `fa jsr …` pass-through (gh-1033).
    'runJsrCliCommand',
    // The `fa session` verbs intercepted without an agent boot: list
    // (issue #198), repair (gh-1073), and clean (gh-1746 AC6). The clean
    // verb shares the list branch's io/env/root and the presence store
    // (gh-1746 review: the wiring must not drift between verbs).
    'runSessionListCliCommand',
    'runSessionRepairCliCommand',
    'runSessionCleanCliCommand',
    // Session segment rotation warnings on stderr (gh-1077).
    'onRotationWarning',
    // FA_PROVIDER_TIMEOUT_SECONDS env override fold-in (issue #1036).
    'applyProviderTimeoutEnvOverride',
    // Boot key diagnostics — every read logged / nothing-resolved warning
    // (gh-1059).
    'secureKeyBootDiagnostics',
    // Fresh-install guided add-provider wizard (issue #969).
    'freshInstallProviderState',
    // Provider quota badge + queue quota feed rebind (issue #823).
    'attachProviderQueueQuotaFeed',
    // Global per-skill toggles (`skills:` section, issue #1151).
    'skillToggles',
    // gh-1198: the --stream-thinking flag > output.streamThinking config
    // resolution wired into the run config.
    'resolveStreamThinking',
  ],
  'bin/fah_runapp.dart': [
    // gh-2764 (AC1/REG-1): the production CLI boot wires the real lease
    // store — nullable config is a test/web seam only. The exact
    // construction pins BOTH the injection and the env: deleting the
    // argument silently re-opens the two-terminal co-drive hole while
    // every manually injected AgentCli test stays green.
    'leaseStore: FileSessionLeaseStore(env: cliEnv)',
    // gh-2764 review digest (E12): the tty diagnostic resolves the real
    // controlling terminal — TTY first, SSH_TTY fallback — so the banner
    // is honest on ssh-launched sessions instead of always `unknown`.
    "leaseTerminal:\n            Platform.environment['TTY'] ?? Platform.environment['SSH_TTY'],",
  ],
  'lib/src/cli/session_commands.dart': [
    // gh-968 (AC-R3): resume prices the FIRST request (parity budget).
    'resumeParityBudget',
    // gh-968: the messaging section's mailbox prefix is projected at
    // resume, before mailbox-prefix sync runs in boot order.
    'assignMailboxPrefix',
    // Issue #964: a restored endpoint's saved authHeader survives.
    'authHeaderForBaseUrl',
  ],
};

/// gh-1232 + W2-2 (#2546): the executable library was first split into
/// bin/ `part` files, then converted partless (W2-2) — those files are
/// real libraries now, imported (not declared) by the entry. The guard
/// pins symbols to the whole executable library: the primary source and
/// the transitive closure of its `part`/`import`/`export` references to
/// `fah_*.dart` bin libraries, concatenated. `bin/fah_hub_plugin.dart`
/// stays out: the network-presence guard pins it as its own surface, and
/// double-counting it here would break the exact construction counts.
String _executableSource() {
  final buffer = StringBuffer();
  final seen = <String>{};
  void visit(String name) {
    if (!seen.add(name)) return;
    final source = File('bin/$name').readAsStringSync();
    buffer.write('\n$source');
    for (final match in RegExp(
      "^(?:part|import|export) '(fah_[^']+\\.dart)';",
      multiLine: true,
    ).allMatches(source)) {
      final next = match[1]!;
      if (next != 'fah_hub_plugin.dart') visit(next);
    }
  }

  visit('fah.dart');
  return buffer.toString();
}

void main() {
  final exeSource = _executableSource();
  test('bin main keeps every boot-wiring symbol (gh-1000 rework reg)', () {
    final violations = <String>[];
    _requiredReferences.forEach((path, symbols) {
      if (path == 'bin/fah.dart') {
        // The executable library: primary + its bin/ part files.
        for (final symbol in symbols) {
          if (!exeSource.contains(symbol)) {
            violations.add('$path: no reference to `$symbol`');
          }
        }
        return;
      }
      final file = File(path);
      if (!file.existsSync()) {
        violations.add('$path: FILE MISSING');
        return;
      }
      final source = file.readAsStringSync();
      for (final symbol in symbols) {
        if (!source.contains(symbol)) {
          violations.add('$path: no reference to `$symbol`');
        }
      }
    });
    expect(
      violations,
      isEmpty,
      reason: '''
A boot-wiring symbol disappeared from the executable's main. This is the
gh-1000-rework failure shape: a take-ours merge resolution deletes main's
call sites together with their imports, analyze stays green, and the
feature dies silently (wire-serve, jsr, rotation warnings, timeout env
override, boot diagnostics, fresh-install wizard, quota feed, skill
toggles, resume parity). If the symbol moved INTENTIONALLY, update
_requiredReferences in the same commit — never delete the reference
without a replacement wiring.
''',
    );
  });

  test('runtime overlay cleanup is wired into every CLI shutdown path', () {
    final runapp = File('bin/fah_runapp.dart').readAsStringSync();
    final util = File('bin/fah_util.dart').readAsStringSync();
    final model = File('bin/fah_model.dart').readAsStringSync();
    // A2A, bridge, interactive Ctrl+C, wire-serve, headless, REPL, and
    // the post-resolution fail wrapper (W2-2 promoted `_fail` → `fail`).
    expect(RegExp(r'await teardownPlugins\(\);').allMatches(runapp).length, 7);
    expect(runapp, contains('fahPluginTeardown = teardownPlugins'));
    expect(util, contains('await fahPluginTeardown?.call()'));
    expect(model, contains('hubHost = plugin'));
  });

  test('post-resolution _fail paths run plugin teardown before exiting '
      '(gh-1895 review)', () {
    final runapp = File('bin/fah_runapp.dart').readAsStringSync();
    expect(runapp, contains('Future<Never> failAfterPlugins'));
    final postSeam = runapp.split('fahPluginTeardown = teardownPlugins;').last;
    // Every bare fail after the teardown seam must route through the
    // wrapper (usage/config failures remove the plaintext overlay before
    // exit); the only direct fail left is the wrapper's own inner call.
    // Boundary regexp: the W2-2 promotion renamed `_fail` → `fail`, so the
    // old private name must never count, and `failAfterPlugins(` must not
    // inflate the count either (`fail(` requires the paren right after).
    expect(RegExp(r'\bfail\(').allMatches(postSeam).length, 1);
    expect(postSeam, contains('await failAfterPlugins('));
  });

  test('REG-preconfig-and-queue: the queue is resolved before '
      'keyCache.preload and the key gate (gh-1781 AC1/AC3)', () {
    // Boot order: the queue scope resolution precedes BOTH the preload and
    // the key gate (a queue-only boot satisfies the gate — AC1); the queue
    // runtime build sits between the preload (it consumes the secrets
    // snapshot) and the gate (an all-keyless queue fails with the loud
    // queue error first — AC3).
    final queueResolve = exeSource.indexOf('resolveProviderQueueAtBoot(');
    final preload = exeSource.indexOf('keyCache.preload(');
    final queueBuild = exeSource.indexOf('ProviderQueueRuntime.build(');
    final keyGate = exeSource.indexOf('startupApiKey(');
    expect(
      queueResolve,
      greaterThan(0),
      reason: 'queue scope resolution wired',
    );
    expect(
      preload,
      greaterThan(queueResolve),
      reason:
          'keyCache.preload must run AFTER the queue resolution so '
          'queue key names feed the preload set (I4)',
    );
    expect(
      queueBuild,
      greaterThan(preload),
      reason:
          'ProviderQueueRuntime.build consumes collectQueueSecrets, '
          'which reads the preloaded store snapshot',
    );
    expect(
      keyGate,
      greaterThan(queueBuild),
      reason:
          'the legacy key gate must see the built queue (queueResolved) '
          'and lose to the queue error when every entry is keyless (I3)',
    );
  });

  test('REG-preconfig-and-queue: queueResolved threads into startupApiKey '
      'and queueSecrets into buildSecretRedactor (gh-1781 I1/I5)', () {
    expect(
      exeSource.contains('queueResolved: queueRuntime != null'),
      isTrue,
      reason: 'startupApiKey must receive the queue presence',
    );
    expect(
      exeSource.contains('queueSecrets: queueSecrets'),
      isTrue,
      reason: 'buildSecretRedactor must receive the queue secrets snapshot',
    );
    expect(
      exeSource.contains('queueEntries: queueResolution?.entries'),
      isTrue,
      reason: 'secureKeyPreloadNames must receive the resolved queue entries',
    );
  });

  test('REG-preconfig-and-queue: the boot model identity follows the queue '
      'head when the launch pinned nothing (gh-1781 I6)', () {
    final override = exeSource.indexOf('queueOwnsBootModel(');
    final assign = exeSource.indexOf(
      'model = queueRuntime.streamFunction.currentModel',
    );
    expect(
      override,
      greaterThan(0),
      reason: 'the boot-model override must ride the shared pure predicate',
    );
    expect(
      assign,
      greaterThan(override),
      reason: 'the queue-head assignment must be gated by the predicate',
    );
  });
}
