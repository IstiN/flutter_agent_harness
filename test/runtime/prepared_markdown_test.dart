import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('PreparedMarkdown (background runtime AST)', () {
    test('parses headings, paragraphs, code blocks, lists, blockquotes, tables and inlines', () {
      const source = '''
# Title

Hello **bold**, *italic*, ***both***, `code`, ~~old~~, and [link](https://aiin.by).

> Quoted **text**

- first
- second

1. one
2. two

```dart
void main() {}
```

| Key | Value |
| --- | --- |
| a | **1** |

---
''';
      final doc = parsePreparedMarkdown(source);
      expect(doc.hasImages, isFalse);
      final kinds = doc.blocks.map((b) => b.kind).toList();
      expect(kinds, [
        PreparedMarkdownBlockKind.heading,
        PreparedMarkdownBlockKind.paragraph,
        PreparedMarkdownBlockKind.blockquote,
        PreparedMarkdownBlockKind.bulletList,
        PreparedMarkdownBlockKind.orderedList,
        PreparedMarkdownBlockKind.codeBlock,
        PreparedMarkdownBlockKind.table,
        PreparedMarkdownBlockKind.thematicBreak,
      ]);

      expect(doc.blocks[0].level, 1);
      expect(doc.blocks[5].language, 'dart');
      expect(doc.blocks[5].code, 'void main() {}');
      expect(doc.blocks[6].headers.length, 2);
      expect(doc.blocks[6].rows.length, 1);

      // Structured-cloneable map round-trip.
      final roundTrip = PreparedMarkdownDocument.fromMap(doc.toMap());
      expect(roundTrip.blocks.length, doc.blocks.length);
      expect(roundTrip.blocks[5].code, 'void main() {}');
      expect(
        roundTrip.blocks[1].inlines.any(
          (s) => s.kind == PreparedMarkdownInlineKind.link && s.href == 'https://aiin.by',
        ),
        isTrue,
      );
    });

    test('IncrementalMarkdownParser caches completed blocks during streaming', () {
      final parser = IncrementalMarkdownParser();
      final p1 = parser.parse('# Header\n\nFirst paragraph.\n\nSecond');
      expect(p1.blocks.length, 3);
      expect(parser.fullParses, 1);
      expect(parser.incrementalHits, 0);

      final p2 = parser.parse('# Header\n\nFirst paragraph.\n\nSecond streaming');
      expect(p2.blocks.length, 3);
      expect(parser.incrementalHits, 1);
      expect(parser.fullParses, 1);

      final p3 = parser.parse('# Header\n\nFirst paragraph.\n\nSecond streaming\n\nThird');
      expect(p3.blocks.length, 4);
      expect(parser.incrementalHits, 2);
    });

    test('flags markdown image syntax so UI can keep sandbox image previews', () {
      final doc = parsePreparedMarkdown('See ![chart](generated/chart.png)');
      expect(doc.hasImages, isTrue);
    });

    test('AgentViewProjector attaches PreparedMarkdownDocument to assistant & user rows', () {
      final projector = AgentViewProjector(sessionId: 's1');
      projector.loadMessages([
        UserMessage.text('Explain **xcore**'),
        AssistantMessage(
          content: const [TextContent(text: '## Idea\n\nPrepare off UI thread.')],
          api: 'openai-completions',
          provider: 'test',
          model: 'test',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.now(),
        ),
      ]);
      final view = projector.build();
      expect(view.items.length, 2);
      expect(view.items[0].markdown, isNotNull);
      expect(view.items[1].markdown, isNotNull);
      expect(view.items[1].markdown!.blocks.first.kind, PreparedMarkdownBlockKind.heading);
    });
  });
}
