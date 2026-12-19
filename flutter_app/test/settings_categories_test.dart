// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/launcher_layout_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/dap_settings_page.dart';
import 'package:fa/ui/screens/providers_section.dart';
import 'package:fa/ui/screens/redaction_section.dart';
import 'package:fa/ui/screens/settings.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa/ui/screens/skills_toggles_section.dart';
import 'package:fa/ui/screens/tools_availability_section.dart';
import 'package:fa/ui/widgets/approval_ui.dart';
import 'package:fa/ui/widgets/github_account_section.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  AgentService fakeService() {
    return AgentService(
      agent: Agent(
        model: Model(
          id: 'test-model',
          api: 'test-api',
          provider: 'test',
          baseUrl: 'https://example.com',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        systemPrompt: 'You are Fa.',
        streamFunction: (model, context, {cancelToken}) {
          final stream = AssistantMessageEventStream();
          stream.end();
          return stream;
        },
        toolRegistry: ToolRegistry(const []),
      ),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
  }

  FaProductConfig hostOnlyConfig() => FaProductConfig.fromJson({
    'productId': 'host',
    'displayName': 'Host',
    'agentName': 'Host Agent',
    'featureFlags': <String>[],
    'apiEndpoint': 'https://api.example.com/v1',
    'channels': 'host-only',
    'hostConnection': {
      'baseUrl': 'https://api.example.com/v1',
      'sessionBridge': {'storage': 'localStorage', 'key': 'host_session'},
      'defaultModel': 'host/model',
    },
  });

  Future<void> pumpCategory(
    WidgetTester tester,
    SettingsCategory category,
    AgentService service, {
    Locale? locale,
    FaProductConfig productConfig = FaProductConfig.stock,
    bool? isWeb,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ProductConfigScope(
          productConfig: productConfig,
          child: SettingsScreen(
            service: service,
            env: service.env,
            registry: ProviderRegistry.inMemory(),
            layoutStore: LauncherLayoutStore.inMemory(),
            category: category,
            embedded: true,
            isWeb: isWeb,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('Providers & Models contains providers and concrete model '
      'controls instead of a Models dialog row', (tester) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.providersModels, service);

    expect(find.byType(ProvidersSection), findsOneWidget);
    expect(find.byType(DefaultChatModelSection), findsOneWidget);
    expect(find.byType(VisualDirectionSection), findsNothing);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('UI Theme contains every appearance and chat-layout control', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.uiTheme, service);

    expect(find.byType(VisualDirectionSection), findsOneWidget);
    expect(find.byType(ThemePacksSection), findsOneWidget);
    expect(find.byType(ChatTextSection), findsOneWidget);
    expect(find.byType(ImagePreviewsSection), findsOneWidget);
    expect(find.byType(HomeGridSection), findsOneWidget);
    expect(find.byType(ProvidersSection), findsNothing);
    expect(find.byType(KeysSection), findsNothing);
  });

  testWidgets('drilled category header is localized into Russian', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.uiTheme,
      service,
      locale: const Locale('ru'),
    );

    expect(find.text('Оформление'), findsWidgets);
    expect(find.text('UI Theme'), findsNothing);
  });

  testWidgets('Accounts & Secrets groups hub, GitHub and saved keys', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.accountsSecrets, service);

    expect(find.byType(DapHubSection), findsOneWidget);
    expect(find.byType(GithubAccountSection), findsOneWidget);
    expect(find.byType(KeysSection), findsOneWidget);
    expect(find.byType(ToolsAvailabilitySection), findsNothing);
  });

  testWidgets('host-only channels hide Agent network in categorized Settings', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.accountsSecrets,
      service,
      productConfig: hostOnlyConfig(),
      isWeb: false,
    );

    expect(find.byType(DapHubSection), findsNothing);
    expect(find.byType(GithubAccountSection), findsOneWidget);
    expect(find.byType(KeysSection), findsOneWidget);
  });

  testWidgets('Skills & Tools groups skills, tools and redaction', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.skillsTools, service);

    expect(find.byType(SkillsTogglesSection), findsOneWidget);
    expect(find.byType(ToolsAvailabilitySection), findsOneWidget);
    expect(find.byType(RedactionSection), findsOneWidget);
    expect(find.byType(ApprovalModeSelector), findsNothing);
    expect(find.byType(CompactionSection), findsNothing);
  });

  testWidgets('Agent Config groups approval, compaction and CLI-only '
      'agent settings', (tester) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.agentConfig, service);

    expect(find.byType(ApprovalModeSelector), findsOneWidget);
    expect(find.byType(CompactionSection), findsOneWidget);
    expect(find.byType(CliOnlySettingsSection), findsOneWidget);
    expect(find.byType(SkillsTogglesSection), findsNothing);
    expect(find.byType(DebugLogsSection), findsNothing);
  });

  testWidgets('host-only web hides CLI-only Agent Config footnote', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.agentConfig,
      service,
      productConfig: hostOnlyConfig(),
      isWeb: true,
    );

    expect(find.byType(CliOnlySettingsSection), findsNothing);
    expect(find.byType(ApprovalModeSelector), findsOneWidget);
    expect(find.byType(CompactionSection), findsOneWidget);
  });

  testWidgets('stock web keeps CLI-only Agent Config footnote', (tester) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.agentConfig,
      service,
      isWeb: true,
    );

    expect(find.byType(CliOnlySettingsSection), findsOneWidget);
  });

  testWidgets('Others keeps app reset, onboarding replay and diagnostics', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(tester, SettingsCategory.others, service);

    expect(find.byType(ResetAppsSection), findsOneWidget);
    expect(find.byType(OnboardingReplaySection), findsOneWidget);
    expect(find.byType(DebugLogsSection), findsOneWidget);
    expect(find.byType(KeysSection), findsNothing);
  });

  testWidgets('host-only web hides Show welcome but stock web retains it', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.others,
      service,
      productConfig: hostOnlyConfig(),
      isWeb: true,
    );

    expect(find.byType(OnboardingReplaySection), findsNothing);
    expect(find.byType(ResetAppsSection), findsOneWidget);
    expect(find.byType(DebugLogsSection), findsOneWidget);

    await pumpCategory(tester, SettingsCategory.others, service, isWeb: true);
    expect(find.byType(OnboardingReplaySection), findsOneWidget);
  });

  testWidgets('host-only native retains CLI-only settings and Show welcome', (
    tester,
  ) async {
    final service = fakeService();
    await service.initialize();
    await pumpCategory(
      tester,
      SettingsCategory.agentConfig,
      service,
      productConfig: hostOnlyConfig(),
      isWeb: false,
    );
    expect(find.byType(CliOnlySettingsSection), findsOneWidget);

    await pumpCategory(
      tester,
      SettingsCategory.others,
      service,
      productConfig: hostOnlyConfig(),
      isWeb: false,
    );
    expect(find.byType(OnboardingReplaySection), findsOneWidget);
  });

  testWidgets('narrow categorized Settings drills down and returns to the '
      'six top-level categories', (tester) async {
    final service = fakeService();
    await service.initialize();
    await tester.pumpWidget(
      MaterialApp(home: SettingsScreen(service: service, categorized: true)),
    );
    await tester.pumpAndSettle();

    for (final category in SettingsCategory.values) {
      expect(find.text(category.label), findsOneWidget);
    }
    expect(find.byType(ProvidersSection), findsNothing);

    await tester.tap(find.text(SettingsCategory.providersModels.label));
    await tester.pumpAndSettle();
    expect(find.byType(ProvidersSection), findsOneWidget);
    expect(find.byType(DefaultChatModelSection), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('settingsBackButton')));
    await tester.pumpAndSettle();
    expect(find.byType(ProvidersSection), findsNothing);
    for (final category in SettingsCategory.values) {
      expect(find.text(category.label), findsOneWidget);
    }
  });
}
