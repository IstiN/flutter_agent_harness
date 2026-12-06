// Pure-codec unit tests for the OpenAI tool-name provider boundary
// (gh-2653, UT-NAME-1/2 + UT-HIST-1 map layer). The canonical registry keeps
// dotted Outlook ids; the wire grammar of strict OpenAI-compatible endpoints
// accepts only ^[A-Za-z0-9_-]+$; the codec plans one deterministic
// bidirectional name mapping per request.
//
// Naming contract (gh-2653 Architecture §1):
// - safe names pass unchanged;
// - unsafe names encode `fah1_` + UTF-8 payload: letters/digits/`-` copy,
//   `_` → `_u`, `.` → `_d`, every other byte → `_xhh_` (lowercase hex);
// - decode is a reverse-map lookup allowlisted to ACTIVE canonical names —
//   history-only / unknown / malformed wire names never execute;
// - canonical→wire and wire→canonical collisions fail with BOTH canonical
//   names before any HTTP traffic.
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('encode (canonical → wire)', () {
    test('required stable aliases for the three Outlook ids', () {
      final codec = OpenAiToolNameCodec.build(
        activeNames: const [
          'outlook.read_current_item',
          'outlook.read_attachment',
          'outlook.insert_draft_body',
        ],
      );
      expect(
        codec.encode('outlook.read_current_item'),
        'fah1_outlook_dread_ucurrent_uitem',
      );
      expect(
        codec.encode('outlook.read_attachment'),
        'fah1_outlook_dread_uattachment',
      );
      expect(
        codec.encode('outlook.insert_draft_body'),
        'fah1_outlook_dinsert_udraft_ubody',
      );
    });

    test('safe names pass unchanged (identity)', () {
      final codec = OpenAiToolNameCodec.build(
        activeNames: const ['read_file', 'bash-run-1', 'AskUserQuestions9'],
      );
      expect(codec.encode('read_file'), 'read_file');
      expect(codec.encode('bash-run-1'), 'bash-run-1');
      expect(codec.encode('AskUserQuestions9'), 'AskUserQuestions9');
    });

    test('underscore and dot payloads, mixed with copy-through', () {
      final codec = OpenAiToolNameCodec.build(activeNames: const ['a_b.c']);
      expect(codec.encode('a_b.c'), 'fah1_a_ub_dc');
    });

    test('non-ASCII bytes ride _xhh_ (lowercase hex, per UTF-8 byte)', () {
      final codec = OpenAiToolNameCodec.build(activeNames: const ['café']);
      // é = U+00E9 → UTF-8 bytes C3 A9.
      expect(codec.encode('café'), 'fah1_caf_xc3__xa9_');
    });

    test('every produced wire name matches the observed provider grammar', () {
      const names = [
        'outlook.read_current_item',
        'outlook.read_attachment',
        'outlook.insert_draft_body',
        'weird name with spaces!',
        'no.downward.dots',
        'ünïcode',
      ];
      final codec = OpenAiToolNameCodec.build(activeNames: names);
      final pattern = RegExp(r'^[A-Za-z0-9_-]+$');
      for (final name in names) {
        expect(pattern.hasMatch(codec.encode(name)), isTrue, reason: name);
      }
    });

    test('encoding is deterministic (same input → same alias)', () {
      final a = OpenAiToolNameCodec.build(
        activeNames: const ['outlook.read_attachment'],
      );
      final b = OpenAiToolNameCodec.build(
        activeNames: const ['outlook.read_attachment'],
      );
      expect(
        a.encode('outlook.read_attachment'),
        b.encode('outlook.read_attachment'),
      );
    });
  });

  group('decode (wire → canonical)', () {
    test('each alias resolves to its canonical tool', () {
      final codec = OpenAiToolNameCodec.build(
        activeNames: const [
          'outlook.read_current_item',
          'outlook.read_attachment',
          'outlook.insert_draft_body',
        ],
      );
      expect(
        codec.decode('fah1_outlook_dread_ucurrent_uitem'),
        'outlook.read_current_item',
      );
      expect(
        codec.decode('fah1_outlook_dread_uattachment'),
        'outlook.read_attachment',
      );
      expect(
        codec.decode('fah1_outlook_dinsert_udraft_ubody'),
        'outlook.insert_draft_body',
      );
    });

    test('safe canonical names decode identically', () {
      final codec = OpenAiToolNameCodec.build(activeNames: const ['read_file']);
      expect(codec.decode('read_file'), 'read_file');
    });

    test('unknown wire names stay unmapped (null → unknown-tool path)', () {
      final codec = OpenAiToolNameCodec.build(activeNames: const ['read_file']);
      expect(codec.decode('fah1_outlook_dread_ucurrent_uitem'), isNull);
      expect(codec.decode('fah1_malformed__xzz_'), isNull);
      expect(codec.decode('not_a_tool'), isNull);
    });

    test('history-only aliases never execute (not in the reverse map)', () {
      // outlook.read_current_item appears ONLY in history, not as an active
      // tool — the alias must not resolve.
      final codec = OpenAiToolNameCodec.build(
        activeNames: const ['read_file'],
        historyNames: const ['outlook.read_current_item'],
      );
      expect(
        codec.encode('outlook.read_current_item'),
        'fah1_outlook_dread_ucurrent_uitem',
      );
      expect(codec.decode('fah1_outlook_dread_ucurrent_uitem'), isNull);
    });

    test('legacy canonical dotted inbound name works while active', () {
      // A provider echoing the pre-fix canonical name must still dispatch.
      final codec = OpenAiToolNameCodec.build(
        activeNames: const ['outlook.read_current_item'],
      );
      expect(
        codec.decode('outlook.read_current_item'),
        'outlook.read_current_item',
      );
    });

    test('alias decoding never double-decodes', () {
      final codec = OpenAiToolNameCodec.build(
        activeNames: const ['outlook.read_current_item'],
      );
      // Decoding the decoded output again changes nothing (the canonical
      // name is not a `fah1_` payload).
      final once = codec.decode('fah1_outlook_dread_ucurrent_uitem');
      expect(codec.decode(once!), once);
    });
  });

  group('collisions', () {
    test('safe canonical tool named like a generated alias fails', () {
      expect(
        () => OpenAiToolNameCodec.build(
          activeNames: const [
            'outlook.read_current_item',
            'fah1_outlook_dread_ucurrent_uitem',
          ],
        ),
        throwsA(
          isA<OpenAiToolNameCollisionException>()
              .having(
                (e) => e.canonicalNames,
                'canonicalNames',
                unorderedEquals([
                  'outlook.read_current_item',
                  'fah1_outlook_dread_ucurrent_uitem',
                ]),
              )
              .having(
                (e) => e.wireName,
                'wireName',
                'fah1_outlook_dread_ucurrent_uitem',
              ),
        ),
      );
    });

    test('two unsafe names encoding to the same alias fail', () {
      // `a.b` → fah1_a_db and a canonical literally `fah1_a_db` collide.
      expect(
        () =>
            OpenAiToolNameCodec.build(activeNames: const ['a.b', 'fah1_a_db']),
        throwsA(isA<OpenAiToolNameCollisionException>()),
      );
    });

    test('collision across active tool and history name fails', () {
      expect(
        () => OpenAiToolNameCodec.build(
          activeNames: const ['outlook.read_current_item'],
          historyNames: const ['fah1_outlook_dread_ucurrent_uitem'],
        ),
        throwsA(isA<OpenAiToolNameCollisionException>()),
      );
    });

    test('the same name in active and history sets is not a collision', () {
      expect(
        () => OpenAiToolNameCodec.build(
          activeNames: const ['outlook.read_current_item'],
          historyNames: const ['outlook.read_current_item'],
        ),
        returnsNormally,
      );
    });
  });

  group('name-length guard', () {
    test('an encoded alias over the 64-char endpoint cap fails locally', () {
      // 30 dots: `fah1_` + 30 × `_d` = 95 wire chars > 64 — the endpoint
      // would answer 400; build() must refuse before HTTP.
      final canonical = 'a${'.' * 30}z';
      expect(
        () => OpenAiToolNameCodec.build(activeNames: [canonical]),
        throwsA(
          isA<OpenAiToolNameTooLongException>()
              .having((e) => e.canonicalName, 'canonicalName', canonical)
              .having((e) => e.wireName, 'wireName', 'fah1_a${'_d' * 30}z')
              .having(
                (e) => e.limit,
                'limit',
                OpenAiToolNameCodec.maxProviderNameLength,
              ),
        ),
      );
    });

    test('an already-safe canonical over the cap fails locally too', () {
      // 65 plain letters pass the grammar untouched — still too long.
      expect(
        () => OpenAiToolNameCodec.build(activeNames: ['a' * 65]),
        throwsA(
          isA<OpenAiToolNameTooLongException>().having(
            (e) => e.wireName.length,
            'wireName.length',
            65,
          ),
        ),
      );
    });

    test('a wire name of exactly 64 chars is accepted', () {
      // An unsafe canonical whose alias lands exactly on the cap:
      // `fah1_` + `_d` + 57 letters = 64.
      final canonical = '.${'a' * 57}';
      final codec = OpenAiToolNameCodec.build(activeNames: [canonical]);
      expect(codec.encode(canonical), 'fah1__d${'a' * 57}');
      expect(
        codec.encode(canonical).length,
        OpenAiToolNameCodec.maxProviderNameLength,
      );
      // The safe path is capped identically: 64 grammar-conforming chars
      // pass untouched.
      expect(
        OpenAiToolNameCodec.encodeName('b' * 64).length,
        OpenAiToolNameCodec.maxProviderNameLength,
      );
    });
  });

  group('payload grammar (static helpers)', () {
    test('isProviderSafe mirrors the observed endpoint grammar', () {
      expect(OpenAiToolNameCodec.isProviderSafe('read_file'), isTrue);
      expect(OpenAiToolNameCodec.isProviderSafe('a-b_C9'), isTrue);
      expect(OpenAiToolNameCodec.isProviderSafe('outlook.read'), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe(''), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe('a b'), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe('café'), isFalse);
    });

    test('every encoded alias parses back through the documented payload '
        'grammar (independent test-side decoder, UT-NAME-1)', () {
      // Exact-string pins for the three required aliases (the wire form
      // is a compatibility contract, not an implementation detail):
      expect(
        _decodeAliasPayload('fah1_outlook_dread_ucurrent_uitem'),
        'outlook.read_current_item',
      );
      expect(
        _decodeAliasPayload('fah1_outlook_dread_uattachment'),
        'outlook.read_attachment',
      );
      expect(
        _decodeAliasPayload('fah1_outlook_dinsert_udraft_ubody'),
        'outlook.insert_draft_body',
      );
      // Safe names are their own wire form — underscore-bearing ones too
      // (`_` is inside the endpoint grammar).
      expect(_decodeAliasPayload('read_file'), 'read_file');
      expect(_decodeAliasPayload('trailing_'), 'trailing_');
      expect(_decodeAliasPayload('__double'), '__double');
      // Property round trips over the tricky payload shapes: dotted,
      // underscore-bearing, non-ASCII (Latin-1 supplement), and astral
      // multi-byte canonical names all parse back to the exact input.
      const names = <String>[
        'my_tool.v2',
        '_leading.underscore',
        'dot_under_.x',
        'naïve.tool',
        '日本.mail',
        'emoji🚀.read',
        'a-b_C9.d',
      ];
      for (final name in names) {
        final wire = OpenAiToolNameCodec.encodeName(name);
        expect(wire, isNot(name), reason: '$name must encode');
        expect(
          _decodeAliasPayload(wire),
          name,
          reason: 'wire form of "$name" ($wire) must parse back',
        );
      }
    });

    test('malformed alias payloads cannot parse (UT-NAME-2: unknown wire '
        'names never resolve)', () {
      // Bare/trailing underscores, unknown escape letters, uppercase
      // hex, truncated hex escapes: the grammar decoder rejects all of
      // them — and the RUNTIME decode (map lookup) never even tries.
      for (final bad in <String>[
        'fah1_a_b',
        'fah1_x_',
        'fah1_w3_2',
        'fah1_xc3xaf_', // uppercase hex
        'fah1_a_xc3', // truncated hex escape (no closing underscore)
        'fah1_a_xc', // short hex escape
        'fah1_xc3_a', // missing closing underscore
        'fah1__xff_', // 0xFF alone is not valid UTF-8
      ]) {
        expect(_decodeAliasPayload(bad), isNull, reason: bad);
      }
    });
  });
}

/// Test-side decoder mirroring the documented payload grammar
/// (`fah1_` + letters/digits/`-` copy, `_u` → `_`, `_d` → `.`,
/// `_xhh_` → byte, lowercase hex). Null on any malformed payload.
String? _decodeAliasPayload(String wire) {
  const prefix = 'fah1_';
  if (!wire.startsWith(prefix)) return wire;
  final payload = wire.substring(prefix.length);
  // Full-grammar validation: every payload unit is a plain grammar char or
  // a complete escape (`_u`, `_d`, `_x` + two lowercase hex + `_`).
  if (!RegExp(r'^([A-Za-z0-9-]|_u|_d|_x[0-9a-f]{2}_)+$').hasMatch(payload)) {
    return null;
  }
  final bytes = <int>[];
  for (final m in RegExp('_u|_d|_x([0-9a-f]{2})_|.').allMatches(payload)) {
    final hex = m[1];
    if (hex != null) {
      bytes.add(int.parse(hex, radix: 16));
    } else if (m[0] == '_u') {
      bytes.add(0x5F);
    } else if (m[0] == '_d') {
      bytes.add(0x2E);
    } else {
      bytes.addAll(utf8.encode(m[0]!));
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}
