// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeSpeech implements FaChatSpeech {
  _FakeSpeech(this._onSynthesize);

  final Future<Uint8List> Function(String text) _onSynthesize;

  @override
  Future<Uint8List> synthesize(String text) => _onSynthesize(text);
}

final class _FakeStreamingSpeech implements FaChatStreamingSpeech {
  _FakeStreamingSpeech(
    this._onChunks, {
    void Function(String text)? onSynthesize,
  }) : _onSynthesize = onSynthesize;

  final Stream<Uint8List> Function(String text) _onChunks;
  final void Function(String text)? _onSynthesize;

  @override
  Future<Uint8List> synthesize(String text) async {
    _onSynthesize?.call(text);
    return Uint8List.fromList([9]);
  }

  @override
  Stream<Uint8List> synthesizeChunks(String text) => _onChunks(text);
}

void main() {
  SandboxImageResolver images() => SandboxImageResolver(MemoryExecutionEnv());

  Widget wrap(Widget child, {FaUiTheme? uiTheme}) {
    return FaUiThemeProvider(
      data: uiTheme ?? const FaUiTheme(),
      child: MaterialApp(
        theme: buildFahTheme(),
        home: Scaffold(body: Center(child: child)),
      ),
    );
  }

  testWidgets('a short user bubble shrink-wraps and aligns to the right', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            key: const ValueKey('tight-user-row'),
            width: 600,
            child: ChatMessageTile(
              message: FaChatMessage(role: 'user', content: 'short'),
              images: images(),
            ),
          ),
        ),
      ),
    );
    final bubble = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.padding ==
              const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    );
    expect(bubble, findsOneWidget);
    expect(tester.getSize(bubble).width, lessThan(200));
    expect(
      tester.getTopRight(bubble).dx,
      tester.getTopRight(find.byKey(const ValueKey('tight-user-row'))).dx,
    );
  });

  testWidgets('outbound delivery states render subtly inside the user bubble', (
    tester,
  ) async {
    Future<void> pump(FaChatDeliveryStatus? status) => tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'user',
            content: 'сделал',
            deliveryStatus: status,
          ),
          images: images(),
        ),
      ),
    );

    await pump(null);
    expect(find.byType(Icon), findsNothing);

    await pump(FaChatDeliveryStatus.queued);
    final queued = find.byKey(const ValueKey('chatDelivery-queued'));
    expect(queued, findsOneWidget);
    expect(tester.widget<Icon>(queued).icon, Icons.schedule);
    expect(tester.widget<Icon>(queued).size, 12);

    await pump(FaChatDeliveryStatus.accepted);
    final accepted = find.byKey(const ValueKey('chatDelivery-accepted'));
    expect(accepted, findsOneWidget);
    expect(tester.widget<Icon>(accepted).icon, Icons.done_all);
    expect(tester.widget<Icon>(accepted).size, 14);
    final bubble = find.byWidgetPredicate(
      (widget) =>
          widget is Container &&
          widget.padding ==
              const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    );
    expect(find.ancestor(of: accepted, matching: bubble), findsOneWidget);
    expect(
      tester.getBottomRight(accepted).dx,
      lessThanOrEqualTo(tester.getBottomRight(bubble).dx),
    );
    expect(
      tester.getBottomRight(accepted).dy,
      lessThanOrEqualTo(tester.getBottomRight(bubble).dy),
    );
  });

  testWidgets('assistant bubble shows the avatarBuilder widget', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'assistant', content: 'hello'),
          images: images(),
          avatarBuilder: (context, role) =>
              role == 'assistant' ? const Text('AV') : null,
        ),
      ),
    );
    expect(find.text('AV'), findsOneWidget);
    expect(find.text('hello'), findsOneWidget);
  });

  testWidgets('no avatarBuilder renders the stock default avatar bubble', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'assistant', content: 'hello'),
          images: images(),
        ),
      ),
    );
    expect(find.text('hello'), findsOneWidget);
    // The stock avatar is the shared B3-square-accent Fa brand tile.
    expect(find.byType(FaAiAvatar), findsOneWidget);
  });

  testWidgets('a branded host avatar builder replaces the stock Fa glyph '
      '(gh-2391 addendum 9 item 1)', (tester) async {
    FaUiHost.brandAvatarBuilder = ({required size, dark}) =>
        const Text('HOST-MARK');
    addTearDown(() => FaUiHost.brandAvatarBuilder = null);
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'assistant', content: 'hello'),
          images: images(),
        ),
      ),
    );
    expect(find.text('HOST-MARK'), findsOneWidget);
    expect(find.byType(FaLogo), findsNothing);
  });

  testWidgets('surface tokens re-seat the bubble and keep the stock border', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'assistant', content: 'hello'),
          images: images(),
        ),
        uiTheme: const FaUiTheme(
          background: Color(0xFF0B0B0F),
          surface: Color(0xFF13131A),
        ),
      ),
    );
    final container = tester.widget<Container>(
      find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).color == const Color(0xFF13131A),
      ),
    );
    final decoration = container.decoration! as BoxDecoration;
    // The border follows the ambient divider color (== the stock border in
    // the Fa theme).
    expect(
      (decoration.border! as Border).top.color,
      buildFahTheme().dividerColor,
    );
  });

  /// A real 2×2 PNG (76 bytes) — Image.memory must decode for the golden
  /// surface; garbage bytes would throw on the test event loop.
  final Uint8List tinyPngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAE0lEQVR4nGPQvbIfiBga'
    'e34AEQAw3weL9bEH6gAAAABJRU5ErkJggg==',
  );

  testWidgets('user bubble renders an attachment thumbnail from the record '
      'bytes (issue #461)', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'user',
            content: 'what is this?',
            attachments: [(bytes: tinyPngBytes, path: 'uploads/swatch.png')],
          ),
          images: images(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Inline thumbnail above the caption — the bytes render, the agent
    // facing `[attached file: …]` line does not.
    final provider = tester.widget<Image>(find.byType(Image)).image;
    // The bubble thumbs downscale through ResizeImage(cacheWidth: …) over
    // the record's bytes.
    expect(provider, isA<ResizeImage>());
    expect((provider as ResizeImage).imageProvider, isA<MemoryImage>());
    expect((provider.imageProvider as MemoryImage).bytes, same(tinyPngBytes));
    expect(find.text('what is this?'), findsOneWidget);
    expect(find.textContaining('[attached file'), findsNothing);
  });

  testWidgets('image without bytes renders the unavailable placeholder; a '
      'non-image renders a file chip (issue #461 AC3/AC4)', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'user',
            content: 'two attachments',
            attachments: [
              (bytes: null, path: 'uploads/photo.png'),
              (bytes: null, path: 'uploads/report.pdf'),
            ],
          ),
          images: images(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('[image unavailable] · photo.png'), findsOneWidget);
    expect(find.byIcon(Icons.image_not_supported_outlined), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('10 thumbnails collapse behind a +2 tile that opens the '
      'viewer gallery (issue #461 E1)', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'user',
            content: 'a lot',
            attachments: [
              for (var i = 1; i <= 10; i++)
                (bytes: tinyPngBytes, path: 'uploads/pic$i.png'),
            ],
          ),
          images: images(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('+2 more'), findsOneWidget);
    expect(find.byType(Image), findsNWidgets(8));
    await tester.tap(find.text('+2 more'));
    await tester.pumpAndSettle();
    // The overflow tile opens the full gallery, starting past the cap.
    expect(find.byType(Dialog), findsOneWidget);
  });

  testWidgets('text-only user bubble renders no attachment row', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'user', content: 'plain text'),
          images: images(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsNothing);
  });

  testWidgets(
    'tool tile with codemie auth-expired marker shows the recovery card',
    (tester) async {
      String? recoveredProvider;
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content:
                  'CodeMie session expired — the endpoint redirected the '
                  'request to the SSO login portal. Re-authorize to refresh '
                  'the token. [[auth-expired:codemie]]',
              toolName: 'web_search',
              isError: true,
            ),
            images: images(),
            onAuthRecovery: (provider) => recoveredProvider = provider,
          ),
        ),
      );

      // The auth-expired badge.
      expect(find.text('Session expired'), findsOneWidget);

      // The provider name in the title.
      expect(find.text('Your codemie session has expired.'), findsOneWidget);

      // The Authorize button (triggers the callback with 'codemie').
      expect(find.widgetWithText(FilledButton, 'Authorize'), findsOneWidget);
      await tester.tap(find.text('Authorize'));
      expect(recoveredProvider, 'codemie');
    },
  );

  testWidgets(
    'auth-expired card strips the marker from the visible body text',
    (tester) async {
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content:
                  'CodeMie session expired — the endpoint redirected the '
                  'request to the SSO login portal. Re-authorize to refresh '
                  'the token. [[auth-expired:codemie]]',
              toolName: 'web_search',
              isError: true,
            ),
            images: images(),
          ),
        ),
      );

      // The marker itself must not appear in the body.
      expect(find.textContaining('[[auth-expired:codemie]]'), findsNothing);

      // The human-readable part is still shown.
      expect(find.textContaining('CodeMie session expired'), findsOneWidget);
    },
  );

  testWidgets(
    'auth-expired card never shows the CLI re-auth hint (issue #692 A)',
    (tester) async {
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content:
                  'CodeMie session expired — the endpoint answered the API '
                  'call with the SSO login page instead of the event stream '
                  '(the dead session cookie was silently redirected). '
                  'Re-authorize to refresh the session (CLI: /provider '
                  'codemie sso). [[auth-expired:codemie]]',
              toolName: 'error',
              isError: true,
            ),
            images: images(),
            onAuthRecovery: (_) {},
          ),
        ),
      );

      // The CLI-only guidance ("CLI: /provider codemie sso") is dead text
      // on an app host — the card must not render it.
      expect(find.textContaining('CLI:'), findsNothing);
      expect(find.textContaining('/provider'), findsNothing);

      // The host action line replaces it.
      expect(find.textContaining('Authorize'), findsWidgets);
      expect(find.textContaining('sign in again'), findsOneWidget);
    },
  );

  testWidgets(
    'auth-expired card without a recovery callback keeps the explanation '
    'but still drops the CLI hint',
    (tester) async {
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content:
                  'CodeMie session expired — re-authorize to refresh the '
                  'session (CLI: /provider codemie sso). '
                  '[[auth-expired:codemie]]',
              toolName: 'error',
              isError: true,
            ),
            images: images(),
          ),
        ),
      );

      expect(find.textContaining('CLI:'), findsNothing);
      expect(find.textContaining('CodeMie session expired'), findsOneWidget);
      // No callback wired: no action line.
      expect(find.textContaining('sign in again'), findsNothing);
    },
  );

  testWidgets(
    'plain tool error (no auth marker) renders as a normal tile, not a card',
    (tester) async {
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content: 'Something went wrong.',
              toolName: 'bash',
              isError: true,
            ),
            images: images(),
          ),
        ),
      );

      // No auth-expired badge should appear.
      expect(find.text('Session expired'), findsNothing);

      // The error text renders normally.
      expect(find.text('Something went wrong.'), findsOneWidget);

      // No Authorize button.
      expect(find.text('Authorize'), findsNothing);
    },
  );

  test('fahChatColorsOf maps the surface tokens onto the chat palette', () {
    const stock = FahColors.dark;
    final reseated = stock.withSurfaces(
      background: const Color(0xFF0B0B0F),
      surface: const Color(0xFF13131A),
    );
    expect(reseated.bg, const Color(0xFF0B0B0F));
    expect(reseated.panel, const Color(0xFF13131A));
    expect(reseated.panelAlt, const Color(0xFF13131A));
    // Untouched fields stay stock.
    expect(reseated.text, stock.text);
    expect(reseated.border, stock.border);
    // An all-null call is pixel-identical.
    final identicalCopy = stock.withSurfaces();
    expect(identicalCopy.bg, stock.bg);
    expect(identicalCopy.panel, stock.panel);
  });

  testWidgets('a non-permission tool whose body text happens to mention '
      '"X access required" stays on the normal collapsible tile', (
    tester,
  ) async {
    // Skill bodies (e.g. js-apps/SKILL.md) document the permission flows,
    // so a `read` result containing the string "Calendar access required"
    // used to be hijacked by the permission-card heuristic.
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'tool',
            content:
                '1. Open the app.\n'
                '2. When prompted "Calendar access required", grant.\n'
                '3. Continue.\n'
                '${List.generate(15, (i) => 'step detail $i').join('\n')}',
            toolName: 'read',
            isError: false,
          ),
          images: images(),
        ),
      ),
    );

    // The orange permission badge must NOT appear (the tool isn't a
    // permission-needing one).
    expect(find.text('Calendar access required'), findsNothing);

    // No permission action buttons.
    expect(find.text('Open Settings'), findsNothing);
    expect(find.text('Try again'), findsNothing);

    // The collapsible tile stays — 18 lines clamp to a 3-line preview
    // with the "+15 lines" hint (issue #458).
    expect(find.text('+15 lines'), findsOneWidget);
  });

  testWidgets(
    'a calendar_events result that is actually a permission denial still '
    'renders the orange permission card with action buttons',
    (tester) async {
      String? permission;
      String? action;
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content:
                  'Calendar access denied — open System Settings → Privacy → '
                  'Calendars to grant access, then try again.',
              toolName: 'calendar_events',
              isError: true,
            ),
            images: images(),
            onPermissionAction: (perm, act) {
              permission = perm;
              action = act;
            },
          ),
        ),
      );

      // The permission card surfaces with its orange badge + body.
      expect(find.text('Calendar access required'), findsOneWidget);
      expect(find.textContaining('System Settings'), findsOneWidget);

      // The "Open Settings" button routes the callback with permission +
      // the action it represents.
      expect(
        find.widgetWithText(FilledButton, 'Open Settings'),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Open Settings'));
      expect(permission, 'Calendar');
      expect(action, isNotNull);
    },
  );
  testWidgets('a 40-line tool result clamps to 3 lines with a "+37 lines" '
      'hint; height independent of output length (AC1)', (tester) async {
    Widget tile(int lines) => wrap(
      ChatMessageTile(
        message: FaChatMessage(
          role: 'tool',
          content: [
            for (var i = 1; i <= lines; i++) 'output line $i',
          ].join('\n'),
          toolName: 'bash',
        ),
        images: images(),
      ),
    );

    await tester.pumpWidget(tile(40));
    // First three lines only — cut on line boundaries.
    expect(
      find.text('output line 1\noutput line 2\noutput line 3'),
      findsOneWidget,
    );
    expect(find.text('output line 4'), findsNothing);
    expect(find.text('output line 39'), findsNothing);
    // The hint names the hidden remainder.
    expect(find.text('+37 lines'), findsOneWidget);

    final clampedHeight = tester.getSize(find.byType(ChatMessageTile)).height;
    await tester.pumpWidget(tile(400));
    expect(find.text('+397 lines'), findsOneWidget);
    // Same preview + same hint → identical collapsed height.
    expect(tester.getSize(find.byType(ChatMessageTile)).height, clampedHeight);
  });

  testWidgets('expand shows the full output, collapse returns to the clamp, '
      'and the state is per card (AC2)', (tester) async {
    String output(int lines) =>
        [for (var i = 1; i <= lines; i++) 'output line $i'].join('\n');
    ChatMessageTile tile() => ChatMessageTile(
      // 8 lines: clamped, yet two expanded cards still fit the test
      // viewport — this test is about per-card state, not the cap.
      message: FaChatMessage(
        role: 'tool',
        content: output(8),
        toolName: 'bash',
      ),
      images: images(),
    );
    await tester.pumpWidget(wrap(Column(children: [tile(), tile()])));
    expect(find.text('+5 lines'), findsNWidgets(2));

    // Expand only the first card.
    await tester.tap(find.text('+5 lines').first);
    await tester.pump();
    expect(find.textContaining('output line 8'), findsOneWidget);
    expect(find.text('Show less'), findsOneWidget);
    // The second card is still clamped — state is per instance.
    expect(find.text('+5 lines'), findsOneWidget);

    // Collapse back.
    await tester.tap(find.text('Show less'));
    await tester.pump();
    expect(find.textContaining('output line 8'), findsNothing);
    expect(find.text('+5 lines'), findsNWidgets(2));
  });

  testWidgets('a 250-line expanded result scrolls instead of growing '
      'without bound (AC2 hard max)', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'tool',
            content: [
              for (var i = 1; i <= 250; i++) 'output line $i',
            ].join('\n'),
            toolName: 'bash',
          ),
          images: images(),
        ),
      ),
    );
    await tester.tap(find.text('+247 lines'));
    await tester.pump();
    // The full body is in the tree; the card scrolls past the line cap.
    expect(find.textContaining('output line 250'), findsOneWidget);
    expect(find.byType(Scrollable), findsOneWidget);
  });

  testWidgets('a failed tool call starts expanded at the error cap; the '
      'same body on a success stays clamped (AC3)', (tester) async {
    Widget tile({required bool isError}) => wrap(
      ChatMessageTile(
        message: FaChatMessage(
          role: 'tool',
          content: [for (var i = 1; i <= 40; i++) 'output line $i'].join('\n'),
          toolName: 'bash',
          isError: isError,
        ),
        images: images(),
      ),
    );

    await tester.pumpWidget(tile(isError: false));
    expect(find.textContaining('output line 10'), findsNothing);
    expect(find.text('+37 lines'), findsOneWidget);

    await tester.pumpWidget(tile(isError: true));
    // Expanded by default — no clamp hint, Show less offered instead.
    expect(find.textContaining('output line 10'), findsOneWidget);
    expect(find.text('+37 lines'), findsNothing);
    expect(find.text('Show less'), findsOneWidget);
  });

  testWidgets('empty tool output renders the "(no output)" stub, no clamp '
      'UI', (tester) async {
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(role: 'tool', content: '', toolName: 'edit'),
          images: images(),
        ),
      ),
    );
    expect(find.text('(no output)'), findsOneWidget);
    expect(find.text('Show more'), findsNothing);
  });

  testWidgets('a single very long line offers the toggle and never '
      'overflows the card (E1)', (tester) async {
    await tester.pumpWidget(
      wrap(
        SizedBox(
          width: 360,
          child: ChatMessageTile(
            message: FaChatMessage(
              role: 'tool',
              content: 'x' * 2000,
              toolName: 'bash',
            ),
            images: images(),
          ),
        ),
      ),
    );
    // maxLines clamps the wrapped line (no overflow exception) and the
    // toggle still offers the full text.
    expect(find.text('Show more'), findsOneWidget);
    await tester.tap(find.text('Show more'));
    await tester.pump();
    expect(find.text('x' * 2000), findsOneWidget);
  });

  group('role dispatch + per-theme surfaces (issue #1848 decomposition)', () {
    Widget themedWrap(Widget child, {bool light = false}) {
      return FaUiThemeProvider(
        data: const FaUiTheme(),
        child: MaterialApp(
          theme: light ? buildFahThemeLight() : buildFahTheme(),
          home: Scaffold(body: Center(child: child)),
        ),
      );
    }

    ChatMessageTile tile(
      FaChatMessage message, {
      FaDynamicWidgetTileBuilder? dynamicWidgetTileBuilder,
      bool compact = false,
    }) => ChatMessageTile(
      message: message,
      images: images(),
      dynamicWidgetTileBuilder: dynamicWidgetTileBuilder,
      compact: compact,
    );

    testWidgets('light theme renders the assistant shadow-card look and the '
        'light tool surface', (tester) async {
      await tester.pumpWidget(
        themedWrap(
          tile(FaChatMessage(role: 'assistant', content: 'light hi')),
          light: true,
        ),
      );
      expect(find.text('light hi'), findsOneWidget);
      expect(find.byType(FaAiAvatar), findsOneWidget);

      await tester.pumpWidget(
        themedWrap(
          tile(
            FaChatMessage(role: 'tool', content: 'ok out', toolName: 'bash'),
          ),
          light: true,
        ),
      );
      expect(find.textContaining('ok out'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
    });

    testWidgets('an empty assistant message renders as nothing', (
      tester,
    ) async {
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'assistant', content: ''))),
      );
      expect(find.byType(MarkdownBody), findsNothing);
      expect(find.byType(FaAiAvatar), findsNothing);
    });

    testWidgets('whitespace-only user and nameless tool rows render nothing', (
      tester,
    ) async {
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'user', content: ' \n  '))),
      );
      expect(find.byType(MarkdownBody), findsNothing);
      expect(tester.getSize(find.byType(ChatMessageTile)), Size.zero);

      await tester.pumpWidget(
        themedWrap(
          tile(FaChatMessage(role: 'tool', content: ' \n', toolName: ' ')),
        ),
      );
      expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
      expect(find.byIcon(Icons.copy_rounded), findsNothing);
      expect(tester.getSize(find.byType(ChatMessageTile)), Size.zero);
    });

    testWidgets('hover copy action sits BELOW the bubble, not overlaying it', (
      tester,
    ) async {
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'assistant', content: 'hello'))),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(() => mouse.removePointer());
      await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
      await tester.pump();
      expect(
        find.ancestor(
          of: find.byIcon(Icons.copy_rounded),
          matching: find.byType(Positioned),
        ),
        findsNothing,
      );
      final copy = find.byIcon(Icons.copy_rounded);
      final bubble = find.byType(MarkdownBody);
      expect(
        tester.getTopLeft(copy).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(bubble).dy),
      );
    });

    testWidgets('hover shows a speak action that narrates the plain message', (
      tester,
    ) async {
      final synthesized = <String>[];
      Uint8List? played;
      FaChatHost.speech = _FakeSpeech((text) async {
        synthesized.add(text);
        return Uint8List.fromList([1, 2, 3]);
      });
      FaChatHost.speechPlayer = (bytes, {owner}) async => played = bytes;
      addTearDown(() {
        FaChatHost.speech = null;
        FaChatHost.speechPlayer = null;
        FaSpeechPlayback.activeOwner.value = null;
      });
      await tester.pumpWidget(
        themedWrap(
          tile(
            FaChatMessage(
              role: 'assistant',
              content: '## Title\n\n**hello** [world](https://x)',
            ),
          ),
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(() => mouse.removePointer());
      await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
      await tester.pump();
      final speak = find.byKey(const ValueKey('chatSpeakMessage'));
      expect(speak, findsOneWidget);
      await tester.tap(speak);
      await tester.pumpAndSettle();
      expect(synthesized, ['Title hello world']);
      expect(played, [1, 2, 3]);
    });

    testWidgets('a streaming speech backend plays the chunk stream', (
      tester,
    ) async {
      final streamed = <Uint8List>[];
      var synthesizedWhole = 0;
      FaChatHost.speech = _FakeStreamingSpeech((text) async* {
        yield Uint8List.fromList([1, 2]);
        yield Uint8List.fromList([3]);
      }, onSynthesize: (_) => synthesizedWhole++);
      FaChatHost.speechStreamPlayer = (chunks, {owner}) async {
        await for (final chunk in chunks) {
          streamed.add(chunk);
        }
      };
      addTearDown(() {
        FaChatHost.speech = null;
        FaChatHost.speechStreamPlayer = null;
        FaSpeechPlayback.activeOwner.value = null;
      });
      await tester.pumpWidget(
        themedWrap(
          tile(FaChatMessage(role: 'assistant', content: 'длинное сообщение')),
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(() => mouse.removePointer());
      await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chatSpeakMessage')));
      await tester.pumpAndSettle();
      expect(synthesizedWhole, 0);
      expect(streamed, [
        [1, 2],
        [3],
      ]);
    });

    testWidgets('hovering reveals actions without reflowing the transcript', (
      tester,
    ) async {
      FaChatHost.speech = _FakeSpeech((text) async => Uint8List.fromList([1]));
      addTearDown(() => FaChatHost.speech = null);
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'assistant', content: 'hello'))),
      );
      final beforeTile = tester.getSize(find.byType(ChatMessageTile));
      final beforeBubble = tester.getRect(find.byType(MarkdownBody));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(() => mouse.removePointer());
      await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
      await tester.pump();
      expect(find.byKey(const ValueKey('chatSpeakMessage')), findsOneWidget);
      expect(find.byIcon(Icons.copy_rounded), findsOneWidget);
      // The action strip is pre-reserved: hover reveals icons without
      // changing the transcript height or shifting the bubble.
      expect(
        tester.getSize(find.byType(ChatMessageTile)).height,
        beforeTile.height,
      );
      expect(tester.getRect(find.byType(MarkdownBody)), beforeBubble);
    });

    testWidgets('speak shows generation progress, then toggles to pause/stop', (
      tester,
    ) async {
      final completer = Completer<Uint8List>();
      var stopped = 0;
      FaChatHost.speech = _FakeSpeech((_) => completer.future);
      FaChatHost.speechPlayer = (bytes, {owner}) async {};
      FaChatHost.speechStopper = () async => stopped++;
      addTearDown(() {
        FaChatHost.speech = null;
        FaChatHost.speechPlayer = null;
        FaChatHost.speechStopper = null;
        FaSpeechPlayback.activeOwner.value = null;
      });
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'assistant', content: 'hello'))),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(() => mouse.removePointer());
      await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('chatSpeakMessage')));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsWidgets);

      // Moving the pointer away keeps the progress row visible while busy.
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(find.byKey(const ValueKey('chatSpeakMessage')), findsOneWidget);

      completer.complete(Uint8List.fromList([1, 2, 3]));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      expect(find.byIcon(Icons.volume_up_outlined), findsNothing);

      await tester.tap(find.byKey(const ValueKey('chatSpeakMessage')));
      await tester.pumpAndSettle();
      expect(stopped, 1);
      expect(FaSpeechPlayback.activeOwner.value, isNull);
      expect(find.byIcon(Icons.pause_rounded), findsNothing);
    });

    testWidgets('whitespace output of a named tool keeps its honest stub', (
      tester,
    ) async {
      await tester.pumpWidget(
        themedWrap(
          tile(FaChatMessage(role: 'tool', content: ' \n', toolName: 'bash')),
        ),
      );
      expect(find.text('(no output)'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);
      expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget);
    });

    testWidgets('a thinking message renders the reasoning row, not a '
        'bubble', (tester) async {
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'thinking', content: 'step one'))),
      );
      expect(find.textContaining('step one'), findsOneWidget);
      expect(find.byType(MarkdownBody), findsNothing);
    });

    testWidgets('a widget-role message renders the host tile when a builder '
        'is wired, the system shell row when not', (tester) async {
      await tester.pumpWidget(
        themedWrap(
          tile(
            FaChatMessage(role: 'widget', content: 'live chip'),
            dynamicWidgetTileBuilder: (context, message) =>
                const Text('HOST TILE'),
          ),
        ),
      );
      expect(find.text('HOST TILE'), findsOneWidget);
      // The stock system tile did NOT render.
      expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);

      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'widget', content: 'echo'))),
      );
      // Builder missing → the stock system tile: no tool header, the `$`
      // echo line instead.
      expect(find.text('HOST TILE'), findsNothing);
      expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
      expect(find.textContaining('echo', findRichText: true), findsOneWidget);
    });

    testWidgets('compact mode right-aligns user bubbles and bottom-pads the '
        'rest', (tester) async {
      Future<void> expectCompactAlignment(String role) async {
        await tester.pumpWidget(
          themedWrap(
            tile(FaChatMessage(role: role, content: 'body'), compact: true),
          ),
        );
        final align = find.byType(Align);
        if (role == 'user') {
          expect(align, findsOneWidget);
          expect(tester.widget<Align>(align).alignment, Alignment.centerRight);
        } else {
          expect(align, findsNothing);
        }
      }

      await expectCompactAlignment('user');
      await expectCompactAlignment('assistant');
      await expectCompactAlignment('tool');
    });

    testWidgets('a system row with no content renders an empty row', (
      tester,
    ) async {
      await tester.pumpWidget(
        themedWrap(tile(FaChatMessage(role: 'system', content: ''))),
      );
      expect(find.byType(MarkdownBody), findsNothing);
      expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
    });

    testWidgets('the bubble body renders one notch below the theme body role '
        '(owner call: the fa2 15-16pt body reads giant in a transcript)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(500, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // The fa2 glass theme ships bodyMedium at 15pt — the transcript
      // steps it down to 14.
      await tester.pumpWidget(
        FaUiThemeProvider(
          data: const FaUiTheme(),
          child: MaterialApp(
            theme: buildFaTheme(
              direction: FaVisualDirection.glass,
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: Center(
                child: ChatMessageTile(
                  message: FaChatMessage(role: 'assistant', content: 'hello'),
                  images: images(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        tester
            .widget<MarkdownBody>(find.byType(MarkdownBody))
            .styleSheet!
            .p!
            .fontSize!,
        14,
      );
    });

    testWidgets('the legacy 14pt markdown baseline steps down to 13 too', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(500, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(role: 'assistant', content: 'hello'),
            images: images(),
          ),
        ),
      );
      expect(
        tester
            .widget<MarkdownBody>(find.byType(MarkdownBody))
            .styleSheet!
            .p!
            .fontSize!,
        13,
      );
    });

    testWidgets('an explicit messageFontSize (the chat text-size setting) '
        'overrides the notch-down default', (tester) async {
      tester.view.physicalSize = const Size(500, 400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrap(
          ChatMessageTile(
            message: FaChatMessage(role: 'assistant', content: 'hello'),
            images: images(),
            messageFontSize: 16,
          ),
        ),
      );
      expect(
        tester
            .widget<MarkdownBody>(find.byType(MarkdownBody))
            .styleSheet!
            .p!
            .fontSize!,
        16,
      );
    });
  });
  testWidgets('media asset in a message gets a download icon next to copy', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeBinaryFile(
      'generated/car.png',
      Uint8List.fromList([1, 2, 3, 4]),
    );
    String? savedName;
    List<int>? savedBytes;
    FaChatHost.mediaDownloader = (name, bytes) async {
      savedName = name;
      savedBytes = bytes;
      return true;
    };
    addTearDown(() => FaChatHost.mediaDownloader = null);
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'assistant',
            content: 'Готово\n\n![car](generated/car.png)',
          ),
          images: SandboxImageResolver(env),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(() => mouse.removePointer());
    await mouse.moveTo(tester.getCenter(find.byType(ChatMessageTile)));
    await tester.pump();
    expect(find.byKey(const ValueKey('chatDownloadMedia')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('chatDownloadMedia')));
    await tester.pumpAndSettle();
    expect(savedName, 'car.png');
    expect(savedBytes, [1, 2, 3, 4]);
  });

  testWidgets('a task_status tile renders a subagent jump chip that opens '
      'the subagent chat', (tester) async {
    final opened = <String>[];
    FaChatHost.subagentOpener = (context, id) async => opened.add(id);
    addTearDown(() => FaChatHost.subagentOpener = null);
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'tool',
            toolName: 'task_status',
            content: 'id: mini-hi\ntype: task\nstatus: completed',
          ),
          images: images(),
        ),
      ),
    );
    final chip = find.byKey(const ValueKey('chatOpenSubagent-mini-hi'));
    expect(chip, findsOneWidget);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(opened, ['mini-hi']);
  });

  testWidgets('a task batch tile chips every named subagent', (tester) async {
    FaChatHost.subagentOpener = (context, id) async {};
    addTearDown(() => FaChatHost.subagentOpener = null);
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'tool',
            toolName: 'task',
            content:
                '1 subagent finished in 0.0s — 1 failed.\n\n'
                '## ping-test (task) — failed\n'
                'error: boom\n'
                '[Full output: agent://ping-test]\n\n'
                '## mini-hi (task) — completed\n'
                '[explicit reply]\nok\n[explicit reply end]\n'
                '[Full output: agent://mini-hi]',
          ),
          images: images(),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('chatOpenSubagent-ping-test')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('chatOpenSubagent-mini-hi')),
      findsOneWidget,
    );
  });

  testWidgets('without a subagentOpener the task tile shows no chips', (
    tester,
  ) async {
    FaChatHost.subagentOpener = null;
    await tester.pumpWidget(
      wrap(
        ChatMessageTile(
          message: FaChatMessage(
            role: 'tool',
            toolName: 'task_status',
            content: 'id: mini-hi\nstatus: completed',
          ),
          images: images(),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('chatOpenSubagent-mini-hi')),
      findsNothing,
    );
  });
}
