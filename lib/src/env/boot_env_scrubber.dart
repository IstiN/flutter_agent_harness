/// The canonical per-process boot environment of a `fa` process, and the
/// scrub policy that keeps it from propagating across the [ExecutionEnv]
/// shell boundary (gh-2891).
///
/// `bin/fah_runapp.dart` consumes a handful of env vars at boot that belong
/// strictly to THIS process instance: `FA_LOG_FILE` opens the per-process
/// `FileMode.write` tee sink (issue #178). When the raw parent environment
/// reaches child shells, a nested `fa` inherits the binding, re-opens the
/// parent's live trace with `O_TRUNC`, and NUL-holes it (the parent tee's
/// `RandomAccessFile` cursor stays at its old offset — the hole reads back
/// as NUL bytes; on Windows the child instead dies on the sharing
/// violation). Scrubbing is key REMOVAL, never an empty-string pin: child
/// tools must see `containsKey == false`, identical to a clean shell
/// (gh-2891 platform fact 3).
///
/// Scope (v1 core): only `FA_LOG_FILE` is scrubed by default. The
/// `FA_PROVIDER_*` / `FA_PROVIDERS_QUEUE` boot bindings form an opt-in
/// tier — scripts inside bash may legitimately invoke `fa` expecting the
/// ambient provider config, so the default set never carries them. The
/// `FAH_SESSION_*` / `FAH_PROVIDER` / `FAH_MODEL` correlation vars are
/// injected ABOVE the scrub boundary ([SessionVarsExecutionEnv]) and are
/// never part of any scrub tier.
///
/// Pure Dart — zero `dart:io`: both the decorator
/// (`BootEnvScrubExecutionEnv`) and web builds consume this library.
/// Windows env keys are case-insensitive (gh-2891 E1); since `Platform`
/// is unreachable here, the case-insensitive mode is a constructor flag
/// the dart:io call sites set from `Platform.isWindows`.
library;

/// The per-process trace/log sink consumed at boot by `bin/fah_runapp.dart`
/// (`logFileFromEnv` → `File(path).openSync(mode: FileMode.write)`).
const faLogFileName = 'FA_LOG_FILE';

/// The v1 core scrub set: per-instance boot vars that must never silently
/// propagate from a `fa` process into its child shells (gh-2891).
const faPerProcessBootEnvVars = <String>{faLogFileName};

/// The opt-in provider boot tier: `FA_PROVIDER_*` preconfig (gh-1570) and
/// the providers queue. NOT part of the default scrub — hosts may compose a
/// scrubber over the union when their embedding guarantees no script
/// depends on the ambient provider binding.
const faProviderBootEnvVars = <String>{
  'FA_PROVIDER_TYPE',
  'FA_PROVIDER_NAME',
  'FA_PROVIDER_CONFIG',
  'FA_PROVIDER_CONFIG_BASE64',
  'FA_PROVIDERS_QUEUE',
};

/// Applies the per-process boot scrub to environment maps.
final class FaBootEnvScrubber {
  /// Creates a scrubber over [vars] (default: the v1 core tier). Set
  /// [caseInsensitive] on Windows so `fa_log_file`-style casing variants
  /// cannot leak through (gh-2891 E1).
  const FaBootEnvScrubber({
    this.vars = faPerProcessBootEnvVars,
    this.caseInsensitive = false,
  });

  /// The boot vars this scrubber removes.
  final Set<String> vars;

  /// Whether env keys match case-insensitively (Windows semantics).
  final bool caseInsensitive;

  /// A copy of this scrubber with a different [vars] set.
  FaBootEnvScrubber withVars(Set<String> vars) =>
      FaBootEnvScrubber(vars: vars, caseInsensitive: caseInsensitive);

  /// The keys of [env] this scrubber removes (original spellings).
  Set<String> matchedKeys(Map<String, String> env) {
    if (vars.isEmpty) return const {};
    if (!caseInsensitive) {
      return env.keys.toSet().intersection(vars);
    }
    final lowered = {for (final name in vars) name.toLowerCase(): name};
    return {
      for (final key in env.keys)
        if (lowered.containsKey(key.toLowerCase())) key,
    };
  }

  /// [env] minus every scrub target: a NEW map (never mutates [env]),
  /// targets removed by key — absent, not blank-pinned.
  Map<String, String> scrub(Map<String, String> env) {
    final matched = matchedKeys(env);
    if (matched.isEmpty) return Map.of(env);
    return Map.of(env)..removeWhere((key, _) => matched.contains(key));
  }

  /// The parent process's own ambient values for the scrub targets, keyed
  /// by the canonical (target) name — the ambient echo a decorator uses to
  /// tell "the parent's own binding re-injected by an env merge" apart
  /// from a caller's explicit per-call override (a different value).
  /// Absent targets are omitted; case variants map to the canonical name.
  Map<String, String> ambientValues(Map<String, String> env) => {
    for (final entry in matchedKeys(env).intersection(env.keys.toSet()))
      canonicalName(entry): env[entry]!,
  };

  /// The canonical scrub-target spelling for [key] (identity in the
  /// case-sensitive mode; the target's own casing in the
  /// case-insensitive one).
  String canonicalName(String key) {
    if (!caseInsensitive) return key;
    for (final name in vars) {
      if (name.toLowerCase() == key.toLowerCase()) return name;
    }
    return key;
  }
}
