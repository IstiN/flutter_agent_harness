// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/tools_availability_store.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:fa/ui/screens/tools_availability_section.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_office_agent/fa_office_agent.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AgentConfig _config() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'test-model',
  baseUrl: 'https://example.test',
  apiKey: 'test-key',
);

Future<AgentService> _createService([ExecutionEnv? env]) async {
  final service = await AgentService.create(
    config: _config(),
    env: env ?? MemoryExecutionEnv(),
  );
  return service;
}

Finder _row(String id) =>
    find.ancestor(of: find.text(id), matching: find.byType(SettingsSwitchRow));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AgentService tools availability', () {
    test(
      'wired capabilities default on; unwired ids report a reason',
      () async {
        final service = await _createService();
        addTearDown(service.dispose);

        final availability = service.toolAvailability;
        expect(availability.keys.toSet(), knownToolIds);

        // Actually wired on this (host) config: present + enabled.
        for (final id in ['read', 'write', 'edit', 'ls', 'bash', 'bash_job']) {
          expect(availability[id]!.capabilityPresent, isTrue, reason: id);
          expect(availability[id]!.enabled, isTrue, reason: id);
        }
        for (final id in [
          'memory',
          'ask',
          'request_secret',
          'task',
          'schedule_message',
          'web_search',
          'generate_image',
          'generate_video',
          'transcribe_audio',
        ]) {
          expect(availability[id]!.capabilityPresent, isTrue, reason: id);
        }

        // Structurally absent in the app sandbox, each with its reason.
        expect(availability['sqlite']!.capabilityPresent, isFalse);
        expect(availability['sqlite']!.reason, contains('SQLite'));
        expect(availability['lsp']!.capabilityPresent, isFalse);
        expect(availability['mcp']!.capabilityPresent, isFalse);
        expect(availability['dap']!.capabilityPresent, isFalse);
        expect(availability['checkpoint']!.capabilityPresent, isFalse);
        expect(availability['rewind']!.capabilityPresent, isFalse);
        expect(availability['inspect_image']!.capabilityPresent, isFalse);
        // The office family is add-in-host-bound (issue #327 AC5): a
        // gated row naming the host that does wire it.
        expect(availability['outlook']!.capabilityPresent, isFalse);
        expect(
          availability['outlook']!.reason,
          'available in the Outlook add-in host only',
        );
      },
    );

    test(
      'every registered family tool resolves through the shared table',
      () async {
        final service = await _createService();
        addTearDown(service.dispose);

        // The old hand-maintained app table's family groupings; the shared
        // table must imply the same id for every registered member name.
        const legacyFamilyId = <String, String>{
          'web_fetch': 'web_search',
          'memory_add': 'memory',
          'memory_search': 'memory',
          'memory_list': 'memory',
          'memory_delete': 'memory',
          'task_status': 'task',
          'task_observe': 'task',
          'task_send': 'task',
          'task_cancel': 'task',
          'agent_directory': 'task',
          'agent_message': 'task',
          'reply': 'task',
          // The shared builder (slice 5) wires the obligations ledger's
          // close path (issue #1380) — the app table never listed the
          // family because the old hand-maintained wiring skipped it.
          'obligation_mark_done': 'obligations',
        };
        for (final name in service.toolsForTest.map((tool) => tool.name)) {
          final id = toolAvailabilityIdOf(name);
          if (id == null) continue; // Ungated tools (speak, calendar, ...).
          expect(id, legacyFamilyId[name] ?? name, reason: name);
          expect(service.toolAvailability, contains(id), reason: name);
        }
      },
    );

    test(
      'setToolEnabled hides the tool live and persists the choice',
      () async {
        final env = MemoryExecutionEnv();
        final service = await _createService(env);
        addTearDown(service.dispose);
        expect(service.toolsForTest.map((tool) => tool.name), contains('bash'));

        await service.setToolEnabled('bash', false);
        expect(
          service.toolsForTest.map((tool) => tool.name),
          isNot(contains('bash')),
        );
        expect(service.toolAvailability['bash']!.enabled, isFalse);
        expect(
          (await ToolsAvailabilityStore(env).load())?.tools['bash'],
          isFalse,
        );
        // The live prompt is recomposed without a restart.
        expect(service.systemPromptForTest, isNotEmpty);

        await service.setToolEnabled('bash', true);
        expect(service.toolsForTest.map((tool) => tool.name), contains('bash'));
      },
    );

    test('an absent capability stays off no matter what config asks', () async {
      final service = await _createService();
      addTearDown(service.dispose);

      await service.setToolEnabled('sqlite', true);
      expect(service.toolAvailability['sqlite']!.enabled, isFalse);
      expect(
        service.toolsForTest.map((tool) => tool.name),
        isNot(contains('sqlite')),
      );
    });

    test('a persisted config seeds the session at boot', () async {
      final env = MemoryExecutionEnv();
      await ToolsAvailabilityStore(
        env,
      ).save(ToolsConfig(tools: {'bash': false, 'web_search': false}));

      final service = await _createService(env);
      addTearDown(service.dispose);

      final names = service.toolsForTest.map((tool) => tool.name);
      expect(names, isNot(contains('bash')));
      expect(names, isNot(contains('web_search')));
      // web_search is a FAMILY id: hiding it hides web_fetch too.
      expect(names, isNot(contains('web_fetch')));
      expect(names, contains('write'));
    });

    test(
      'clone() inherits the current tools config, not a fresh disk read',
      () async {
        final env = MemoryExecutionEnv();
        final service = await _createService(env);
        addTearDown(service.dispose);
        await service.setToolEnabled('bash', false);
        // Wipe the persisted value: a fresh read would re-enable the tool.
        await env.writeFile('${env.cwd}/tools_availability.json', '{}');

        final clone = service.clone();
        addTearDown(clone.dispose);
        expect(clone.toolAvailability['bash']!.enabled, isFalse);
      },
    );

    test('office host: the outlook floor is present, on, and mutable '
        '(gh-2639 AC3)', () async {
      final env = MemoryExecutionEnv();
      final office = FakeOfficeContext();
      // gh-2653: the family installs on a FIRED handshake — observe the
      // memoized boot handshake before building the service.
      office.ready.fire();
      await office.onReady();
      final service = await AgentService.create(
        config: _config(),
        env: env,
        officeApi: office,
      );
      addTearDown(service.dispose);

      final availability = service.toolAvailability;
      expect(availability['outlook']!.capabilityPresent, isTrue);
      expect(availability['outlook']!.enabled, isTrue);
      expect(availability['outlook']!.reason, isNull);

      // All three family members ride the SCHEMA (AC1 — the default
      // partition keeps capability-conditional names in the manifest).
      const members = [
        'outlook.read_current_item',
        'outlook.read_attachment',
        'outlook.insert_draft_body',
      ];
      final names = service.toolsForTest.map((tool) => tool.name);
      for (final member in members) {
        expect(names, contains(member), reason: member);
      }

      // Mutable: the toggle hides the whole family live…
      await service.setToolEnabled('outlook', false);
      final after = service.toolsForTest.map((tool) => tool.name);
      for (final member in members) {
        expect(after, isNot(contains(member)), reason: member);
      }
      expect(service.toolAvailability['outlook']!.enabled, isFalse);

      // …and restores it.
      await service.setToolEnabled('outlook', true);
      final restored = service.toolsForTest.map((tool) => tool.name);
      for (final member in members) {
        expect(restored, contains(member), reason: member);
      }
    });
  });

  group('ToolsAvailabilitySection (settings)', () {
    testWidgets('renders one row per known tool id with live switch state', (
      tester,
    ) async {
      late final AgentService service;
      await tester.runAsync(() async {
        service = await _createService();
      });
      addTearDown(service.dispose);

      Future<void> pumpN([int n = 10]) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ToolsAvailabilitySection(service: service),
            ),
          ),
        ),
      );
      await pumpN();

      expect(
        find.byType(SettingsSwitchRow),
        findsNWidgets(knownToolIds.length),
      );
      expect(
        find.text(
          'Turn tools off or on for Fa — applies immediately, no restart.',
        ),
        findsOneWidget,
      );

      // A wired tool: switch on and interactive.
      final bashRow = tester.widget<SettingsSwitchRow>(_row('bash'));
      expect(bashRow.value, isTrue);
      expect(bashRow.onChanged, isNotNull);

      // An absent capability: switch off, disabled, with its reason shown.
      final sqliteRow = tester.widget<SettingsSwitchRow>(_row('sqlite'));
      expect(sqliteRow.value, isFalse);
      expect(sqliteRow.onChanged, isNull);
      expect(find.textContaining('FFI SQLite engine'), findsOneWidget);
      // Host-bound family row (issue #327 AC5): present, off, disabled.
      final outlookRow = tester.widget<SettingsSwitchRow>(_row('outlook'));
      expect(outlookRow.value, isFalse);
      expect(outlookRow.onChanged, isNull);
      expect(find.textContaining('Outlook add-in host'), findsOneWidget);
    });

    testWidgets(
      'product opt-in hides only absent rows and localizes the hint',
      (tester) async {
        late final AgentService service;
        await tester.runAsync(() async {
          service = await _createService();
          await service.setToolEnabled('bash', false);
        });
        addTearDown(service.dispose);
        // The default load partition defers this member, but the capability-
        // present memory family must remain visible in Settings.
        expect(
          service.toolsForTest.map((tool) => tool.name),
          isNot(contains('memory_list')),
        );
        final presentIds = service.toolAvailability.entries
            .where((entry) => entry.value.capabilityPresent)
            .map((entry) => entry.key)
            .toSet();
        final config = FaProductConfig.fromJson({
          'productId': 'host',
          'displayName': 'Host',
          'agentName': 'Host Agent',
          'featureFlags': ['settingsHideUnavailableTools'],
        });

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('ru'),
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: ProductConfigScope(
              productConfig: config,
              child: Scaffold(
                body: SingleChildScrollView(
                  child: ToolsAvailabilitySection(service: service),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        expect(
          find.byType(SettingsSwitchRow),
          findsNWidgets(presentIds.length),
        );
        expect(_row('sqlite'), findsNothing);
        expect(_row('outlook'), findsNothing);
        final disabledBash = tester.widget<SettingsSwitchRow>(_row('bash'));
        expect(disabledBash.value, isFalse);
        expect(disabledBash.onChanged, isNotNull);
        expect(_row('memory'), findsOneWidget);
        expect(
          find.text(
            'Включайте и отключайте инструменты Host Agent — применяется '
            'сразу, без перезапуска.',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets('office host: the outlook row is on and mutable '
        '(gh-2639 AC3)', (tester) async {
      late final AgentService service;
      await tester.runAsync(() async {
        final office = FakeOfficeContext();
        // gh-2653: the family installs on a FIRED handshake.
        office.ready.fire();
        await office.onReady();
        service = await AgentService.create(
          config: _config(),
          env: MemoryExecutionEnv(),
          officeApi: office,
        );
      });
      addTearDown(service.dispose);

      Future<void> pumpN([int n = 10]) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ToolsAvailabilitySection(service: service),
            ),
          ),
        ),
      );
      await pumpN();

      // On + interactive — no absent reason anywhere on the row.
      final outlookRow = tester.widget<SettingsSwitchRow>(_row('outlook'));
      expect(outlookRow.value, isTrue);
      expect(outlookRow.onChanged, isNotNull);
      expect(find.textContaining('Outlook add-in host'), findsNothing);

      // Flipping the row hides the family live (mutable in the host).
      // The row sits below the test viewport's fold (the office surface
      // registers extra tools), so drive the row's own handler instead
      // of hit-testing a tap.
      await tester.runAsync(() async => outlookRow.onChanged!(false));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await pumpN();
      final names = service.toolsForTest.map((tool) => tool.name);
      expect(names, isNot(contains('outlook.read_current_item')));
      expect(names, isNot(contains('outlook.read_attachment')));
      expect(names, isNot(contains('outlook.insert_draft_body')));
    });

    testWidgets('office unavailable: the outlook row carries the Retry '
        'control and tapping it installs the recovered family live '
        '(gh-2653 review round 2)', (tester) async {
      late final AgentService service;
      await tester.runAsync(() async {
        // The handshake FAILS (CDN blocked): the bridge lands unavailable —
        // the exact scenario the shipped "then Retry" note describes.
        final office = FakeOfficeContext()..officeUnavailable = true;
        service = await AgentService.create(
          config: _config(),
          env: MemoryExecutionEnv(),
          officeApi: office,
        );
        await pumpEventQueue();
        // Recovery happens BEFORE the tap: zero automatic retries, so the
        // family must still be absent until the user presses Retry.
        office.officeUnavailable = false;
        office.ready.fire();
        await pumpEventQueue();
        expect(
          service.toolsForTest.any((t) => t.name.startsWith('outlook.')),
          isFalse,
        );
      });
      addTearDown(service.dispose);

      Future<void> pumpN([int n = 10]) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ToolsAvailabilitySection(service: service),
            ),
          ),
        ),
      );
      await pumpN();

      // The unavailable row: off, disabled, its reason — and the Retry
      // control that the note promises. Structural absences (sqlite) get
      // no such control.
      final outlookRow = tester.widget<SettingsSwitchRow>(_row('outlook'));
      expect(outlookRow.value, isFalse);
      expect(outlookRow.onChanged, isNull);
      expect(find.textContaining('Office mail unavailable'), findsOneWidget);
      // Exactly ONE Retry control — the outlook family's row; structural
      // absences (sqlite above) carry reason text only.
      expect(find.text('Retry'), findsOneWidget);
      expect(find.textContaining('FFI SQLite engine'), findsOneWidget);

      // Tap: ONE new attempt starts; the ready handshake installs the
      // family live and the control disappears with the reason. The row
      // sits below the viewport's fold (the section lists every known id),
      // so bring it on-screen first.
      await tester.ensureVisible(find.text('Retry'));
      await pumpN();
      await tester.tap(find.text('Retry'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await pumpN();

      expect(
        service.toolsForTest
            .map((tool) => tool.name)
            .where((n) => n.startsWith('outlook.'))
            .toSet(),
        {
          'outlook.read_current_item',
          'outlook.read_attachment',
          'outlook.insert_draft_body',
        },
      );
      expect(
        tester.widget<SettingsSwitchRow>(_row('outlook')).onChanged,
        isNotNull,
      );
      expect(find.textContaining('Office mail unavailable'), findsNothing);
      expect(find.text('Retry'), findsNothing);
    });

    testWidgets('toggling a row hides the tool live', (tester) async {
      final env = MemoryExecutionEnv();
      late final AgentService service;
      await tester.runAsync(() async {
        service = await _createService(env);
      });
      addTearDown(service.dispose);

      Future<void> pumpN([int n = 10]) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SingleChildScrollView(
              child: ToolsAvailabilitySection(service: service),
            ),
          ),
        ),
      );
      await pumpN();

      await tester.tap(_row('bash'));
      // setToolEnabled persists on real futures — give them a real-async
      // window before asserting.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await pumpN();

      expect(
        service.toolsForTest.map((tool) => tool.name),
        isNot(contains('bash')),
      );
      expect(tester.widget<SettingsSwitchRow>(_row('bash')).value, isFalse);
      expect(
        (await ToolsAvailabilityStore(env).load())?.tools['bash'],
        isFalse,
      );
    });
  });
}
