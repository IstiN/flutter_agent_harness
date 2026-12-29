import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';

/// Renders a [PreparedMarkdownDocument] that was already parsed inside the
/// background Dart runtime — zero Markdown parsing happens on the Flutter UI
/// thread (android_xcore principle).
class PreparedMarkdownView extends StatefulWidget {
  const PreparedMarkdownView({
    super.key,
    required this.document,
    required this.styleSheet,
    this.onTapLink,
  });

  final PreparedMarkdownDocument document;
  final MarkdownStyleSheet styleSheet;
  final void Function(String text, String? href, String title)? onTapLink;

  @override
  State<PreparedMarkdownView> createState() => _PreparedMarkdownViewState();
}

class _PreparedMarkdownViewState extends State<PreparedMarkdownView> {
  final _recognizers = <TapGestureRecognizer>[];
  PreparedMarkdownDocument? _cachedDoc;
  MarkdownStyleSheet? _cachedStyle;
  Widget? _cachedTree;

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_cachedTree != null &&
        identical(_cachedDoc, widget.document) &&
        _cachedStyle == widget.styleSheet) {
      return _cachedTree!;
    }
    _disposeRecognizers();
    final blocks = widget.document.blocks;
    if (blocks.isEmpty) {
      _cachedDoc = widget.document;
      _cachedStyle = widget.styleSheet;
      _cachedTree = const SizedBox.shrink();
      return _cachedTree!;
    }
    final gap = widget.styleSheet.blockSpacing ?? 8.0;
    final tree = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < blocks.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          _buildBlock(context, blocks[i]),
        ],
      ],
    );
    _cachedDoc = widget.document;
    _cachedStyle = widget.styleSheet;
    _cachedTree = tree;
    return tree;
  }

  Widget _buildBlock(BuildContext context, PreparedMarkdownBlock block) {
    final s = widget.styleSheet;
    final baseStyle = s.p ?? DefaultTextStyle.of(context).style;
    switch (block.kind) {
      case PreparedMarkdownBlockKind.paragraph:
        return Text.rich(_inlineSpan(block.inlines, baseStyle));
      case PreparedMarkdownBlockKind.heading:
        final headingStyle = switch (block.level ?? 1) {
          1 => s.h1,
          2 => s.h2,
          3 => s.h3,
          4 => s.h4,
          5 => s.h5,
          _ => s.h6,
        } ?? baseStyle.copyWith(fontWeight: FontWeight.bold);
        return Text.rich(_inlineSpan(block.inlines, headingStyle));
      case PreparedMarkdownBlockKind.codeBlock:
        final codeText = block.code ?? '';
        final lang = block.language;
        return Container(
          width: double.infinity,
          padding: s.codeblockPadding ?? const EdgeInsets.all(10),
          decoration: s.codeblockDecoration ??
              BoxDecoration(
                color: Colors.black.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
              ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (lang != null && lang.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    lang,
                    style: (s.code ?? baseStyle).copyWith(
                      fontSize: ((s.code?.fontSize ?? 12) - 1).clamp(9, 14),
                      color: (s.p?.color ?? baseStyle.color)?.withValues(alpha: 0.6),
                    ),
                  ),
                ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Text(
                  codeText,
                  style: s.code ??
                      baseStyle.copyWith(fontFamily: 'monospace'),
                ),
              ),
            ],
          ),
        );
      case PreparedMarkdownBlockKind.blockquote:
        return Container(
          width: double.infinity,
          padding: s.blockquotePadding ??
              const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: s.blockquoteDecoration ??
              BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: (baseStyle.color ?? Colors.grey).withValues(alpha: 0.4),
                    width: 3,
                  ),
                ),
              ),
          child: Text.rich(
            _inlineSpan(block.inlines, s.blockquote ?? baseStyle),
          ),
        );
      case PreparedMarkdownBlockKind.bulletList:
      case PreparedMarkdownBlockKind.orderedList:
        final ordered = block.kind == PreparedMarkdownBlockKind.orderedList;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < block.items.length; i++)
              Padding(
                padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: Text(
                        ordered ? '${i + 1}.' : '•',
                        style: s.listBullet ?? baseStyle,
                      ),
                    ),
                    Expanded(
                      child: Text.rich(
                        _inlineSpan(block.items[i], baseStyle),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      case PreparedMarkdownBlockKind.table:
        final cols = block.headers.length;
        if (cols == 0) return const SizedBox.shrink();
        final cellPad = s.tableCellsPadding ??
            const EdgeInsets.symmetric(horizontal: 8, vertical: 6);
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Table(
            defaultColumnWidth: const IntrinsicColumnWidth(),
            border: s.tableBorder ??
                TableBorder.all(
                  color: (baseStyle.color ?? Colors.grey).withValues(alpha: 0.25),
                ),
            children: [
              TableRow(
                decoration: s.tableHeadAlign == null ? null : const BoxDecoration(),
                children: [
                  for (final h in block.headers)
                    Padding(
                      padding: cellPad,
                      child: Text.rich(
                        _inlineSpan(
                          h,
                          s.tableHead ??
                              baseStyle.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                ],
              ),
              for (final row in block.rows)
                TableRow(
                  children: [
                    for (var c = 0; c < cols; c++)
                      Padding(
                        padding: cellPad,
                        child: Text.rich(
                          _inlineSpan(
                            c < row.length ? row[c] : const [],
                            s.tableBody ?? baseStyle,
                          ),
                        ),
                      ),
                  ],
                ),
            ],
          ),
        );
      case PreparedMarkdownBlockKind.thematicBreak:
        return Container(
          height: 1,
          decoration: s.horizontalRuleDecoration ??
              BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: (baseStyle.color ?? Colors.grey).withValues(alpha: 0.25),
                  ),
                ),
              ),
        );
    }
  }

  TextSpan _inlineSpan(
    List<PreparedMarkdownInline> inlines,
    TextStyle baseStyle,
  ) {
    final s = widget.styleSheet;
    return TextSpan(
      style: baseStyle,
      children: [
        for (final inline in inlines)
          switch (inline.kind) {
            PreparedMarkdownInlineKind.text => TextSpan(text: inline.text),
            PreparedMarkdownInlineKind.bold => TextSpan(
              text: inline.text,
              style: s.strong ?? const TextStyle(fontWeight: FontWeight.bold),
            ),
            PreparedMarkdownInlineKind.italic => TextSpan(
              text: inline.text,
              style: s.em ?? const TextStyle(fontStyle: FontStyle.italic),
            ),
            PreparedMarkdownInlineKind.boldItalic => TextSpan(
              text: inline.text,
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontStyle: FontStyle.italic,
              ),
            ),
            PreparedMarkdownInlineKind.strikethrough => TextSpan(
              text: inline.text,
              style: s.del ??
                  const TextStyle(decoration: TextDecoration.lineThrough),
            ),
            PreparedMarkdownInlineKind.code => TextSpan(
              text: inline.text,
              style: s.code ?? baseStyle.copyWith(fontFamily: 'monospace'),
            ),
            PreparedMarkdownInlineKind.link => TextSpan(
              text: inline.text,
              style: s.a ??
                  const TextStyle(
                    decoration: TextDecoration.underline,
                    color: Colors.blue,
                  ),
              recognizer: widget.onTapLink == null
                  ? null
                  : (_makeTap(
                      () => widget.onTapLink!(inline.text, inline.href, ''),
                    )),
            ),
          },
      ],
    );
  }

  TapGestureRecognizer _makeTap(VoidCallback onTap) {
    final r = TapGestureRecognizer()..onTap = onTap;
    _recognizers.add(r);
    return r;
  }
}
