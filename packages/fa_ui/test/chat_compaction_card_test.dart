// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — fa_ui compaction tile widget tests:
///
/// - **WT-1 (AC1)**: the real owner-record shape (records 2–141 ·
///   139k → 864 tokens) renders ONE collapsed system card — never a user
///   bubble; the summary only appears when expanded.
/// - **WT-2 (AC2)**: the legacy fixture (pre-#2394 in-place checkpoint,
///   tokens unknown) still renders a card, and an `[expand N-M]` marker
///   message never renders as user-typed text.
/// - **E1**: two checkpoints render two independent cards.
/// - **E2**: an expand control without a resolver degrades to an explicit
///   unavailable note (never a dead button, never a crash).
library;

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

Widget wrap(Widget child) {
  return FaUiThemeProvider(
    data: const FaUiTheme(),
    child: MaterialApp(
      theme: buildFahTheme(),
      home: Scaffold(body: Center(child: child)),
    ),
  );
}

SandboxImageResolver images() => SandboxImageResolver(MemoryExecutionEnv());

void main() {
  group('WT-1 — the collapsed compaction card (AC1)', () {
    // The owner record shape (AIIN /agent/, 2026-11-30): checkpoint over
    // records 2–141, 139k → 864 tokens, hand-over summary text.
    final card = FaChatMessage(
      role: 'compaction',
      content:
          '[2-141:ckpt·139k→864tok·covers:2,7-8,…]\n'
          '## Open User Requests\n- fix the login crash\n'
          '## Hand-over\nFixed via token check.',
      data: const FaChatCompactionCard(
        fromSeq: 2,
        toSeq: 141,
        coveredTokens: 139000,
        textTokens: 864,
        summary:
            '## Open User Requests\n- fix the login crash\n'
            '## Hand-over\nFixed via token check.',
      ),
    );

    testWidgets('renders one collapsed card, never a user bubble', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: ChatMessageTile(message: card, images: images()),
          ),
        ),
      );
      // The card is there with its title and stats subtitle.
      expect(find.text('Compaction / Summarization'), findsOneWidget);
      expect(find.text('records 2–141 · 139k → 864 tokens'), findsOneWidget);
      // The raw marker/summary text is NOT visible while collapsed —
      // neither as a bubble nor anywhere else.
      expect(find.textContaining('ckpt·'), findsNothing);
      expect(find.textContaining('Open User Requests'), findsNothing);
    });

    testWidgets('expands to the summary text on tap, collapses back', (
      tester,
    ) async {
      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: ChatMessageTile(message: card, images: images()),
          ),
        ),
      );
      expect(find.textContaining('Open User Requests'), findsNothing);
      await tester.tap(find.text('Compaction / Summarization'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Fixed via token check'), findsOneWidget);
      await tester.tap(find.text('Compaction / Summarization'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Fixed via token check'), findsNothing);
    });
  });

  group('WT-2 — legacy fixtures never render as user messages (AC2)', () {
    testWidgets('a pre-#2394 in-place checkpoint (tokens unknown) renders '
        'the card with a count subtitle', (tester) async {
      final legacy = FaChatMessage(
        role: 'compaction',
        content: '[2-6:ckpt·38k→40tok·covers:3,5]\narc summary',
        data: const FaChatCompactionCard(
          fromSeq: 2,
          toSeq: 6,
          summary: 'arc summary',
        ),
      );
      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: ChatMessageTile(message: legacy, images: images()),
          ),
        ),
      );
      expect(find.text('Compaction / Summarization'), findsOneWidget);
      expect(find.text('records 2–6'), findsOneWidget);
      expect(find.textContaining('arc summary'), findsNothing);
    });

    testWidgets('an [expand N-M] marker message never renders as typed '
        'user text', (tester) async {
      final pointer = FaChatMessage(
        role: 'compactionExpand',
        content: '[expand 2-141]',
        data: const FaChatExpandControl(fromSeq: 2, toSeq: 141),
      );
      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: ChatMessageTile(message: pointer, images: images()),
          ),
        ),
      );
      // The literal text is nowhere on screen; a control row is.
      expect(find.textContaining('[expand 2-141]'), findsNothing);
      expect(find.byKey(const ValueKey('faChatExpandControl')), findsOneWidget);
    });
  });

  group('E1 — two checkpoints, two cards', () {
    testWidgets('each card expands independently', (tester) async {
      final cards = [
        FaChatMessage(
          role: 'compaction',
          content: '[2-20:ckpt]',
          data: const FaChatCompactionCard(
            fromSeq: 2,
            toSeq: 20,
            summary: 'arc one',
          ),
        ),
        FaChatMessage(
          role: 'compaction',
          content: '[25-40:ckpt]',
          data: const FaChatCompactionCard(
            fromSeq: 25,
            toSeq: 40,
            summary: 'arc two',
          ),
        ),
      ];
      await tester.pumpWidget(
        wrap(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final c in cards)
                ChatMessageTile(message: c, images: images()),
            ],
          ),
        ),
      );
      expect(find.text('Compaction / Summarization'), findsNWidgets(2));
      await tester.tap(find.text('Compaction / Summarization').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('arc one'), findsOneWidget);
      expect(find.textContaining('arc two'), findsNothing);
    });
  });

  group('E2 — expand control without a resolver', () {
    testWidgets('shows an explicit unavailable note instead of a dead '
        'button', (tester) async {
      await tester.pumpWidget(
        wrap(
          SingleChildScrollView(
            child: ChatMessageTile(
              message: FaChatMessage(
                role: 'compactionExpand',
                content: '[expand 2-141]',
                data: const FaChatExpandControl(fromSeq: 2, toSeq: 141),
              ),
              images: images(),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('faChatExpandControl')));
      await tester.pumpAndSettle();
      expect(
        find.text('Earlier messages are not available here'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
