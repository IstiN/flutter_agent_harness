// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2864 AC4: Settings → Archived sessions — the section lists archived
/// sessions with a Restore action, shows the empty state when none exist,
/// and restoring returns the session to the normal list without touching
/// the active session.
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/screens/settings_archived_sessions.dart';
import 'package:flutter/material.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });

  late MemoryExecutionEnv env;
  late FlutterSessionManager manager;
  late JsonlSessionRepo repo;

  setUp(() {
    env = MemoryExecutionEnv();
    // parseExecutor: null keeps record parsing inline: background-isolate
    // spawns never complete under testWidgets' fake async.
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
    );
  });

  Future<SessionMetadata> persistNamedSession(String name) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('hello'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  Widget host() => MaterialApp(
    theme: buildFahTheme(),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: ArchivedSessionsSection(manager: manager),
        ),
      ),
    ),
  );

  testWidgets('empty state renders when nothing is archived', (tester) async {
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(find.text('Archived sessions'), findsOneWidget);
    expect(find.text('No archived sessions.'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
  });

  testWidgets('lists the archived session; Restore returns it to the '
      'normal list', (tester) async {
    final metadata = await persistNamedSession('work');
    await repo.open(metadata, windowed: true).then((s) => s.appendArchived(true));

    await tester.pumpWidget(host());
    await tester.pumpAndSettle();

    expect(find.text('Archived sessions'), findsOneWidget);
    expect(find.text('work'), findsOneWidget);
    expect(find.text('Restore'), findsOneWidget);

    await tester.tap(find.text('Restore'));
    // The restore runs real async IO under the fake-async frames: poll it
    // to completion before asserting the disk state.
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        final reopened = await repo.open(metadata, windowed: true);
        if (await reopened.resolveArchived() == false &&
            (await repo.list()).map((m) => m.id).contains(metadata.id)) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();

    expect(find.text('No archived sessions.'), findsOneWidget);
    expect(find.text('work'), findsNothing);
    // The active session is unchanged (AC4): none was open here, and the
    // manager stays consistent.
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      contains(metadata.id),
    );
  });
}
