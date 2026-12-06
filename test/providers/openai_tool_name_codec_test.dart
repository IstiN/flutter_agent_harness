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

  group('payload grammar (static helpers)', () {
    test('isProviderSafe mirrors the observed endpoint grammar', () {
      expect(OpenAiToolNameCodec.isProviderSafe('read_file'), isTrue);
      expect(OpenAiToolNameCodec.isProviderSafe('a-b_C9'), isTrue);
      expect(OpenAiToolNameCodec.isProviderSafe('outlook.read'), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe(''), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe('a b'), isFalse);
      expect(OpenAiToolNameCodec.isProviderSafe('café'), isFalse);
    });
  });
}
