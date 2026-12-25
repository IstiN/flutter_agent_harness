import 'dart:convert';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A `/models` fetch reporting image and vision models.
Future<ModelsEndpointInfo> _someModels(
  String baseUrl, {
  required String apiKey,
}) async => (
  const ['gpt-image-1', 'dall-e-3', 'gpt-4o'],
  const <String, int>{},
  const <String, int>{},
  const <String, List<String>>{},
);

/// Pumps a home button that pushes [page] and captures its pop result.
Future<void> _pumpWithOpener(
  WidgetTester tester,
  Widget page,
  void Function(MediaSlotEditorResult?) onResult,
) {
  return tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            onPressed: () async {
              final result = await Navigator.of(context)
                  .push<MediaSlotEditorResult>(
                    MaterialPageRoute(builder: (_) => page),
                  );
              onResult(result);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

/// Pumps the model page with a canned AIN `/models` price catalog so the
/// assertions cover normalization, localization, and subtitle wiring.
Future<void> _pumpPriceCatalog(
  WidgetTester tester,
  List<Map<String, dynamic>> models, {
  Locale? locale,
}) async {
  final ids = <String>[
    for (final model in models) (model['alias'] ?? model['id']) as String,
  ];
  final priceClient = MockClient(
    (request) async => http.Response(
      jsonEncode({'models': models}),
      200,
      headers: {'content-type': 'application/json'},
    ),
  );
  addTearDown(priceClient.close);
  const provider = CustomProvider(
    id: 'prices',
    name: 'Prices',
    baseUrl: 'https://prices.example/v1',
    modelId: '',
    requiresKey: false,
  );
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('en'), Locale('ru')],
      home: MediaSlotModelPage(
        slot: null,
        provider: provider,
        priceClient: priceClient,
        modelsFetcher: (baseUrl, {required apiKey}) async => (
          ids,
          const <String, int>{},
          const <String, int>{},
          const <String, List<String>>{},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Pumps an "open" button that pushes the imageGeneration model page UNDER
/// [store]'s scope (the scope sits above MaterialApp so the pushed route
/// sees it, like the app shell) — the capability chips read the scope.
Future<void> _pumpScopedModelPage(WidgetTester tester, MediaModelsStore store) {
  return tester.pumpWidget(
    MediaModelsScope(
      store: store,
      child: MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => const MediaSlotModelPage(
                    slot: MediaSlot.imageGeneration,
                    provider: ProviderPreset.openrouter,
                    modelsFetcher: _someModels,
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('MediaSlotProviderPickerPage', () {
    testWidgets('renders the main connection, presets, custom providers and '
        'the add row; the override provider is checked', (tester) async {
      // The #2085 Unsupported row joined the list — a taller surface keeps
      // every row built (the lazy ListView builds visible children only).
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-1',
      );
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: MediaSlot.imageGeneration,
          title: 'Edit Image generation',
          mainBaseUrl: 'https://openrouter.ai/api/v1',
          initial: const MediaSlotOverride(
            providerKind: 'openai-completions',
            baseUrl: 'https://acme.example/v1',
            modelId: 'acme-img',
          ),
          registry: registry,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      expect(find.text('Edit Image generation'), findsOneWidget);
      expect(find.text('Main connection'), findsOneWidget);
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('Ollama'), findsOneWidget);
      expect(find.text('Acme'), findsOneWidget);
      // The AIIN row added one more entry — the trailing add row can sit
      // below the fold, so scroll it into view before asserting.
      await tester.scrollUntilVisible(
        find.text('Add provider'),
        120,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('Add provider'), findsOneWidget);
      expect(find.text('acme.example'), findsOneWidget);
      // Exactly one row is checked — the override's provider.
      expect(find.byIcon(Icons.check), findsOneWidget);
      final checkedTile = tester.widget<ListTile>(
        find.ancestor(
          of: find.byIcon(Icons.check),
          matching: find.byType(ListTile),
        ),
      );
      expect((checkedTile.title as Text).data, 'Acme');
    });

    testWidgets('the main connection row pops a clear result', (tester) async {
      MediaSlotEditorResult? result;
      var popped = false;
      await _pumpWithOpener(
        tester,
        const MediaSlotProviderPickerPage(
          slot: MediaSlot.imageGeneration,
          title: 'Edit Image generation',
        ),
        (value) {
          popped = true;
          result = value;
        },
      );
      await _open(tester);

      await tester.tap(find.text('Main connection'));
      await tester.pumpAndSettle();

      expect(popped, isTrue);
      expect(result, isNotNull);
      // gh-1844: "Same as main connection" is the explicit opt-in, saved
      // as an override — not a clear.
      expect(result!.cleared, isFalse);
      expect(result!.override!.useMainConnection, isTrue);
    });

    testWidgets('a saved model-page result unwinds the whole flow', (
      tester,
    ) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: MediaSlot.imageGeneration,
          title: 'Edit Image generation',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'Model id'),
        'gpt-image-1',
      );
      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      // Both pages popped; the section's push resolves with the save.
      expect(find.byType(MediaSlotProviderPickerPage), findsNothing);
      expect(result, isNotNull);
      expect(result!.cleared, isFalse);
      expect(result!.override!.modelId, 'gpt-image-1');
    });

    testWidgets('connectedOnly hides hosted presets whose key does not '
        'resolve (the agent-role flow)', (tester) async {
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-1',
      );
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: null, // the generic provider→model role flow
          title: 'Quick model',
          mainBaseUrl: 'https://openrouter.ai/api/v1',
          registry: registry,
          modelsFetcher: _someModels,
          connectedOnly: true,
        ),
        (_) {},
      );
      await _open(tester);

      // No keys configured in the test environment: hosted presets hide,
      // the main connection + saved custom providers stay.
      expect(find.text('Main connection'), findsOneWidget);
      expect(find.text('Acme'), findsOneWidget);
      expect(find.text('OpenRouter'), findsNothing);
      expect(find.text('Ollama'), findsNothing);
      expect(find.text('Add provider'), findsOneWidget);
    });

    testWidgets('a custom provider on a hosted preset endpoint dedupes it', (
      tester,
    ) async {
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'My OpenRouter',
        baseUrl: 'https://openrouter.ai/api/v1',
        modelId: 'acme-1',
      );
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: null,
          title: 'Quick model',
          registry: registry,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      // The hosted OpenRouter preset is covered by the saved instance.
      expect(find.text('My OpenRouter'), findsOneWidget);
      expect(find.text('OpenRouter'), findsNothing);
      expect(find.text('Ollama'), findsOneWidget);
    });

    testWidgets('connectedOnly: a preset with a host-scoped FA_KEY_<HOST> '
        'key still lists (CLI parity)', (tester) async {
      FaUiHost.keyResolver = (name) =>
          name == 'FA_KEY_OPENROUTER_AI' ? 'sk-or-scoped' : '';
      addTearDown(() => FaUiHost.keyResolver = null);
      await _pumpWithOpener(
        tester,
        const MediaSlotProviderPickerPage(
          slot: null,
          title: 'Quick model',
          connectedOnly: true,
        ),
        (_) {},
      );
      await _open(tester);

      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('Ollama'), findsNothing);
    });

    testWidgets('add provider routes through the settings preset picker; '
        'the saved provider opens its model page', (tester) async {
      // The #2085 Unsupported row joined the list — a taller surface keeps
      // the trailing add row built (the lazy ListView builds visible
      // children only).
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: MediaSlot.imageGeneration,
          title: 'Edit Image generation',
          registry: registry,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      await tester.tap(find.text('Add provider'));
      await tester.pumpAndSettle();
      // Issue #975 (d54180f0): EVERY add-provider entry opens the ONE
      // settings flow — the preset picker, never the bare editor push.
      expect(find.byType(AddProviderPresetPickerPage), findsOneWidget);
      expect(find.byType(ProviderEditorPage), findsNothing);

      // The preset list is a lazy ListView — scroll the trailing Custom
      // tile into view before tapping it.
      await tester.scrollUntilVisible(
        find.text('Custom'),
        200,
        scrollable: find.descendant(
          of: find.byType(AddProviderPresetPickerPage),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Custom'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Acme');
      await tester.enterText(
        find.widgetWithText(TextField, 'Base URL'),
        'https://acme.example/v1',
      );
      // The model row opens the shared model selector (the editor itself
      // has no model text field anymore).
      await tester.tap(
        find.descendant(
          of: find.byType(ProviderEditorPage),
          matching: find.widgetWithText(InkWell, 'Model id (optional)'),
        ),
      );
      await tester.pumpAndSettle();
      final editorPicker = find.byType(MediaSlotModelPage);
      expect(editorPicker, findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: editorPicker,
          matching: find.widgetWithText(TextField, 'Model id'),
        ),
        'acme-img',
      );
      await tester.tap(
        find.descendant(
          of: editorPicker,
          matching: find.widgetWithText(FilledButton, 'Save'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // The provider was added and the whole add flow unwound back to the
      // media-slot picker (editor + preset picker both popped).
      expect(registry.providers, hasLength(1));
      expect(find.byType(AddProviderPresetPickerPage), findsNothing);
      expect(find.byType(ProviderEditorPage), findsNothing);

      // The added provider lists and its model page opens, prefilled with
      // the provider's model.
      await tester.tap(find.text('Acme'));
      await tester.pumpAndSettle();
      expect(find.byType(MediaSlotModelPage), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Model id'))
            .controller!
            .text,
        'acme-img',
      );
    });
  });

  group('MediaSlotModelPage', () {
    testWidgets('video_second uses its unit price, not zero token prices', (
      tester,
    ) async {
      await _pumpPriceCatalog(tester, [
        {
          'alias': 'video-second',
          'priced': true,
          'free': false,
          'price': {
            'prompt_byn_1m': 0,
            'completion_byn_1m': 0,
            'unit': 'video_second',
            'unit_price_byn': 0.35,
          },
        },
      ]);

      expect(find.text('0.35 BYN/video/s'), findsOneWidget);
      expect(find.text('0.00/0.00 BYN'), findsNothing);
    });

    testWidgets('image, song, and character units use their media rates', (
      tester,
    ) async {
      await _pumpPriceCatalog(tester, [
        {
          'alias': 'image-model',
          'free': false,
          'price': {'unit': 'image', 'unit_price_byn': 0.04},
        },
        {
          'alias': 'song-model',
          'free': false,
          'price': {'unit': 'song', 'unit_price_byn': 1.5},
        },
        {
          'alias': 'character-model',
          'free': false,
          'price': {'unit': 'character', 'unit_price_byn': 0.000001},
        },
        {
          'alias': 'audio-model',
          'free': false,
          'price': {'unit': 'audio_second', 'unit_price_byn': 0.0018402402},
        },
        {
          'alias': 'utf8-model',
          'free': false,
          'price': {'unit': 'utf8_byte', 'unit_price_byn': 0.0000552},
        },
      ]);

      expect(find.text('0.04 BYN/img'), findsOneWidget);
      expect(find.text('1.5 BYN/song'), findsOneWidget);
      expect(find.text('1.0 BYN/1M characters'), findsOneWidget);
      expect(find.text('0.0018 BYN/audio/s'), findsOneWidget);
      expect(find.text('55.2 BYN/1M UTF-8 bytes'), findsOneWidget);
    });

    testWidgets('Seedance starts from its cheapest positive 480p variant', (
      tester,
    ) async {
      await _pumpPriceCatalog(tester, [
        {
          'alias': 'bytedance/seedance-1-5-pro',
          'free': false,
          'price': {
            'unit': 'video_second',
            'unit_price_byn': 0.9,
            'variants': [
              {'name': '720p', 'unit_price_byn': 0.6},
              {'name': '480p', 'unit_price_byn': 0.2},
              {'name': 'draft', 'unit_price_byn': 0},
            ],
            'tiers': [
              {'name': 'priority', 'unit_price_byn': 0.5},
            ],
          },
        },
      ]);

      expect(find.text('from 0.20 BYN/video/s'), findsOneWidget);
      expect(find.textContaining('0.00'), findsNothing);
    });

    testWidgets('paid zero estimates are usage-based; unpriced has no '
        'subtitle', (tester) async {
      await _pumpPriceCatalog(tester, [
        {
          'alias': 'openrouter/paid-video',
          'free': false,
          'price': {
            'unit': 'video',
            'unit_price_byn': 0,
            'variants': [
              {'name': 'default', 'unit_price_byn': 0},
            ],
          },
        },
        {
          'alias': 'unpriced-image',
          'priced': false,
          'free': false,
          'price': {'unit': 'image', 'unit_price_byn': 0.05},
        },
      ]);

      expect(find.text('Usage-based'), findsOneWidget);
      expect(find.text('0.05 BYN/img'), findsNothing);
      final unpricedTile = tester.widget<ListTile>(
        find.ancestor(
          of: find.text('unpriced-image'),
          matching: find.byType(ListTile),
        ),
      );
      expect(unpricedTile.subtitle, isNull);
    });

    testWidgets('free and token price formatting remain intact', (
      tester,
    ) async {
      await _pumpPriceCatalog(tester, [
        {'alias': 'free-model', 'priced': true, 'free': true},
        {
          'alias': 'token-model',
          'priced': true,
          'free': false,
          'price': {'prompt_byn_1m': 0.15, 'completion_byn_1m': 0.6},
        },
      ]);

      expect(find.text('Free'), findsOneWidget);
      expect(find.text('0.15/0.60 BYN'), findsOneWidget);
    });

    testWidgets('unit-price labels localize to Russian', (tester) async {
      await _pumpPriceCatalog(tester, locale: const Locale('ru'), [
        {
          'alias': 'seedance',
          'free': false,
          'price': {
            'unit': 'video_second',
            'unit_price_byn': 0.8,
            'variants': [
              {'name': '480p', 'unit_price_byn': 0.2},
            ],
          },
        },
        {
          'alias': 'paid-zero',
          'free': false,
          'price': {'unit': 'video', 'unit_price_byn': 0},
        },
        {'alias': 'free-model', 'free': true},
      ]);

      expect(find.text('от 0.20 BYN/video/s'), findsOneWidget);
      expect(find.text('Оплата по использованию'), findsOneWidget);
      expect(find.text('Бесплатно'), findsOneWidget);
    });

    testWidgets('the fetched list renders immediately and narrows as you '
        'type', (tester) async {
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      // No field tap needed — the list is right there.
      expect(find.text('gpt-image-1'), findsOneWidget);
      expect(find.text('dall-e-3'), findsOneWidget);
      expect(find.text('gpt-4o'), findsOneWidget);

      // Quick search narrows it live.
      await tester.enterText(
        find.widgetWithText(TextField, 'Model id'),
        'dall',
      );
      await tester.pumpAndSettle();
      expect(find.text('dall-e-3'), findsOneWidget);
      expect(find.text('gpt-image-1'), findsNothing);
      expect(find.text('gpt-4o'), findsNothing);
    });

    testWidgets('an unlisted id gets the manual row and still saves', (
      tester,
    ) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      await tester.enterText(
        find.widgetWithText(TextField, 'Model id'),
        'flux-pro',
      );
      await tester.pumpAndSettle();
      expect(find.text('Use "flux-pro"'), findsOneWidget);
      expect(find.text('dall-e-3'), findsNothing);

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(result!.override!.modelId, 'flux-pro');
    });

    testWidgets('an endpoint without models shows the manual-entry note', (
      tester,
    ) async {
      await _pumpWithOpener(
        tester,
        MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          modelsFetcher: (baseUrl, {required apiKey}) async => (
            const <String>[],
            const <String, int>{},
            const <String, int>{},
            const <String, List<String>>{},
          ),
        ),
        (_) {},
      );
      await _open(tester);

      expect(
        find.text('The endpoint listed no models — type the id manually'),
        findsOneWidget,
      );
    });

    testWidgets('the /models fetch feeds the quick select', (tester) async {
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);
      // The post-frame fetch completes during settle.
      expect(find.byType(MediaSlotModelPage), findsOneWidget);

      await tester.tap(find.widgetWithText(TextField, 'Model id'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('dall-e-3'));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Model id'))
            .controller!
            .text,
        'dall-e-3',
      );
    });

    testWidgets('capability chips drop slots marked unsupported (#2085)', (
      tester,
    ) async {
      // _someModels suggests imageGeneration (gpt-image-1, dall-e-3) and
      // vision (gpt-4o). Control: without the unsupported mark both chips
      // show.
      final plain = MediaModelsStore.inMemory();
      await _pumpScopedModelPage(tester, plain);
      await _open(tester);
      expect(find.text('Image generation'), findsOneWidget);
      expect(find.text('Vision (image reading)'), findsOneWidget);
    });

    testWidgets('a marked-unsupported slot loses its capability chip (#2085)', (
      tester,
    ) async {
      // Marking vision unsupported drops ONLY its chip — the removed
      // capability is not re-advertised by the provider's model ids.
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.vision,
        const MediaSlotOverride(
          providerKind: '',
          baseUrl: '',
          modelId: '',
          unsupported: true,
        ),
      );
      await _pumpScopedModelPage(tester, store);
      await _open(tester);
      expect(find.text('Image generation'), findsOneWidget);
      expect(find.text('Vision (image reading)'), findsNothing);
    });

    testWidgets('a hosted preset save maps to its well-known key name', (
      tester,
    ) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.ollamaCloud,
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      await tester.enterText(
        find.widgetWithText(TextField, 'Model id'),
        'tts-1',
      );
      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      final override = result!.override!;
      expect(override.providerKind, 'openai-completions');
      expect(override.baseUrl, 'https://ollama.com/v1');
      expect(override.modelId, 'tts-1');
      expect(override.apiKeyName, 'OLLAMA_API_KEY');
    });

    testWidgets('a custom provider save maps to the host-scoped key name', (
      tester,
    ) async {
      const provider = CustomProvider(
        id: 'p1',
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-img',
        requiresKey: true,
      );
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: provider,
          initialModel: 'acme-img',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      // The provider header + prefilled model; save directly.
      expect(find.text('Acme'), findsWidgets);
      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      final override = result!.override!;
      expect(override.baseUrl, 'https://acme.example/v1');
      expect(override.modelId, 'acme-img');
      expect(override.apiKeyName, 'FA_KEY_ACME_EXAMPLE');
      expect(override.keyless, isFalse);
    });

    testWidgets('a keyless-by-design custom provider save records keyless '
        'intent, not a synthesized key name (gh-2660)', (tester) async {
      // requiresKey == false: the entry never remembered a key — the save
      // must carry keyless: true and NO host-scoped slot name.
      const provider = CustomProvider(
        id: 'p2',
        name: 'LocalLM',
        baseUrl: 'http://127.0.0.1:800/v1',
        modelId: 'llava',
      );
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: provider,
          initialModel: 'llava',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      final override = result!.override!;
      expect(override.apiKeyName, isNull);
      expect(override.keyless, isTrue);
    });

    testWidgets('an empty model id fails validation', (tester) async {
      var popped = false;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          initialModel: '',
          modelsFetcher: _someModels,
        ),
        (_) => popped = true,
      );
      await _open(tester);

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Model id is required'), findsOneWidget);
      expect(popped, isFalse);
    });

    testWidgets('the voice field renders only for the TTS slot, prefilled, '
        'and rides into the saved override', (tester) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.openrouter,
          // No presets match this model — the free-text field stays.
          initialModel: 'acme-voice-1',
          initialVoice: 'af_heart',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      final voiceField = find.widgetWithText(TextField, 'Voice (optional)');
      expect(voiceField, findsOneWidget);
      expect(tester.widget<TextField>(voiceField).controller!.text, 'af_heart');

      await tester.enterText(voiceField, 'nova');
      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result!.override!.modelId, 'acme-voice-1');
      expect(result!.override!.voice, 'nova');
    });

    testWidgets('a Gemini TTS model swaps the voice field for the preset '
        'picker and saves the picked voice', (tester) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.openrouter,
          initialModel: 'gemini-2.5-flash-preview-tts',
          initialVoice: 'Kore',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      // The picker shows the saved voice (with its trait and a preview
      // button); the free-text field is gone.
      expect(find.byType(FaVoicePresetPicker), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Voice (optional)'), findsNothing);
      expect(find.text('Kore — Firm'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);

      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Puck — Upbeat').last);
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result!.override!.modelId, 'gemini-2.5-flash-preview-tts');
      expect(result!.override!.voice, 'Puck');
    });

    testWidgets('a saved voice unknown to the presets is kept as-is', (
      tester,
    ) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.openrouter,
          initialModel: 'tts-1',
          initialVoice: 'my-custom-voice',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      // tts-1 matches the OpenAI presets; the saved voice is none of them
      // but still renders (and saves) unchanged.
      expect(find.byType(FaVoicePresetPicker), findsOneWidget);
      expect(find.text('my-custom-voice'), findsOneWidget);

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result!.override!.voice, 'my-custom-voice');
    });

    testWidgets(
      'AIN TTS voices come from /audio/speech/models, no legacy alloy',
      (tester) async {
        MediaSlotEditorResult? result;
        final client = MockClient((request) async {
          if (request.url.path.endsWith('/audio/speech/models')) {
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'id': 'aiin/aiin_tts',
                    'output_modalities': [
                      {
                        'type': 'speech',
                        'supported_parameters': {
                          'voice': {
                            'type': 'enum',
                            'values': ['auto', 'maya', 'adam'],
                          },
                        },
                      },
                    ],
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode({'models': const []}),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        addTearDown(client.close);
        await _pumpWithOpener(
          tester,
          MediaSlotModelPage(
            slot: MediaSlot.audioTts,
            provider: ProviderPreset.aiin,
            initialModel: 'aiin/aiin_tts',
            initialVoice: 'alloy',
            modelsFetcher: _someModels,
            priceClient: client,
          ),
          (value) => result = value,
        );
        await _open(tester);
        await tester.pumpAndSettle();
        expect(find.byType(FaVoicePresetPicker), findsOneWidget);
        expect(find.textContaining('alloy'), findsNothing);

        await tester.ensureVisible(find.text('Save'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(result!.override!.voice, isNull);
      },
    );

    testWidgets('the picker tracks the typed model id live', (tester) async {
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.openrouter,
          initialModel: 'acme-voice-1',
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      expect(find.byType(FaVoicePresetPicker), findsNothing);
      expect(
        find.widgetWithText(TextField, 'Voice (optional)'),
        findsOneWidget,
      );

      await tester.enterText(
        find.widgetWithText(TextField, 'Model id'),
        'kokoro-82m',
      );
      await tester.pumpAndSettle();

      expect(find.byType(FaVoicePresetPicker), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Voice (optional)'), findsNothing);
      // Kokoro presets publish no samples — no preview button.
      expect(find.byIcon(Icons.play_arrow), findsNothing);
    });

    testWidgets('no voice field outside the TTS slot', (tester) async {
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: ProviderPreset.openrouter,
          modelsFetcher: _someModels,
        ),
        (_) {},
      );
      await _open(tester);

      expect(find.widgetWithText(TextField, 'Voice (optional)'), findsNothing);
    });

    testWidgets('an empty voice field saves no voice', (tester) async {
      MediaSlotEditorResult? result;
      await _pumpWithOpener(
        tester,
        const MediaSlotModelPage(
          slot: MediaSlot.audioTts,
          provider: ProviderPreset.openrouter,
          initialModel: 'tts-1',
          modelsFetcher: _someModels,
        ),
        (value) => result = value,
      );
      await _open(tester);

      await tester.ensureVisible(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(result!.override!.voice, isNull);
    });

    testWidgets('a CodeMie custom provider fetches with its remembered key', (
      tester,
    ) async {
      // The SSO flow stores the org JWT via ProviderRegistry.rememberKey —
      // the model page must resolve it so the /llm_models list loads.
      final registry = ProviderRegistry.inMemory();
      final codemie = await registry.add(
        name: 'CodeMie',
        baseUrl: 'https://codemie.example.com/code-assistant-api/v1',
        modelId: 'gpt-4o',
      );
      registry.rememberKey(codemie.id, 'codemie-jwt');

      String? fetchedUrl;
      String? fetchedKey;
      await _pumpWithOpener(
        tester,
        MediaSlotModelPage(
          slot: MediaSlot.imageGeneration,
          provider: codemie,
          registry: registry,
          modelsFetcher: (baseUrl, {required apiKey}) async {
            fetchedUrl = baseUrl;
            fetchedKey = apiKey;
            return (
              const ['gpt-4o', 'claude-sonnet'],
              const <String, int>{},
              const <String, int>{},
              const <String, List<String>>{},
            );
          },
        ),
        (_) {},
      );
      await _open(tester);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();

      expect(fetchedUrl, 'https://codemie.example.com/code-assistant-api/v1');
      expect(fetchedKey, 'codemie-jwt');
      expect(find.text('claude-sonnet'), findsOneWidget);
    });
  });

  group('restrictToProviderId (gh-2391 addendum 5)', () {
    testWidgets('only the restricted registry row renders — no presets, '
        'no add-provider row', (tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-1',
      );
      await registry.upsert(
        const CustomProvider(
          id: 'host',
          name: 'AIIN',
          baseUrl: 'https://api.aiin.example/v1',
          modelId: 'aiin/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
      );
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: null,
          title: 'Default chat model',
          mainBaseUrl: 'https://api.aiin.example/v1',
          registry: registry,
          connectedOnly: true,
          allowMainConnection: false,
          restrictToProviderId: 'host',
        ),
        (_) {},
      );
      await _open(tester);
      expect(find.text('AIIN'), findsOneWidget);
      expect(find.text('Acme'), findsNothing);
      // No third-party preset tiles and no add-provider entry.
      expect(find.text('OpenRouter'), findsNothing);
      expect(find.textContaining('Add provider'), findsNothing);
    });

    testWidgets('gh-2749: a single restricted provider with '
        'skipSingleProviderStep lands straight on the model page', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await registry.upsert(
        const CustomProvider(
          id: 'host',
          name: 'AIIN',
          baseUrl: 'https://api.aiin.example/v1',
          modelId: 'aiin/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
      );
      await _pumpWithOpener(
        tester,
        MediaSlotProviderPickerPage(
          slot: null,
          title: 'Default chat model',
          mainBaseUrl: 'https://api.aiin.example/v1',
          registry: registry,
          connectedOnly: true,
          allowMainConnection: false,
          restrictToProviderId: 'host',
          skipSingleProviderStep: true,
        ),
        (_) {},
      );
      await _open(tester);
      expect(find.byType(MediaSlotModelPage), findsOneWidget);
    });
  });

  group('MediaSlotPickerCatalogScope (gh-2391 review r3)', () {
    testWidgets('an unargumented page under the scope restricts itself — '
        'only the host row, no add-provider', (tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-1',
      );
      await registry.upsert(
        const CustomProvider(
          id: 'host',
          name: 'AIIN',
          baseUrl: 'https://api.aiin.example/v1',
          modelId: 'aiin/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
      );
      await tester.pumpWidget(
        MediaSlotPickerCatalogScope(
          restrictToProviderId: 'host',
          child: MaterialApp(
            home: MediaSlotProviderPickerPage(
              slot: null,
              title: 'Default chat model',
              mainBaseUrl: 'https://api.aiin.example/v1',
              registry: registry,
              connectedOnly: true,
              allowMainConnection: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('AIIN'), findsOneWidget);
      expect(find.text('Acme'), findsNothing);
      expect(find.textContaining('Add provider'), findsNothing);
    });

    testWidgets('no scope: the stock zoo renders (REG)', (tester) async {
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Acme',
        baseUrl: 'https://acme.example/v1',
        modelId: 'acme-1',
      );
      await tester.pumpWidget(
        MaterialApp(
          home: MediaSlotProviderPickerPage(
            slot: null,
            title: 'Default chat model',
            mainBaseUrl: 'https://openrouter.ai/api/v1',
            registry: registry,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Acme'), findsOneWidget);
      expect(find.textContaining('Add provider'), findsOneWidget);
    });
  });
}
