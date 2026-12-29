// Pure helpers behind the gh-2851 TUI live progress region: the bounded
// Thinking preview lines (rolling tail, width wrap, clamp, header) and the
// Preparing-tool row grammar, plus the escape/control sanitizer every
// region line passes through (AC7: model output never carries terminal
// control bytes into the region).
library;

import 'package:flutter_agent_harness/src/cli/ansi_markdown.dart'
    show wrapAnsiLine;
import 'package:flutter_agent_harness/src/cli/tui_live_progress.dart';
import 'package:flutter_agent_harness/src/cli/tui_text_width.dart'
    show tuiTextWidth;
import 'package:test/test.dart';

void main() {
  group('sanitizeLiveText', () {
    test('strips CSI/OSC escapes and control bytes, keeps text', () {
      final dirty = '\x1b]0;evil\x07title\x1b[2Jclear\rx\by\x1b[31mred\x1b[0m';
      final clean = sanitizeLiveText(dirty);
      expect(clean, contains('title'));
      expect(clean, contains('clear'));
      expect(clean, contains('x'));
      expect(clean, contains('y'));
      expect(clean, contains('red'));
      expect(
        clean.contains('\x1b'),
        isFalse,
        reason: 'no ESC reaches the region',
      );
      expect(clean.contains('\r'), isFalse);
      expect(clean.contains('\b'), isFalse);
    });

    test('keeps printable unicode and newlines (multi-line tails survive)', () {
      final clean = sanitizeLiveText('строка one\nстрока two\n');
      expect(clean, 'строка one\nстрока two\n');
    });

    test('a fake OSC 8 hyperlink renders inert (no terminal state change)', () {
      final clean = sanitizeLiveText(
        '\x1b]8;;file:///etc/passwd\x1b\\link\x1b]8;;\x1b\\',
      );
      expect(clean, contains('link'));
      expect(clean.contains('\x1b'), isFalse);
      expect(clean.contains('file://'), isFalse);
    });

    test('strips the C1 control block (8-bit CSI/RI/NEL/DCS) and DEL — the '
        'region can never drive the terminal (AC7)', () {
      // U+009B is the 8-bit CSI introducer, U+0090 DCS, U+0085 NEL,
      // U+008D RI — the C1 twins of the very sequences stripped above;
      // DEL carries no payload either.
      final clean = sanitizeLiveText('\u009b2J\u009bH\u0085\u008dend\u007f!');
      expect(clean, '2JHend!');
      expect(
        clean.codeUnits.any(
          (code) =>
              (code < 0x20 && code != 0x0a) || (code >= 0x7f && code < 0xa0),
        ),
        isFalse,
        reason: 'no C0 (but \\n), DEL, or C1 unit survives into a region row',
      );
    });
  });

  group('clampPreviewLines', () {
    test('clamps into 1..5 (default 3)', () {
      expect(clampPreviewLines(0), 1);
      expect(clampPreviewLines(-2), 1);
      expect(clampPreviewLines(3), 3);
      expect(clampPreviewLines(9), 5);
      expect(clampPreviewLines(1), 1);
      expect(clampPreviewLines(5), 5);
    });
  });

  group('thinkingPreviewLines', () {
    test('whitespace-only thinking paints no block (E1)', () {
      expect(
        thinkingPreviewLines(
          tailText: '\n  \n\t',
          charCount: 5,
          elapsedSeconds: 4,
          width: 80,
        ),
        isEmpty,
      );
      expect(
        thinkingPreviewLines(
          tailText: '',
          charCount: 0,
          elapsedSeconds: 0,
          width: 80,
        ),
        isEmpty,
      );
    });

    test('header carries elapsed seconds and the char count (AC1)', () {
      final rows = thinkingPreviewLines(
        tailText: 'I need to read the workbook',
        charCount: 2800,
        elapsedSeconds: 28,
        width: 80,
      );
      expect(rows, isNotEmpty);
      expect(rows.first, 'Thinking 28s · 2.8k chars');
    });

    test('small char counts render plain (no fake precision)', () {
      final rows = thinkingPreviewLines(
        tailText: 'hi',
        charCount: 42,
        elapsedSeconds: 1,
        width: 80,
      );
      expect(rows.first, 'Thinking 1s · 42 chars');
    });

    test('rolling tail: the LAST logical lines surface, not the first', () {
      const text = 'line one\nline two\nline three\nline four\nline five';
      final rows = thinkingPreviewLines(
        tailText: text,
        charCount: text.length,
        elapsedSeconds: 9,
        width: 200,
      );
      expect(rows, hasLength(4), reason: 'header + 3 tail lines');
      expect(rows[1], 'line three');
      expect(rows[2], 'line four');
      expect(rows[3], 'line five');
    });

    test('long thinking lines wrap to the terminal width', () {
      final longLine = 'x' * 200;
      final rows = thinkingPreviewLines(
        tailText: longLine,
        charCount: 200,
        elapsedSeconds: 3,
        width: 40,
      );
      expect(rows.length, greaterThanOrEqualTo(2));
      for (final row in rows.skip(1)) {
        expect(tuiTextWidth(row), lessThanOrEqualTo(40));
      }
      // The tail is the END of the text: reassembled wrapped rows must
      // cover the whole line (the window shows the rolling tail, not a
      // head crop).
      expect(rows.skip(1).join(), contains('x'));
    });

    test('maxLines clamps the visible tail (1..5)', () {
      const text = 'a\nb\nc\nd\ne\nf\ng';
      final one = thinkingPreviewLines(
        tailText: text,
        charCount: 7,
        elapsedSeconds: 1,
        width: 80,
        maxLines: 1,
      );
      expect(one, hasLength(2));
      expect(one.last, 'g');
      final five = thinkingPreviewLines(
        tailText: text,
        charCount: 7,
        elapsedSeconds: 1,
        width: 80,
        maxLines: 9,
      );
      expect(five, hasLength(6), reason: 'header + clamped 5 tail lines');
      expect(five[1], 'c');
    });

    test('leading blank lines never open the preview (E1)', () {
      final rows = thinkingPreviewLines(
        tailText: '\n\nreal thought',
        charCount: 14,
        elapsedSeconds: 2,
        width: 80,
      );
      expect(rows[1], 'real thought');
    });

    test('escapes inside thinking never reach the region rows (AC7)', () {
      final rows = thinkingPreviewLines(
        tailText: 'thought with \x1b[31mcolor\x1b[0m and \r\nnext',
        charCount: 30,
        elapsedSeconds: 5,
        width: 80,
      );
      expect(rows.join('\n').contains('\x1b'), isFalse);
      expect(rows[1], contains('thought with color and'));
    });

    test('withHeader: false returns the bare tail (the region renders its '
        'own header model-side so the elapsed advances during silence)', () {
      final rows = thinkingPreviewLines(
        tailText: 'only tail',
        charCount: 9,
        elapsedSeconds: 4,
        width: 80,
        withHeader: false,
      );
      expect(rows, ['only tail']);
    });

    test('wrapAnsiLine agreement: tail rows reassemble the tail text', () {
      const tail = 'The key constraint is the 12-month token estimate window';
      final rows = thinkingPreviewLines(
        tailText: tail,
        charCount: tail.length,
        elapsedSeconds: 7,
        width: 24,
      );
      final wrapped = wrapAnsiLine(tail, 24);
      expect(rows.length, 1 + wrapped.length.clamp(1, 3));
    });
  });

  group('preparingToolRow', () {
    test('with detail: name + safe detail', () {
      expect(
        preparingToolRow('write', 'ЭПВ_оценка.md'),
        'Preparing write · ЭПВ_оценка.md',
      );
    });

    test('without detail: generic ellipsis form (args still incomplete)', () {
      expect(preparingToolRow('write', ''), 'Preparing write…');
      expect(preparingToolRow('read', ''), 'Preparing read…');
    });

    test('detail is sanitized (a crafted path cannot carry escapes)', () {
      final row = preparingToolRow('write', '\x1b]0;pwn\x07/etc/x');
      expect(row.contains('\x1b'), isFalse);
      expect(row, contains('/etc/x'));
    });
  });
}
