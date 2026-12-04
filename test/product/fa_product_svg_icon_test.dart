import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  const valid =
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
      '<path d="M4 4h16v16H4z" fill="#123456"/></svg>';

  Uri dataUri(String source) =>
      Uri.parse('data:image/svg+xml,${Uri.encodeComponent(source)}');

  group('FaProductSvgIcon sanitize — accepted sources (UT-ICON-1)', () {
    test('a plain product icon sanitizes without change of meaning', () {
      final out = FaProductSvgIcon.sanitize(valid);
      expect(out, contains('<svg'));
      expect(out, contains('viewBox="0 0 24 24"'));
      expect(out, contains('<path'));
    });

    test('an inline data URI decodes and sanitizes', () {
      final out = FaProductSvgIcon.sanitize(dataUri(valid).toString());
      expect(out, contains('<path'));
    });

    test('a base64 data URI decodes and sanitizes', () {
      final encoded = base64Encode(utf8.encode(valid));
      final out = FaProductSvgIcon.sanitize(
        'data:image/svg+xml;base64,$encoded',
      );
      expect(out, contains('<path'));
    });

    test('XML declaration, doctype and comments are stripped', () {
      final noisy =
          '<?xml version="1.0" encoding="UTF-8"?>\n'
          '<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" '
          '"http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">\n'
          '<!-- a comment -->$valid';
      final out = FaProductSvgIcon.sanitize(noisy);
      expect(out, isNot(contains('<!DOCTYPE')));
      expect(out, isNot(contains('<!--')));
      expect(out, contains('<path'));
    });

    test('a 64x64 viewBox is accepted (boundary)', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 64 64"><rect width="64" height="64"/></svg>',
      );
      expect(out, contains('viewBox="0 0 64 64"'));
    });

    test('width/height substitute for a missing viewBox', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg width="48" height="48"><circle r="20"/></svg>',
      );
      expect(out, contains('<circle'));
    });

    test('several sibling shapes survive sanitization', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 24 24">'
        '<rect x="1" y="1" width="10" height="10"/>'
        '<rect x="12" y="12" width="10" height="10"/></svg>',
      );
      expect('<rect'.allMatches(out), hasLength(2));
    });

    test('fragment and same-document references stay allowed', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 24 24"><defs><rect id="a" width="4" height="4"/>'
        '</defs><use href="#a"/></svg>',
      );
      expect(out, contains('<use href="#a"/>'));
    });

    test('built-in and numeric character references stay allowed', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 4 4"><text>&amp; &#65;</text></svg>',
      );
      expect(out, contains('&amp;'));
      expect(out, contains('A'));
    });

    test('exactly the node budget is accepted', () {
      // gh-2620 E3 documents ≤ 2 000 nodes (the review caught the const at
      // 200 — 10x stricter than the ticket); the boundary rides the new
      // budget in both directions.
      final shapes = List.generate(1999, (i) => '<rect x="$i" width="1"/>');
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 64 64">${shapes.join()}</svg>',
        inline: false,
      );
      expect('<rect'.allMatches(out), hasLength(1999));
    });
  });

  group('FaProductSvgIcon sanitize — rejections (UT-ICON-2)', () {
    void expectRejected(String source, String reasonFragment) {
      try {
        FaProductSvgIcon.sanitize(source);
        fail('expected rejection ($reasonFragment)');
      } on FaProductSvgIconException catch (error) {
        expect(error.reason, contains(reasonFragment));
      }
    }

    test('script element is rejected; removing it sanitizes', () {
      expectRejected(
        '<svg viewBox="0 0 24 24"><script>alert(1)</script></svg>',
        'script',
      );
      expect(
        FaProductSvgIcon.sanitize('<svg viewBox="0 0 24 24"/>'),
        isNotEmpty,
      );
    });

    test(
      'on* event-handler attributes are rejected; removing them sanitizes',
      () {
        expectRejected(
          '<svg viewBox="0 0 24 24"><rect onload="alert(1)" width="4"/></svg>',
          'event handler',
        );
        expectRejected(
          '<svg viewBox="0 0 24 24" onclick="alert(1)"/>',
          'event handler',
        );
        expect(
          FaProductSvgIcon.sanitize(
            '<svg viewBox="0 0 24 24"><rect width="4"/></svg>',
          ),
          isNotEmpty,
        );
      },
    );

    test('foreignObject is rejected; removing it sanitizes', () {
      expectRejected(
        '<svg viewBox="0 0 24 24"><foreignObject width="4" height="4"/>'
            '</svg>',
        'foreignObject',
      );
      expect(
        FaProductSvgIcon.sanitize('<svg viewBox="0 0 24 24"/>'),
        isNotEmpty,
      );
    });

    test('external href targets are rejected; fragments stay allowed', () {
      expectRejected(
        '<svg viewBox="0 0 24 24"><a href="https://evil.example">x</a></svg>',
        'external reference',
      );
      expectRejected(
        '<svg viewBox="0 0 24 24"><use href="//evil.example/a"/></svg>',
        'external reference',
      );
      expectRejected(
        '<svg viewBox="0 0 24 24"><image href="http://evil.example/a.png"/>'
            '</svg>',
        'external reference',
      );
      expect(
        FaProductSvgIcon.sanitize(
          '<svg viewBox="0 0 24 24"><use href="#a"/></svg>',
        ),
        isNotEmpty,
      );
    });

    test('a src attribute to an external URL is rejected', () {
      expectRejected(
        '<svg viewBox="0 0 24 24"><image src="https://evil.example/a.png"/>'
            '</svg>',
        'external reference',
      );
    });

    test('xlink:href external references are rejected', () {
      expectRejected(
        '<svg viewBox="0 0 24 24" '
            'xmlns:xlink="http://www.w3.org/1999/xlink">'
            '<use xlink:href="https://evil.example/a"/></svg>',
        'external reference',
      );
    });

    test('unknown href schemes are rejected outright (javascript:, ftp:)',
        () {
      // gh-2620 review digest follow-up: pin the scheme arm of the
      // reference check — only data: and relative/fragment refs stay.
      expectRejected(
        '<svg viewBox="0 0 24 24"><a href="javascript:alert(1)">x</a></svg>',
        'external reference (javascript:)',
      );
      expectRejected(
        '<svg viewBox="0 0 24 24"><image href="ftp://evil/a.png"/></svg>',
        'external reference (ftp:)',
      );
    });

    test('data: hrefs stay allowed (flutter_svg decodes them inline)', () {
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 0 24 24">'
            '<image href="data:image/png;base64,aGVsbG8="/></svg>',
      );
      expect(out, contains('data:image/png;base64,aGVsbG8='));
    });

    test('ENTITY declarations are rejected', () {
      expectRejected(
        '<!DOCTYPE svg [<!ENTITY xxe "evil">]>'
            '<svg viewBox="0 0 24 24"><text>&xxe;</text></svg>',
        'entity declarations',
      );
    });

    test('unknown named entities are rejected', () {
      expectRejected(
        '<svg viewBox="0 0 24 24"><text>&evil;</text></svg>',
        'unknown entity',
      );
    });

    test('a viewBox above 64x64 units is rejected', () {
      expectRejected('<svg viewBox="0 0 65 24"/>', 'viewBox');
    });

    test('a negative viewBox SIZE (width/height) is rejected', () {
      // gh-2620 T3: the size constraint stays on values[2]/[3]; a negative
      // width or height pins no geometry and is rejected.
      expectRejected('<svg viewBox="0 0 -24 24"/>', 'viewBox');
      expectRejected('<svg viewBox="-12 -12 -24 24"/>', 'viewBox');
    });

    test('a negative viewBox origin is accepted (centered coordinates)', () {
      // gh-2620 review T3: min-x/min-y are an origin, not a size — centered
      // coordinate systems (viewBox="-12 -12 24 24", the 0 -960 960 960
      // style) are widespread in product icon sets and were falsely
      // rejected. Only width/height carry the non-negativity + ≤64 checks.
      final out = FaProductSvgIcon.sanitize(
        '<svg viewBox="-12 -12 24 24"><circle cx="-6" cy="0" r="6"/></svg>',
      );
      expect(out, contains('viewBox="-12 -12 24 24"'));
      final material = FaProductSvgIcon.sanitize(
        '<svg viewBox="0 -48 64 64"><path d="M0 0h64v64H0z"/></svg>',
      );
      expect(material, contains('viewBox="0 -48 64 64"'));
    });

    test('oversized inline sources are rejected at the 4 KiB budget', () {
      final big = '<svg viewBox="0 0 24 24"><path d="${'a' * 5000}"/></svg>';
      expectRejected(big, '4 KiB');
      // The same source passes when staged (larger budget).
      expect(FaProductSvgIcon.sanitize(big, inline: false), isNotEmpty);
    });

    test('sources above the 64 KiB build budget are rejected', () {
      final huge = '<svg viewBox="0 0 24 24"><path d="${'a' * 70000}"/></svg>';
      try {
        FaProductSvgIcon.sanitize(huge, inline: false);
        fail('expected 64 KiB rejection');
      } on FaProductSvgIconException catch (error) {
        expect(error.reason, contains('64 KiB'));
      }
    });

    test('more nodes than the budget are rejected', () {
      // gh-2620 E3: the budget is 2 000 — 2001 nodes fit, 2001+ do not.
      final shapes = List.generate(2001, (i) => '<rect x="$i" width="1"/>');
      try {
        FaProductSvgIcon.sanitize(
          '<svg viewBox="0 0 64 64">${shapes.join()}</svg>',
          inline: false,
        );
        fail('expected node-budget rejection');
      } on FaProductSvgIconException catch (error) {
        expect(error.reason, contains('node budget'));
      }
    });

    test('malformed XML is rejected', () {
      expectRejected('<svg viewBox="0 0 24 24"><rect></svg>', 'malformed');
      expectRejected('not svg at all', 'malformed');
      expectRejected('<svg viewBox="0 0 24 24"><rect width="4"', 'malformed');
    });

    test('a non-svg root element is rejected', () {
      expectRejected('<html><body/></html>', 'root');
    });

    test('an undecodable data URI is rejected', () {
      expectRejected('data:image/svg+xml,%ZZnot-percent-encoded', 'data URI');
    });

    test('an empty source is rejected', () {
      expectRejected('', 'empty');
    });

    test('a percent unit in width/height is rejected', () {
      expectRejected('<svg width="100%" height="100%"/>', 'viewBox');
    });
  });
}
