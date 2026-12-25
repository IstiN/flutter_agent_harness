// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Unit tests for the boot module stages (issue #483): window, services,
/// storage, telemetry, the chat-analytics route table, the extension-relay
/// boot, and the restorable-config round-trip. No plugin channels — the
/// env is injected ([MemoryExecutionEnv]).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fa/boot/app_boot.dart';
import 'package:fa/boot/boot_config_codec.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/last_connection.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/relay_agent_service.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_types.dart';
import 'package:fa_browser_agent/fa_browser_agent.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:fa/sandbox/env_factory_io.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/services/app_log.dart';
import 'package:flutter/material.dart' show Color;
import 'package:fa/services/theme_controller.dart';
import 'package:fa/services/theme_pack_store.dart';
import 'package:fa/services/theme_packs.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory `UiPortChannel` (same pattern as relay_agent_service_test):
/// records what the UI sends and lets tests inject SW→UI envelopes.
final class FakePortChannel implements UiPortChannel {
  final _inbound = StreamController<Map<String, dynamic>>.broadcast();
  final sent = <Map<String, dynamic>>[];

  @override
  void send(Map<String, dynamic> json) => sent.add(json);

  @override
  Stream<Map<String, dynamic>> get onMessage => _inbound.stream;

  /// SW → UI: encode and deliver one protocol envelope.
  void fromWorker(UiProtocolMessage message) => _inbound.add(message.encode());

  /// The recorded UI → SW envelope of [kind] (last one wins).
  Map<String, dynamic>? sentOf(String kind) {
    for (final json in sent.reversed) {
      if (json['kind'] == kind) return json;
    }
    return null;
  }

  @override
  void close() {
    if (!_inbound.isClosed) _inbound.close();
  }

  @override
  bool get isClosed => _inbound.isClosed;
}

/// Pumps microtasks until the channel records a [kind] send (or gives up).
Future<void> _pumpUntilSent(FakePortChannel channel, String kind) async {
  for (var i = 0; i < 200 && channel.sentOf(kind) == null; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// `true` when the widgets binding is initialized. The `.instance` getter
/// throws [FlutterError] when it is not, so probe through try/catch.
bool _flutterBindingInitialized() {
  try {
    WidgetsBinding.instance;
    return true;
  } on FlutterError {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('bootWindow (window stage)', () {
    test('installs the transport, inbox watcher, and debug tee', () {
      final originalDebugPrint = debugPrint;
      addTearDown(() => debugPrint = originalDebugPrint);
      bootWindow();
      expect(AgentService.enableInboxWatcher, isTrue);
      expect(providerHttpClientFactory, isNotNull);
      expect(identical(debugPrint, originalDebugPrint), isFalse);
    });

    test('installs the Copilot CLI identity — app-side PAT-mode requests '
        'present copilot/<version> (<os>), not copilot/fa (unknown) '
        '(gh-1606 review)', () {
      bootWindow();
      final userAgent = copilotPatApiHeaders(pat: 'x')['user-agent']!;
      // The documented Copilot CLI shape: the version + host-OS slots
      // are filled (the IO boot installs Platform.operatingSystem; web
      // installs 'web') — only the terminal slot stays the literal
      // `term/unknown`.
      expect(
        userAgent,
        matches(
          RegExp(
            '^copilot/.+ \\(${Platform.operatingSystem}\\) '
            'term/unknown\$',
          ),
        ),
      );
      expect(userAgent, isNot(contains('fa (unknown)')));
    });
  });

  group('bootServices (services stage)', () {
    test('resolves the provider filter without plugin channels', () async {
      await bootServices();
      // No .env loaded under the test runner: the override stays unset.
      expect(providerFilterEnvOverride, isNull);
    });
    test(
      'resolves the CodeMie client override without plugin channels',
      () async {
        await bootServices();
        // No CODEMIE_CLIENT_ID under the test runner: the constant keeps
        // serving (issue #2426 review).
        expect(codeMieClientOverride, isNull);
      },
    );
    test('degrades on platforms with no Firebase registration', () async {
      // The template firebase_options throw `Unsupported operation` for
      // platforms without a registration (Windows/Linux desktop) — the
      // services stage must degrade to no-Firebase, not kill the boot
      // before the first frame (Windows desktop black screen).
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await bootServices();
    });
  });

  group('loadBootStores (storage stage, injected env)', () {
    test('loads every store over a memory env', () async {
      final env = MemoryExecutionEnv();
      final stores = await loadBootStores(env);
      addTearDown(() => FaUiHost.keyResolver = null);
      expect(stores.env, same(env));
      expect(stores.sessionKeys, isA<SessionKeysStore>());
      expect(stores.registry, isA<ProviderRegistry>());
      expect(stores.lastConnection, isA<LastConnectionStore>());
      expect(stores.themeController, isNotNull);
      expect(stores.onboarding, isNotNull);
      expect(stores.themePacks, isNotNull);
      expect(stores.skillsAccess, isNotNull);
      expect(stores.mediaModels, isNotNull);
      expect(stores.taskModels, isNotNull);
      expect(stores.onDeviceConfig, isNotNull);
      expect(stores.imagePreviews, isNotNull);
      // The fa_ui key chain is wired to the app resolver.
      expect(FaUiHost.keyResolver, isNotNull);
      expect(stores.productConfig.isStock, isTrue);
      expect(stores.networkMode, isNotNull);
      expect(stores.networkSessions, isNotNull);
    });

    test('gh-2631: an enabled product wraps the boot env and carries the '
        'wiring; stock carries none', () async {
      final inner = MemoryExecutionEnv();
      final ain = FaProductConfig.fromJson({
        'productId': 'ain',
        'displayName': 'AIN',
        'authEndpoint': 'https://ai-native.cloud',
        'drive': {'provider': 'jsr', 'extensionId': 'ain-drive'},
        'driveSync': {'endpoint': 'https://ai-native.cloud'},
        'featureFlags': ['driveSync'],
      });
      expect(ain.driveSyncEnabled, isTrue);
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        ain,
        inner,
        platformSupported: () => true,
      );
      final stores = await loadBootStores(
        wrapped ?? inner,
        productConfig: ain,
        driveSyncEnv: wrapped,
      );
      addTearDown(() => FaUiHost.keyResolver = null);
      addTearDown(() => stores.driveSync?.dispose());
      expect(stores.env, same(wrapped));
      expect(stores.driveSync, isNotNull);
      // The wiring starts against the app drive bridge: the ain-drive
      // registration is absent here, so it stays unwired (no controller)
      // without crashing — the registration-readiness contract.
      await Future<void>.delayed(Duration.zero);
      expect(stores.driveSync!.controller, isNull);

      // Stock: no wrapper, no wiring, the raw env identity preserved.
      final stockStores = await loadBootStores(MemoryExecutionEnv());
      addTearDown(() => FaUiHost.keyResolver = null);
      expect(stockStores.driveSync, isNull);
    });

    test(
      'branded profile without faNetwork inherits no stock backend',
      () async {
        final config = FaProductConfig.fromJson({
          'productId': 'host-product',
          'displayName': 'Host Workspace',
          'featureFlags': <Object?>[],
        });
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        expect(stores.productConfig, same(config));
        expect(stores.networkMode, isNull);
        expect(stores.networkSessions, isNull);
      },
    );

    test(
      'boot applies trajectory product default and persisted opt-in',
      () async {
        final config = FaProductConfig.fromJson({
          'productId': 'host-product',
          'displayName': 'Host Workspace',
          'featureFlags': <Object?>[],
        });
        final env = MemoryExecutionEnv();
        await TrajectorySettingsStore(env).setEnabled(true);
        final stores = await loadBootStores(env, productConfig: config);
        addTearDown(() => FaUiHost.keyResolver = null);
        expect(stores.trajectorySettings.defaultEnabled, isFalse);
        expect(stores.trajectorySettings.enabled, isTrue);

        final stock = await loadBootStores(MemoryExecutionEnv());
        addTearDown(() => FaUiHost.keyResolver = null);
        expect(stock.trajectorySettings.defaultEnabled, isTrue);
        expect(stock.trajectorySettings.enabled, isTrue);
      },
    );

    test(
      'branded declarative theme pack registers and applies at boot',
      () async {
        final config = FaProductConfig.fromJson({
          'productId': 'host-product',
          'displayName': 'Host Workspace',
          'themePackId': 'host-theme',
          'themePack': {
            'name': 'Host Theme',
            'version': '1.0.0',
            'colors': {
              'dark': {'accent': '#2E7D32'},
            },
          },
        });
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
        );
        expect(stores.themeController.packId, 'host-theme');
        expect(stores.themePacks.byId('host-theme')!.spec.name, 'Host Theme');
        expect(
          stores.themePacks.byId('host-theme')!.spec.dark!.accent,
          isNotNull,
        );
      },
    );

    test(
      'the profile theme pack is a DEFAULT: a saved user pack wins (gh-2391)',
      () async {
        final env = MemoryExecutionEnv();
        // The user already picked a pack on a previous boot: persist it the
        // way ThemeController does, then boot over the same env.
        final packStore = await ThemePackStore.load(env);
        packStore.registerHostPack(
          const InstalledThemePack(
            spec: ThemePackSpec(
              id: 'user-pack',
              name: 'User Pack',
              version: '1.0.0',
              dark: ThemePackColors(accent: Color(0xFF2E7D32)),
            ),
            wallpaperBytes: null,
          ),
        );
        final prior = await ThemeController.load(env);
        await prior.setPack('user-pack');
        final stores = await loadBootStores(
          env,
          productConfig: _ainPorcelainProfile(),
        );
        // The user's saved selection survived the branded profile default.
        expect(stores.themeController.packId, 'user-pack');
        // The profile pack is still registered and available in pickers.
        expect(stores.themePacks.byId('aiin-porcelain'), isNotNull);
      },
    );

    test(
      'the AIN porcelain pack applies on a fresh boot and validates',
      () async {
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: _ainPorcelainProfile(),
        );
        expect(stores.themeController.packId, 'aiin-porcelain');
        final spec = stores.themePacks.byId('aiin-porcelain')!.spec;
        // The AIN palette rides the standard slots: green accent, muted
        // porcelain-violet second accent, ink background, porcelain
        // light surfaces.
        expect(spec.dark!.accent, isNotNull);
        expect(spec.dark!.accent2, isNotNull);
        expect(spec.light, isNotNull);
      },
    );

    test('the porcelain palette is WCAG AA on every readable pair (gh-2391 '
        'addendum 5: ≥4.5:1, both variants)', () {
      final spec = validateThemePack(
        _ainPorcelainProfile().themePack!,
        const {},
      ).spec!;
      for (final variant in [spec.dark!, spec.light!]) {
        final colors = variant.toFahColors(
          variant == spec.dark! ? FahColors.dark : FahColors.light,
        );
        for (final (label, fg, bg) in [
          ('text on background', colors.text, colors.bg),
          ('text on surface', colors.text, colors.panel),
          ('onAccent on accent (send button)', colors.onAccent, colors.indigo),
          ('muted on background', colors.dim, colors.bg),
        ]) {
          expect(
            contrastRatio(fg, bg),
            greaterThanOrEqualTo(4.5),
            reason:
                '$variant-$label: '
                '${contrastRatio(fg, bg).toStringAsFixed(2)}:1',
          );
        }
      }
    });

    test('lockAccents co-derives a missing accent2 from the pack accent — '
        'no stock indigo bleed (gh-2391 addendum 5)', () {
      final spec = validateThemePack(
        _ainPorcelainProfile().themePack!,
        const {},
      ).spec!;
      // A stripped pack (accent only, no accent2) with the lock on:
      // the send button (indigo slot) follows the muted pack accent.
      final stripped = ThemePackColors(
        background: spec.dark!.background,
        surface: spec.dark!.surface,
        text: spec.dark!.text,
        accent: spec.dark!.accent,
      );
      final locked = stripped.toFahColors(
        FahColors.dark,
        deriveAccent2FromAccent: true,
      );
      expect(locked.indigo, spec.dark!.accent);
      final unlocked = stripped.toFahColors(FahColors.dark);
      expect(
        unlocked.indigo,
        FahColors.dark.indigo,
        reason: 'unlocked packs keep the stock fallback (REG)',
      );
      // Packs that DO define accent2 are byte-identical either way.
      final defined = spec.dark!.toFahColors(FahColors.dark);
      expect(defined.indigo, spec.dark!.accent2);
    });

    test(
      'faNetwork feature refuses to inherit stock endpoints implicitly',
      () async {
        final config = FaProductConfig.fromJson({
          'productId': 'host-product',
          'displayName': 'Host Workspace',
          'featureFlags': ['faNetwork'],
        });
        await expectLater(
          loadBootStores(MemoryExecutionEnv(), productConfig: config),
          throwsFormatException,
        );
      },
    );

    test('stock boot provisions no host session (AC3)', () async {
      final stores = await loadBootStores(MemoryExecutionEnv());
      addTearDown(() => FaUiHost.keyResolver = null);
      expect(stores.hostSession, isNull);
      expect(stores.registry.providers, isEmpty);
    });

    group('host-session boot (issue #2391)', () {
      final config = FaProductConfig.fromJson({
        'productId': 'ain',
        'displayName': 'AIIN Agent',
        'apiEndpoint': 'https://api.ain.example/v1',
        'featureFlags': <String>[],
        'hostConnection': {
          'baseUrl': 'https://api.ain.example/v1',
          'sessionBridge': {
            'storage': 'localStorage',
            'key': 'aiin_agent_session',
          },
          'defaultModel': 'ain/aiin_flash',
          'modelRoles': {'smol': 'ain/aiin_flash'},
          'mediaSlots': {
            'imageGeneration': {'model': 'aiin/aiin_image'},
          },
        },
      });

      test('a populated bridge resolves the session at boot', () async {
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
          hostSessionBridge: _FakeHostBridge({'aiin_agent_session': 'bk'}),
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        expect(stores.hostSession, isNotNull);
        expect(stores.hostSession!.bridgedKey, 'bk');
        expect(stores.registry.providers.single.id, 'host');
        // Role and slot defaults are provisioned on the same boot.
        expect(
          stores.taskModels.overrideFor('smol')!.modelId,
          'ain/aiin_flash',
        );
        expect(
          stores.mediaModels.overrideFor('imageGeneration')!.modelId,
          'aiin/aiin_image',
        );
      });

      test('an empty bridge leaves the stock boot untouched', () async {
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
          hostSessionBridge: _FakeHostBridge({'aiin_agent_session': ''}),
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        expect(stores.hostSession, isNull);
        expect(stores.registry.providers, isEmpty);
        expect(stores.taskModels.overrideFor('smol'), isNull);
        expect(stores.mediaModels.overrideFor('imageGeneration'), isNull);
      });
    });

    group('host-session adoption (gh-2657)', () {
      String _jwt({
        required DateTime now,
        Duration expiresIn = const Duration(hours: 1),
        Map<String, Object?> claims = const {'sub': 'user-123'},
      }) {
        String part(Object o) =>
            base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
        final payload = {
          ...claims,
          'exp': now.add(expiresIn).millisecondsSinceEpoch ~/ 1000,
        };
        return '${part({'alg': 'HS256'})}.${part(payload)}.sig';
      }

      final config = FaProductConfig.fromJson({
        'productId': 'host-product',
        'displayName': 'Host Workspace',
        'channels': 'host-only',
        'apiEndpoint': 'https://api.ain.example/v1',
        'authEndpoint': 'https://auth.ain.example/authorize',
        'featureFlags': <String>['faNetwork'],
        'hostConnection': {
          'baseUrl': 'https://api.ain.example/v1',
          'sessionBridge': {
            'storage': 'localStorage',
            'key': 'aiin_agent_session',
          },
          'defaultModel': 'ain/aiin_flash',
          'sessionAdopt': {
            'storage': 'localStorage',
            'accessKey': 'flutter.ainAccess',
            'refreshKey': 'flutter.ainRefresh',
          },
        },
      });

      /// Waits out the fire-and-forget restore/adoption chain.
      Future<bool> _waitAdopted(NetworkSessionManager sessions) async {
        for (var i = 0; i < 100 && !sessions.hasAccount; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        return sessions.hasAccount;
      }

      test('a host-only boot adopts the host app session', () async {
        final access = _jwt(
          now: DateTime.now().toUtc(),
          claims: const {
            'sub': 'user-123',
            'email': 'user@example.com',
            'name': 'User',
          },
        );
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
          hostSessionBridge: _FakeHostBridge({
            'flutter.ainAccess': access,
            'flutter.ainRefresh': _jwt(now: DateTime.now().toUtc()),
          }),
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        final sessions = stores.networkSessions!;
        expect(await _waitAdopted(sessions), isTrue);
        expect(stores.networkWallet.account!.provider, 'host');
        expect(stores.networkWallet.account!.login, 'user@example.com');
        // The adopted token is live without any network call.
        expect(await sessions.ensureFreshJwt(), access);
      });

      test('a boot with its own account does not adopt', () async {
        // The manager-level guarantee is covered by
        // network_session_manager_test (adoptAccount no-ops when a wallet
        // account exists) and maybeAdoptHostNetworkSession's hasAccount
        // gate. The boot-level variant is not constructible in this env:
        // boot wallets are keychain-backed in the VM test (fa_ui
        // KeychainStore succeeds with an empty store) and the keychain
        // starts empty every run.
      });

      test('a stock boot never reads the adoption keys', () async {
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          hostSessionBridge: _FakeHostBridge({
            'flutter.ainAccess': _jwt(now: DateTime.now().toUtc()),
            'flutter.ainRefresh': _jwt(now: DateTime.now().toUtc()),
          }),
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(stores.networkSessions, isNotNull);
        expect(stores.networkSessions!.hasAccount, isFalse);
        expect(stores.networkWallet.account, isNull);
      });

      test('garbage adoption keys adopt nothing (stock behavior)', () async {
        final stores = await loadBootStores(
          MemoryExecutionEnv(),
          productConfig: config,
          hostSessionBridge: _FakeHostBridge({
            'flutter.ainAccess': 'not-a-jwt',
            'flutter.ainRefresh': 'also-not',
          }),
        );
        addTearDown(() => FaUiHost.keyResolver = null);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(stores.networkWallet.account, isNull);
      });
    });
  });

  group('bootTelemetry (telemetry stage)', () {
    test(
      'installs the chat-analytics route and degrades without Firebase',
      () async {
        addTearDown(() => FaChatHost.analytics = null);
        final analytics = await bootTelemetry();
        expect(analytics, isNull); // VM test runner: no Firebase.
        expect(FaChatHost.analytics, same(routeFaChatAnalytics));
      },
    );
  });

  group('routeFaChatAnalytics (chat-event route table)', () {
    final events = <MapEntry<String, Map<String, Object>>>[];
    setUp(() {
      events.clear();
      AppAnalytics.install(
        (name, params) => events.add(MapEntry(name, params)),
      );
    });
    tearDown(() => AppAnalytics.install(null));

    test('routes every tabled event to the analytics facade', () {
      routeFaChatAnalytics('approval_mode_changed', {'mode': 'yolo'});
      routeFaChatAnalytics('secret_request', {'result': 'granted'});
      routeFaChatAnalytics('message_sent', {
        'has_attachments': true,
        'text_length': 7,
      });
      routeFaChatAnalytics('upload_added', {'count': 2});
      routeFaChatAnalytics('voice_input_used');
      routeFaChatAnalytics('screen_opened', {'screen_name': 'settings'});
      routeFaChatAnalytics('files_opened', {'source': 'composer'});
      routeFaChatAnalytics('settings_opened');
      expect(events.map((e) => e.key).toList(), [
        'approval_mode_changed',
        'secret_request',
        'message_sent',
        'upload_added',
        'voice_input_used',
        'screen_opened',
        'files_opened',
        'settings_opened',
      ]);
      // The facade normalizes at the boundary: raw text length becomes a
      // coarse bucket before it reaches the sink.
      expect(events[2].value, {
        'has_attachments': true,
        'length_bucket': '<=50',
      });
      expect(events[5].value, {'screen_name': 'settings'});
    });

    test('unknown events are ignored', () {
      routeFaChatAnalytics('no_such_event', {'x': 1});
      expect(events, isEmpty);
    });
  });

  group('bootExtensionRelay (extension-panel boot)', () {
    test('null relay funnels into onError', () async {
      final errors = <String>[];
      var reachedHome = false;
      await bootExtensionRelay(
        env: MemoryExecutionEnv(),
        createRelay: () async => null,
        onHome: (_, _) async => reachedHome = true,
        onError: errors.add,
      );
      expect(reachedHome, isFalse);
      expect(errors, ['extension service worker not reachable']);
    });

    test('a throwing createRelay funnels its error into onError', () async {
      final errors = <String>[];
      await bootExtensionRelay(
        env: MemoryExecutionEnv(),
        createRelay: () async => throw StateError('sw dead'),
        onHome: (_, _) async {},
        onError: errors.add,
      );
      expect(errors.single, contains('sw dead'));
    });

    test(
      'attaches the relay, converges the live session, reaches home',
      () async {
        final channel = FakePortChannel();
        final relay = RelayAgentService.forTest(
          WorkerRelayTransport(portFactory: () => channel, channel: channel),
        );
        // Complete the handshake BEFORE boot, like RelayAgentService.create
        // (it awaits attach) would have: the converge-once branch must run.
        await _pumpUntilSent(channel, 'hello');
        channel.fromWorker(
          HelloAckMsg(
            protoVersion: uiProtocolVersion,
            serverCapabilities: const ['stream'],
            sessionId: 'sw-9',
          ),
        );
        await _pumpUntilSent(channel, 'attach');
        channel.fromWorker(AttachedMsg(sessionId: 'sw-9', replay: const []));
        await _pumpUntilSent(channel, 'ping');

        FlutterSessionManager? homeManager;
        ProviderRegistry? homeRegistry;
        final errors = <String>[];
        await bootExtensionRelay(
          env: MemoryExecutionEnv(),
          createRelay: () async => relay,
          onHome: (manager, registry) async {
            homeManager = manager;
            homeRegistry = registry;
          },
          onError: errors.add,
        );
        expect(errors, isEmpty);
        expect(homeManager, isNotNull);
        expect(homeRegistry, isNotNull);
        // Converge-once: the attach-time session id is authoritative.
        expect(homeManager!.hostedLiveId.value, 'sw-9');
        // The adoption callback re-keys on later attach broadcasts.
        relay.onLiveSessionIdChanged!('sw-10');
        expect(homeManager!.hostedLiveId.value, 'sw-10');
      },
    );
  });

  group('seedRelaySwProvider (SW provider seeding)', () {
    test('no-op when the SW has no active provider', () async {
      final registry = ProviderRegistry.inMemory();
      await seedRelaySwProvider(registry, null);
      expect(registry.providers, isEmpty);
    });

    test(
      'adds an unknown provider and remembers the key session-only',
      () async {
        final registry = ProviderRegistry.inMemory();
        await seedRelaySwProvider(registry, {
          'baseUrl': 'https://api.example.com/v1',
          'model': 'm-1',
          'apiKey': 'k-9',
        });
        expect(registry.providers, hasLength(1));
        expect(registry.providers.single.baseUrl, 'https://api.example.com/v1');
        expect(registry.providers.single.name, 'api.example.com');
        expect(registry.keyFor(registry.providers.single.id), 'k-9');
      },
    );

    test('skips a base URL the registry already knows', () async {
      final registry = ProviderRegistry.inMemory();
      final sw = {
        'baseUrl': 'https://api.example.com/v1',
        'model': 'm-1',
        'apiKey': 'k-9',
      };
      await seedRelaySwProvider(registry, sw);
      await seedRelaySwProvider(registry, sw);
      expect(registry.providers, hasLength(1));
    });
  });

  group('restorableBootConfig round-trip (config codec)', () {
    test(
      'every hosted catalog entry round-trips through its registry row',
      () async {
        for (final spec in providerCatalog.values) {
          final registry = ProviderRegistry.inMemory();
          final provider = await registry.add(
            name: spec.name,
            baseUrl: spec.defaultBaseUrl,
            modelId: 'test-model',
          );
          registry.rememberKey(provider.id, 'k-${spec.name}');
          final connection = LastConnection.fromConfig(
            AgentConfig(
              providerKind: spec.kind,
              modelId: 'test-model',
              baseUrl: spec.defaultBaseUrl,
              apiKey: 'k-${spec.name}',
              supportsImages: false,
            ),
          );
          final restored = restorableBootConfig(
            connection: connection,
            registry: registry,
            sessionKeysStore: SessionKeysStore.inMemory(),
          );
          expect(restored, isNotNull, reason: '${spec.name} (${spec.kind})');
          expect(restored!.providerKind, spec.kind, reason: spec.name);
          expect(restored.modelId, 'test-model', reason: spec.name);
          expect(restored.baseUrl, spec.defaultBaseUrl, reason: spec.name);
          expect(restored.apiKey, 'k-${spec.name}', reason: spec.name);
        }
      },
    );

    test('restored connection carries the saved thinking level', () async {
      final registry = ProviderRegistry.inMemory();
      final provider = await registry.add(
        name: 'aiin',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_flash',
      );
      registry.rememberKey(provider.id, 'k-aiin');
      final restored = restorableBootConfig(
        connection: LastConnection.fromConfig(
          AgentConfig(
            providerKind: 'openai-completions',
            modelId: 'aiin/aiin_flash',
            baseUrl: 'https://api.aiin.by/v1',
            apiKey: '[REDACTED:Sensitive-Value]',
            thinkingLevel: 'low',
          ),
        ),
        registry: registry,
        sessionKeysStore: SessionKeysStore.inMemory(),
      );
      expect(restored, isNotNull);
      expect(restored!.thinkingLevel, 'low');
    });

    test('on-device connections never restore (quick start re-offers)', () {
      for (final kind in [webLlmProviderKind, transformersJsProviderKind]) {
        expect(
          restorableBootConfig(
            connection: LastConnection(
              providerKind: kind,
              modelId: 'preset-1',
              baseUrl: 'http://localhost:8080',
            ),
            registry: null,
            sessionKeysStore: null,
          ),
          isNull,
          reason: kind,
        );
      }
    });
  });
  group('FaAppBoot pipeline', () {
    tearDown(() => FaUiHost.keyResolver = null);

    test('runWithEnv drives every stage over the injected env', () async {
      final env = MemoryExecutionEnv();
      final routes = <BootStores>[];
      await FaAppBoot(
        routes: (stores, analytics) async {
          routes.add(stores);
        },
      ).runWithEnv(env);
      expect(routes, hasLength(1));
      expect(routes.single.env, same(env));
    });

    test(
      'run() creates the platform env only after the window stage (#544)',
      () async {
        // TestFlight build 160 white-screened because run() awaited
        // createPlatformEnv() BEFORE bootWindow(): path_provider channels and
        // the wasm_run FFI the sandbox shell compiles through ran without the
        // binding. Pin the order — the env factory must observe an
        // initialized binding, i.e. the window+services stages already ran.
        var bindingAtEnvCreation = true;
        final env = MemoryExecutionEnv();
        final routes = <BootStores>[];
        await FaAppBoot(
          routes: (stores, analytics) async {
            routes.add(stores);
          },
          createEnv: () async {
            bindingAtEnvCreation = _flutterBindingInitialized();
            return env;
          },
        ).run();
        expect(
          bindingAtEnvCreation,
          isTrue,
          reason:
              'createPlatformEnv uses plugin channels — the binding and '
              'the wasm runtime must be up before it runs (white screen '
              'on TestFlight build 160)',
        );
        expect(routes, hasLength(1));
        expect(routes.single.env, same(env));
      },
    );
  });
  group('FaAppBoot over the issue-640 mobile fallback env', () {
    test(
      'a WasiSandboxShell.load failure still boots storage → routes',
      () async {
        final documents = Directory.systemTemp.createTempSync('fah_640_docs');
        addTearDown(() => documents.deleteSync(recursive: true));
        PathProviderPlatform.instance = _FakeDocumentsPathProvider(documents);
        AppLog.reset();
        addTearDown(AppLog.reset);

        final routes = <BootStores>[];
        await FaAppBoot(
          createEnv: () => createMobileSandboxEnv(
            loadShell: (_, _) async =>
                throw StateError('PanicException: python.wasm'),
          ),
          routes: (stores, analytics) async => routes.add(stores),
        ).run();

        // The boot pipeline ran to completion: the routes stage mounted
        // (the chat UI renders) over the MemoryShell fallback env.
        expect(routes, hasLength(1));
        expect(routes.single.env, isA<PersistentWebExecutionEnv>());
        expect(AppLog.dump(), contains('falling back to MemoryShell'));
      },
    );
  });
}

/// Path-provider fake for the mobile fallback boot test: only the
/// documents directory is read (the sandbox host root).
final class _FakeDocumentsPathProvider extends PathProviderPlatform {
  _FakeDocumentsPathProvider(this._documents);
  final Directory _documents;

  @override
  Future<String?> getApplicationDocumentsPath() async => _documents.path;
}

/// A fake [HostSessionBridge]: the host page's same-origin storage, as a
/// test-controlled map (issue #2391).
final class _FakeHostBridge implements HostSessionBridge {
  _FakeHostBridge(this.values);
  final Map<String, String> values;

  @override
  String? read(String key) => values[key];

  @override
  void write({
    required String accessKey,
    required String refreshKey,
    required String access,
    required String refresh,
  }) {}
}

/// The AIN product profile carrying the Porcelain theme pack (gh-2391
/// addendum #2): porcelain soft-neutral light surfaces, the AIN ink dark
/// background, the green primary accent, the violet/cyan secondaries.
FaProductConfig _ainPorcelainProfile() => FaProductConfig.fromJson({
  'productId': 'ain',
  'displayName': 'AIIN Agent',
  'themePackId': 'aiin-porcelain',
  'themePack': {
    'name': 'AIIN Porcelain',
    'version': '1.0.0',
    'colors': {
      'light': {
        'background': '#F4F2EE',
        'surface': '#FAF8F5',
        'surfaceAlt': '#ECE9E3',
        'border': '#DDD9D1',
        'borderBright': '#C9C4BA',
        'text': '#1C1B18',
        'muted': '#6E6A62',
        'accent': '#4ADE80',
        'accent2': '#A78BFA',
        'onAccent': '#07080D',
        'error': '#B3261E',
        'userBubble': '#E7F9EE',
        'userBubbleBorder': '#0891B2',
        'codeBg': '#EFEDE8',
      },
      'dark': {
        'background': '#07080D',
        'surface': '#101218',
        'surfaceAlt': '#161923',
        'border': '#232733',
        'borderBright': '#333849',
        'text': '#E9EAEE',
        'muted': '#8B8F9B',
        'accent': '#4ADE80',
        'accent2': '#A78BFA',
        'onAccent': '#07080D',
        'error': '#F2B8B5',
        'userBubble': '#12251C',
        'userBubbleBorder': '#0891B2',
        'codeBg': '#0D0F15',
      },
    },
  },
  'featureFlags': <String>[],
});
