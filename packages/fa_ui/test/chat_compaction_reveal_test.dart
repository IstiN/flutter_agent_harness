// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — the browsable-history reveal (AC3) and the compaction
/// status label (AC4):
///
/// - **WT-3**: tapping an expand control resolves the hidden range
///   through the service's `expandCompactionRange` resolver, inserts the
///   revealed rows ABOVE the control, flips the control to its revealed
///   state — and the viewport does not shift (the reversed list keeps
///   the anchored rows at their offsets). A null/empty result shows the
///   explicit unavailable note (E2).
/// - **AC4**: `isCompacting` shows the explicit `Compacting history…`
///   label on the run-status row and drops it the frame the flag falls.
library;

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

class _RevealService extends FakeChatService {
  final List<FaChatMessage> rows = [];

  @override
  List<FaChatMessage> get messages => rows;

  void notify() => notifyListeners();
}

FaChatMessage _user(String text) => FaChatMessage(role: 'user', content: text);

FaChatMessage _control({int from = 2, int to = 4}) => FaChatMessage(
  role: 'compactionExpand',
  content: '[expand $from-$to]',
  data: FaChatExpandControl(
    fromSeq: from,
    toSeq: to,
    recordIds: ['r$from', 'r$to'],
  ),
);

Future<void> _pump(WidgetTester tester, _RevealService service) async {
  tester.view.physicalSize = const Size(600, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: service)));
  await tester.pump(const Duration(milliseconds: 100));
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
}

void main() {
  testWidgets('WT-3: tapping the control reveals the range in place and '
      'keeps the viewport', (tester) async {
    final service = _RevealService();
    service.rows.addAll([_user('newest question'), _control()]);
    service.expandCompactionRange = (control) async {
      // The host resolves the range and inserts the rows ABOVE the
      // control (older side of the transcript).
      final at = service.rows.indexOf(
        service.rows.firstWhere((m) => m.role == 'compactionExpand'),
      );
      final revealed = [
        FaChatMessage(role: 'user', content: 'old question one'),
        FaChatMessage(role: 'user', content: 'old question two'),
      ];
      service.rows.insertAll(at, revealed);
      // The host flips the control's payload (data-driven revealed
      // state): the row's identity shifts with the insert, so tile-local
      // state alone would reset.
      final controlRow = service.rows[at + revealed.length];
      service.rows[at + revealed.length] = FaChatMessage(
        role: controlRow.role,
        content: controlRow.content,
        data: (controlRow.data as FaChatExpandControl).withRevealed(),
      );
      service.notify();
      return revealed;
    };
    await _pump(tester, service);

    expect(find.text('newest question'), findsOneWidget);
    expect(find.text('old question one'), findsNothing);

    final offsetBefore = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .pixels;

    await tester.tap(find.byKey(const ValueKey('faChatExpandControl')));
    await tester.pumpAndSettle();

    // The revealed rows are in the transcript, ABOVE the control.
    expect(find.text('old question one'), findsOneWidget);
    expect(find.text('old question two'), findsOneWidget);
    // The control flipped to its revealed state.
    expect(find.text('Earlier messages shown'), findsOneWidget);
    // AC3: the viewport did not shift — the anchored (newest) row keeps
    // its offset when rows insert on the older side.
    final offsetAfter = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position
        .pixels;
    expect(offsetAfter, offsetBefore);
  });

  testWidgets('WT-3/E2: a null resolver result degrades to the explicit '
      'unavailable note', (tester) async {
    final service = _RevealService();
    service.rows.addAll([_user('newest question'), _control()]);
    service.expandCompactionRange = (control) async => null;
    await _pump(tester, service);

    await tester.tap(find.byKey(const ValueKey('faChatExpandControl')));
    await tester.pumpAndSettle();

    expect(
      find.text('Earlier messages are not available here'),
      findsOneWidget,
    );
    expect(find.text('old question one'), findsNothing);
  });

  testWidgets('AC4: isCompacting shows the explicit status label and drops '
      'it when the flag falls', (tester) async {
    final service = _RevealService();
    service.rows.add(_user('newest question'));
    await _pump(tester, service);

    // Idle: no status row at all.
    expect(find.text('Compacting history...'), findsNothing);

    service.compacting = true;
    service.notify();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('Compacting history...'), findsOneWidget);

    service.compacting = false;
    service.notify();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('Compacting history...'), findsNothing);
  });
}
