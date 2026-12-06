// Provider-safe tool naming for the OpenAI Chat Completions adapter
// (gh-2653). Canonical tool ids keep their registry identities — including
// dotted Outlook ids like `outlook.read_current_item` — while everything
// crossing the wire uses names matching the strict endpoint grammar
// `^[A-Za-z0-9_-]+$` (observed rejection: `Function at index 18 has an
// invalid name: "outlook.read_current_item". Only a-z, A-Z, 0-9,
// underscores, and dashes are allowed.`).
//
// One deterministic bidirectional plan is built PER REQUEST from the active
// `Context.tools` names plus every historical name being serialized:
//
// - outbound (encode): tool definitions, assistant-history
//   `tool_calls[].function.name`, optional tool-result `name`;
// - inbound (decode): streamed tool-call names, resolved exactly once at
//   ingestion through a reverse map allowlisted to ACTIVE canonical tools —
//   unknown, malformed, ambiguous, and history-only names stay unmapped and
//   take the normal unknown-tool path (never fuzzy decoding, never
//   decode-then-register).
//
// Aliases are pure serialization: registry keys, approval prompts/overrides,
// Settings/load modes, semantic messages, and persisted histories stay
// canonical. A provider response can never mint or register a tool through
// an alias.
library;

import 'dart:convert';

/// The observed provider grammar for OpenAI Chat Completions function names.
final RegExp _providerSafeName = RegExp(r'^[A-Za-z0-9_-]+$');

/// Prefix marking an encoded (unsafe-canonical) wire name.
const String _aliasPrefix = 'fah1_';

/// A request cannot be serialized safely: two distinct canonical names map
/// to the same wire name (a safe canonical tool literally named like a
/// generated `fah1_…` alias is the typical case). The adapter raises this
/// BEFORE the HTTP request — the turn fails locally with a diagnostic
/// naming both canonical names instead of a provider 400.
final class OpenAiToolNameCollisionException implements Exception {
  OpenAiToolNameCollisionException({
    required this.canonicalNames,
    required this.wireName,
  });

  /// Every canonical name competing for [wireName] (always ≥ 2).
  final List<String> canonicalNames;

  /// The wire name both canonical names would serialize to.
  final String wireName;

  @override
  String toString() =>
      'OpenAI tool-name collision: ${canonicalNames.join(' and ')} all '
      'serialize to wire name "$wireName"; refusing to send an ambiguous '
      'request (no tool can be dispatched safely). Rename one of the '
      'canonical tools.';
}

/// Deterministic bidirectional tool-name plan for one OpenAI Completions
/// request. See the library comment for the naming contract.
final class OpenAiToolNameCodec {
  OpenAiToolNameCodec._(this._reverse);

  /// wire → canonical, allowlisted to ACTIVE names only (execution map).
  final Map<String, String> _reverse;

  /// Builds the plan. Throws [OpenAiToolNameCollisionException] when any
  /// two distinct canonical names (active or history) serialize to the same
  /// wire name, or when a generated alias collides with a different
  /// canonical name on the inbound side.
  factory OpenAiToolNameCodec.build({
    required Iterable<String> activeNames,
    Iterable<String> historyNames = const [],
  }) {
    final forward = <String, String>{};
    final wireOwners = <String, String>{};
    void add(String canonical) {
      final wire = encodeName(canonical);
      final existingOwner = wireOwners[wire];
      if (existingOwner != null && existingOwner != canonical) {
        throw OpenAiToolNameCollisionException(
          canonicalNames: [existingOwner, canonical]..sort(),
          wireName: wire,
        );
      }
      wireOwners[wire] = canonical;
      forward[canonical] = wire;
    }

    final seen = <String>{...activeNames};
    for (final name in activeNames) {
      add(name);
    }
    for (final name in historyNames) {
      if (seen.add(name)) add(name);
    }

    // The execution reverse map is allowlisted to ACTIVE canonical tools:
    // history-only aliases stay unmapped so a replayed alias cannot execute.
    final reverse = <String, String>{};
    for (final canonical in activeNames.toSet()) {
      final wire = forward[canonical]!;
      final existing = reverse[wire];
      if (existing != null && existing != canonical) {
        throw OpenAiToolNameCollisionException(
          canonicalNames: [existing, canonical]..sort(),
          wireName: wire,
        );
      }
      reverse[wire] = canonical;
      // Legacy inbound identity: a provider echoing the pre-fix canonical
      // dotted name must still dispatch while the tool is active. Safe
      // (grammar-conforming) canonical names are already their own wire
      // form; this identity entry covers canonical names a non-strict
      // endpoint may hand back verbatim.
      final legacy = reverse[canonical];
      if (legacy != null && legacy != canonical) {
        throw OpenAiToolNameCollisionException(
          canonicalNames: [legacy, canonical]..sort(),
          wireName: canonical,
        );
      }
      reverse[canonical] = canonical;
    }
    return OpenAiToolNameCodec._(Map.unmodifiable(reverse));
  }

  /// Whether [name] already matches the provider grammar untouched.
  static bool isProviderSafe(String name) => _providerSafeName.hasMatch(name);

  /// Canonical → wire. Safe names pass unchanged; anything else encodes to
  /// `fah1_` plus its UTF-8 payload: letters/digits/`-` copy, `_` → `_u`,
  /// `.` → `_d`, every other byte → `_xhh_` (lowercase hex). Never truncates
  /// and never replaces dots with ambiguous bare underscores.
  static String encodeName(String canonical) {
    if (isProviderSafe(canonical)) {
      return canonical;
    }
    final buffer = StringBuffer(_aliasPrefix);
    for (final byte in utf8.encode(canonical)) {
      buffer.write(_encodeByte(byte));
    }
    return buffer.toString();
  }

  static String _encodeByte(int byte) {
    if ((byte >= 0x41 && byte <= 0x5A) ||
        (byte >= 0x61 && byte <= 0x7A) ||
        (byte >= 0x30 && byte <= 0x39) ||
        byte == 0x2D) {
      return String.fromCharCode(byte);
    }
    if (byte == 0x5F) return '_u'; // '_'
    if (byte == 0x2E) return '_d'; // '.'
    return '_x${byte.toRadixString(16).padLeft(2, '0')}_';
  }

  /// Wire → canonical, or null when the wire name is not in the request's
  /// allowlisted map (unknown / malformed / history-only / ambiguity-safe).
  String? decode(String wire) => _reverse[wire];

  /// Request-scoped canonical → wire (see [encodeName] for the payload).
  String encode(String canonical) => encodeName(canonical);

  /// Pure payload decode of an encoded name (no allowlist): null when the
  /// payload after `fah1_` is malformed. Exposed for tests.
  ///
  /// Complexity note (CRAP ratchet): the validation regex rejects any `_`
  /// that does not open a well-formed escape BEFORE the replacement pass,
  /// so every helper here stays at CC ≤ 3 and measures ≤ 12 even at 0%
  /// coverage.
  static String? decodePayload(String wire) {
    if (!wire.startsWith(_aliasPrefix)) return null;
    final payload = wire.substring(_aliasPrefix.length);
    if (_brokenEscape.hasMatch(payload)) return null;
    return _utf8OrNull(_inflate(payload).codeUnits);
  }

  /// `_` not opening `_u`, `_d`, or `_xhh_` (two LOWERCASE hex digits and
  /// the closing underscore) — includes bare/trailing underscores, unknown
  /// escape letters, wrong-case hex, and truncated hex escapes.
  static final RegExp _brokenEscape = RegExp('_(?!u|d|x[0-9a-f]{2}_)');

  static final RegExp _escape = RegExp('_u|_d|_x([0-9a-f]{2})_');

  /// `_u` → `_`, `_d` → `.` (the two-letter escape table).
  static const Map<String, String> _simpleEscapes = {'_u': '_', '_d': '.'};

  static String _inflateEscape(RegExpMatch m) {
    final hex = m[1];
    if (hex == null) return _simpleEscapes[m[0]!]!;
    return String.fromCharCode(int.parse(hex, radix: 16));
  }

  /// Every payload character is ASCII by construction (non-ASCII canonical
  /// bytes only travel as `_xhh_`), so the inflated string's code units ARE
  /// the decoded UTF-8 bytes.
  static String _inflate(String payload) =>
      payload.replaceAllMapped(_escape, _inflateEscape);

  static String? _utf8OrNull(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return null; // payload bytes are not valid UTF-8 — malformed
    }
  }
}
