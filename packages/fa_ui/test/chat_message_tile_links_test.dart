// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// The platform test seam already comes with url_launcher; keep gh-2544
// dependency-free rather than adding a direct package entry just for tests.
// ignore_for_file: depend_on_referenced_packages

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

final class _RecordingUrlLauncher extends UrlLauncherPlatform {
  bool result = true;
  Object? error;
  final launches = <(String url, PreferredLaunchMode mode)>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launches.add((url, options.mode));
    final launchError = error;
    if (launchError != null) throw launchError;
    return result;
  }
}

void main() {
  late UrlLauncherPlatform previousLauncher;
  late _RecordingUrlLauncher launcher;

  setUp(() {
    previousLauncher = UrlLauncherPlatform.instance;
    launcher = _RecordingUrlLauncher();
    UrlLauncherPlatform.instance = launcher;
  });

  tearDown(() => UrlLauncherPlatform.instance = previousLauncher);

  Future<void> pumpMarkdown(WidgetTester tester, String markdown) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      FaUiThemeProvider(
        data: const FaUiTheme(),
        child: MaterialApp(
          theme: buildFahTheme(),
          home: Scaffold(
            body: ChatMessageTile(
              message: FaChatMessage(role: 'assistant', content: markdown),
              images: SandboxImageResolver(MemoryExecutionEnv()),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  void invokeLink(WidgetTester tester, String? href) {
    tester.widget<MarkdownBody>(find.byType(MarkdownBody)).onTapLink!(
      'docs',
      href,
      '',
    );
  }

  void expectSingleLaunch(String url) {
    expect(launcher.launches, hasLength(1));
    expect(launcher.launches.single.$1, url);
    expect(
      launcher.launches.single.$2,
      PreferredLaunchMode.externalApplication,
    );
  }

  testWidgets('an assistant paragraph launches an http link once', (
    tester,
  ) async {
    const url = 'http://example.com/docs?from=paragraph';
    await pumpMarkdown(tester, 'Read [the docs]($url).');

    invokeLink(tester, url);
    await tester.pump();

    expectSingleLaunch(url);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a list item launches an https link', (tester) async {
    const url = 'https://example.com/docs?from=list';
    await pumpMarkdown(tester, '- Read [the docs]($url)\n- Keep reading');

    invokeLink(tester, url);
    await tester.pump();

    expectSingleLaunch(url);
  });

  testWidgets('a real tap on a markdown table-cell link launches it', (
    tester,
  ) async {
    const url = 'https://example.com/docs?from=table';
    await pumpMarkdown(tester, '| Resource |\n| --- |\n| [Table docs]($url) |');

    final link = find.text('Table docs', findRichText: true);
    expect(link, findsOneWidget);
    await tester.tap(link);
    await tester.pump();

    expectSingleLaunch(url);
    expect(tester.takeException(), isNull);
  });

  testWidgets('surrounding whitespace is trimmed and scheme casing is odd', (
    tester,
  ) async {
    const href = '  HtTpS://Example.COM/a%2Fb?x=1#fragment  ';
    await pumpMarkdown(tester, '[docs](https://example.com)');

    invokeLink(tester, href);
    await tester.pump();

    expectSingleLaunch(Uri.parse(href.trim()).toString());
  });

  testWidgets('a URL longer than 8k reaches the launcher without truncation', (
    tester,
  ) async {
    final url = 'https://example.com/${'a' * 8500}?query=${'b' * 128}#fragment';
    await pumpMarkdown(tester, '[docs](https://example.com)');

    invokeLink(tester, url);
    await tester.pump();

    expect(url.length, greaterThan(8192));
    expectSingleLaunch(url);
  });

  testWidgets('non-web schemes, relative links, anchors and null stay dead', (
    tester,
  ) async {
    const blockedHrefs = <String?>[
      null,
      '',
      '   ',
      'javascript:alert(1)',
      'data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==',
      'file:///etc/passwd',
      'intent://scan/#Intent;scheme=zxing;end',
      'custom://do-something',
      'mailto:user@example.com',
      '/relative/path',
      '//example.com/protocol-relative',
      '#anchor',
      'https:///missing-host',
      'http:missing-authority',
    ];
    await pumpMarkdown(tester, '[docs](https://example.com)');

    for (final href in blockedHrefs) {
      invokeLink(tester, href);
      await tester.pump();
      expect(launcher.launches, isEmpty, reason: 'href: $href');
    }
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a false launch result shows the URL in a non-fatal snackbar', (
    tester,
  ) async {
    const url = 'https://example.com/unavailable';
    launcher.result = false;
    await pumpMarkdown(tester, '[docs]($url)');

    invokeLink(tester, url);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expectSingleLaunch(url);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining(url), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a launcher exception is contained and shows the URL', (
    tester,
  ) async {
    const url = 'https://example.com/throws';
    launcher.error = StateError('no browser');
    await pumpMarkdown(tester, '[docs]($url)');

    invokeLink(tester, url);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expectSingleLaunch(url);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.textContaining(url), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
