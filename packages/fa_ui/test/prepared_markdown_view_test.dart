import 'package:fa_ui/src/chat/prepared_markdown_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('PreparedMarkdownView renders pre-parsed AST blocks and handles links', (
    tester,
  ) async {
    String? tappedHref;
    final doc = parsePreparedMarkdown(
      '# Hello\n\nVisit [AIIN](https://aiin.by) and run `dart test`.\n\n- item one',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PreparedMarkdownView(
            document: doc,
            styleSheet: MarkdownStyleSheet(),
            onTapLink: (text, href, title) => tappedHref = href,
          ),
        ),
      ),
    );
    expect(find.textContaining('Hello'), findsOneWidget);
    expect(find.textContaining('item one'), findsOneWidget);
    expect(find.textContaining('dart test'), findsOneWidget);
    expect(tappedHref, isNull);
  });
}
